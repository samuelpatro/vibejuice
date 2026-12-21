import Foundation

/// The one way this app runs a child process. Both pipes are drained while the child runs (so a
/// chatty child never deadlocks on a full pipe), stdin is fed and closed, a timeout terminates
/// then kills, and the child is always reaped before returning. Synchronous by design: every
/// caller already sits on a serial queue or a detached task, never on the main actor.
enum Shell {
    struct Result: Sendable {
        let status: Int32
        let stdout: Data
        let stderr: Data
        let timedOut: Bool
        var ok: Bool { status == 0 && !timedOut }
        var text: String { String(decoding: stdout, as: UTF8.self) }
    }

    static func run(_ path: String, _ args: [String], stdin input: Data? = nil, cwd: String? = nil,
                    env: [String: String]? = nil, timeout: TimeInterval? = nil) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        if let env { p.environment = env }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let inPipe = input.map { _ in Pipe() }
        p.standardInput = inPipe ?? FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch {
            try? out.fileHandleForReading.close()
            try? out.fileHandleForWriting.close()
            try? err.fileHandleForReading.close()
            try? err.fileHandleForWriting.close()
            try? inPipe?.fileHandleForReading.close()
            try? inPipe?.fileHandleForWriting.close()
            return Result(status: -1, stdout: Data(), stderr: Data(error.localizedDescription.utf8), timedOut: false)
        }
        // Drain each pipe on a single dedicated reader task started only after launch succeeds:
        // avoids the readabilityHandler + readDataToEndOfFile race and handler leaks on error.
        let outReader = PipeReader(out.fileHandleForReading)
        let errReader = PipeReader(err.fileHandleForReading)
        let drainGroup = DispatchGroup()
        let readQueue = DispatchQueue.global(qos: .userInitiated)
        drainGroup.enter()
        readQueue.async {
            outReader.drain()
            drainGroup.leave()
        }
        drainGroup.enter()
        readQueue.async {
            errReader.drain()
            drainGroup.leave()
        }
        if let inPipe, let input {
            let writer = inPipe.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            // write(contentsOf:) throws a Swift error on EPIPE instead of raising an ObjC NSException.
            try? writer.write(contentsOf: input)
            try? writer.close()
        }
        var timedOut = false
        if let timeout, done.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            p.terminate()
            if done.wait(timeout: .now() + 5) == .timedOut { kill(p.processIdentifier, SIGKILL) }
        }
        p.waitUntilExit()
        if timedOut {
            _ = drainGroup.wait(timeout: .now() + 2)
        } else {
            drainGroup.wait()
        }
        return Result(status: p.terminationStatus, stdout: outReader.data, stderr: errReader.data, timedOut: timedOut)
    }

    /// Fire and forget, for GUI apps and terminal launchers whose lifetime is not ours.
    static func launch(_ path: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        try p.run()
    }

    private final class PipeReader: @unchecked Sendable {
        private let handle: FileHandle
        private let lock = NSLock()
        private var bytes = Data()

        init(_ handle: FileHandle) { self.handle = handle }

        func drain() {
            defer { try? handle.close() }
            let d = (try? handle.readToEnd()) ?? Data()
            lock.lock()
            bytes = d
            lock.unlock()
        }

        var data: Data {
            lock.lock()
            defer { lock.unlock() }
            return bytes
        }
    }
}
