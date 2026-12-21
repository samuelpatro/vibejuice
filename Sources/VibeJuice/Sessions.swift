import Foundation

/// Running CLI sessions and how to reopen them. Everything here shells out (pgrep, ps, lsof,
/// terminal launchers), so callers run it off the main actor; the parsing helpers are pure.
enum Sessions {
    struct ProcessEntry: Equatable, Sendable {
        let pid: Int32
        let ppid: Int32
        let command: String
    }

    /// Top-level CLI processes for a provider with their working directories and host terminal.
    /// Uses one `ps` snapshot and one batched `lsof` instead of spawning both per process and ancestor.
    static func running(for provider: Provider) -> [RunningSession] {
        let pids = shell("/usr/bin/pgrep", ["-x", provider.binary]).split(separator: "\n").compactMap { Int32($0) }
        guard !pids.isEmpty else { return [] }
        let table = parseProcessTable(shell("/bin/ps", ["-ax", "-o", "pid=,ppid=,comm="]))
        let tops = topLevelPids(pids, in: table)
        guard !tops.isEmpty else { return [] }
        let pidList = tops.map(String.init).joined(separator: ",")
        let cwds = parseLsofCwds(shell("/usr/sbin/lsof", ["-a", "-p", pidList, "-d", "cwd", "-Fn"]))
        let home = NSHomeDirectory()
        return tops.map { pid in
            RunningSession(pid: pid, cwd: cwds[pid] ?? home, terminal: hostApp(of: pid, in: table))
        }
    }

    /// Parses `ps -ax -o pid=,ppid=,comm=` output into a pid-keyed process table.
    static func parseProcessTable(_ output: String) -> [Int32: ProcessEntry] {
        var table: [Int32: ProcessEntry] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard let firstGap = t.firstIndex(where: \.isWhitespace),
                  let pid = Int32(t[..<firstGap]) else { continue }
            let rest = t[firstGap...].drop(while: \.isWhitespace)
            guard let secondGap = rest.firstIndex(where: \.isWhitespace),
                  let ppid = Int32(rest[..<secondGap]) else { continue }
            let command = String(rest[secondGap...].drop(while: \.isWhitespace))
            guard !command.isEmpty else { continue }
            table[pid] = ProcessEntry(pid: pid, ppid: ppid, command: command)
        }
        return table
    }

    /// Keeps only PIDs whose parent is not also in `pids` (the CLIs spawn helper processes with
    /// the same name).
    static func topLevelPids(_ pids: [Int32], in table: [Int32: ProcessEntry]) -> [Int32] {
        let pidSet = Set(pids)
        return pids.filter { pid in
            let ppid = table[pid]?.ppid ?? 0
            return !pidSet.contains(ppid)
        }
    }

    /// Walks up the parent chain in a `ps` snapshot until an app bundle shows up
    /// (…/cmux.app/Contents/MacOS/cmux) and returns its name, so a restarted session reopens in
    /// the terminal it came from.
    static func hostApp(of pid: Int32, in table: [Int32: ProcessEntry]) -> String? {
        var current = pid
        for _ in 0..<12 {
            guard let row = table[current] else { return nil }
            if let app = appName(fromCommandPath: row.command) { return app }
            guard row.ppid > 1, row.ppid != current else { return nil }
            current = row.ppid
        }
        return nil
    }

    /// Parses batched `lsof -a -p pid1,pid2 -d cwd -Fn` output (`p<pid>`, `fcwd`, `n<path>`).
    static func parseLsofCwds(_ output: String) -> [Int32: String] {
        var cwds: [Int32: String] = [:]
        var currentPid: Int32?
        for line in output.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("p"), let pid = Int32(line.dropFirst()) {
                currentPid = pid
            } else if line.hasPrefix("n"), let pid = currentPid, cwds[pid] == nil {
                cwds[pid] = String(line.dropFirst())
            }
        }
        return cwds
    }

    /// One `ps -o ppid=,comm=` line: leading padded ppid, then the command path.
    static func parseParent(_ line: String) -> (ppid: Int32, command: String)? {
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let gap = t.firstIndex(of: " "), let ppid = Int32(t[..<gap]) else { return nil }
        return (ppid, t[gap...].trimmingCharacters(in: .whitespaces))
    }

    /// "/Applications/cmux.app/Contents/MacOS/cmux" -> "cmux"; nil for plain executables.
    static func appName(fromCommandPath path: String) -> String? {
        guard let range = path.range(of: ".app/Contents/MacOS/") else { return nil }
        return path[..<range.lowerBound].split(separator: "/").last.map(String.init)
    }

    /// Quits the sessions that predate a switch and reopens each one in its folder with the
    /// provider's resume command, so the conversation continues under the new account.
    static func restart(_ pending: PendingRestart) async {
        for session in pending.sessions { kill(session.pid, SIGTERM) }
        // Give the CLIs a moment to flush their transcripts before relaunching.
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        for session in pending.sessions {
            if kill(session.pid, 0) == 0 { kill(session.pid, SIGKILL) }
            Terminal.run(pending.provider.resumeCommand, cwd: session.cwd, host: session.terminal)
        }
    }

    static func shell(_ path: String, _ args: [String]) -> String {
        Shell.run(path, args).text
    }
}

/// Opens a new terminal window or workspace that runs `command` in `cwd`, then leaves a shell
/// open. `host` is the app that hosted the session being restarted, so it reopens where it was.
/// Unknown or missing hosts fall back to the first installed of cmux, Ghostty, iTerm, Terminal.
enum Terminal {
    static let order = ["cmux", "Ghostty", "iTerm", "Terminal"]
    private static let cmuxCLI = ["/Applications/cmux.app/Contents/Resources/bin/cmux", "/opt/homebrew/bin/cmux", "/usr/local/bin/cmux"]
        .first { FileManager.default.fileExists(atPath: $0) }

    private static func installed(_ app: String) -> Bool {
        switch app {
        case "cmux": cmuxCLI != nil
        case "Ghostty": FileManager.default.fileExists(atPath: "/Applications/Ghostty.app")
        case "iTerm": FileManager.default.fileExists(atPath: "/Applications/iTerm.app")
        default: app == "Terminal"
        }
    }

    /// Picks the host when it is known and installed, else the first installed in `order`.
    static func choose(host: String?, installed: (String) -> Bool) -> String {
        host.flatMap { order.contains($0) && installed($0) ? $0 : nil } ?? order.first(where: installed) ?? "Terminal"
    }

    /// The shell line every launcher runs: cd into the folder, run the command, keep a shell.
    static func shellLine(_ command: String, cwd: String) -> String {
        "cd \(quoted(cwd)) && \(command); exec zsh -l"
    }

    static func run(_ command: String, cwd: String, host: String? = nil) {
        let app = choose(host: host, installed: installed)
        let full = shellLine(command, cwd: cwd)
        Log.line("terminal: \(app) runs \(command)")
        switch app {
        case "cmux":
            launch(cmuxCLI!, ["workspace", "create", "--cwd", cwd, "--command", "zsh -lc \(quoted(full))"])
        case "Ghostty":
            launch("/usr/bin/open", ["-na", "Ghostty", "--args", "-e", "zsh", "-lc", full])
        case "iTerm":
            script("""
                tell application "iTerm"
                    activate
                    set w to (create window with default profile)
                    tell current session of w to write text "\(escaped(full))"
                end tell
                """, app)
        default:
            script("""
                tell application "Terminal"
                    activate
                    do script "\(escaped(full))"
                end tell
                """, app)
        }
    }

    /// POSIX single-quoting: safe for any path or command as one shell word.
    static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    /// Escapes a string for use inside an AppleScript double-quoted literal.
    static func escaped(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func script(_ source: String, _ app: String) {
        var err: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&err)
        if let err { Log.line("terminal: \(app) script failed: \(err[NSAppleScript.errorMessage] ?? err)") }
    }

    private static func launch(_ path: String, _ args: [String]) {
        do { try Shell.launch(path, args) } catch { Log.line("terminal: launch failed: \(error)") }
    }
}

// MARK: - Installed CLIs

/// Which CLIs exist on this Mac. A provider with neither a login nor an installed CLI has no
/// business in the popover, so its section is hidden until the CLI shows up.
enum Installed {
    static func detect() -> Set<Provider> {
        providers(home: FileManager.default.homeDirectoryForCurrentUser, pathDirs: loginPath)
    }

    /// The login shell's PATH, read once per launch rather than spawning zsh on every reload.
    /// A CLI installed later still shows up through its config directory.
    private static let loginPath: [String] = Sessions.shell("/bin/zsh", ["-lc", "printf %s \"$PATH\""])
        .split(separator: ":").map(String.init)

    /// A CLI counts as installed when its config directory exists (`~/.claude`, `~/.codex`,
    /// `~/.grok`) or its binary sits in one of `pathDirs`. Pure apart from the file system.
    static func providers(home: URL, pathDirs: [String], fm: FileManager = .default) -> Set<Provider> {
        var found: Set<Provider> = []
        for p in Provider.allCases {
            let dir = p == .codex ? CodexMain.home : home.appendingPathComponent(".\(p.rawValue)")
            if fm.fileExists(atPath: dir.path) { found.insert(p); continue }
            if pathDirs.contains(where: { fm.isExecutableFile(atPath: "\($0)/\(p.binary)") }) { found.insert(p) }
        }
        return found
    }
}
