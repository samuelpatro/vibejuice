import Foundation
import Testing
@testable import VibeJuice

@Suite struct ShellTests {
    @Test func capturesLargeStdoutAndStderrInExactOrder() {
        // Larger than the 64 KB pipe buffer on both streams so draining must run concurrently.
        let r = Shell.run("/usr/bin/awk", [
            #"BEGIN { for (i = 0; i < 10000; i++) { printf "out-%d\n", i; printf "err-%d\n", i > "/dev/stderr" } }"#,
        ])
        #expect(r.ok)
        let expectedOut = (0..<10000).map { "out-\($0)\n" }.joined()
        let expectedErr = (0..<10000).map { "err-\($0)\n" }.joined()
        #expect(r.text == expectedOut)
        #expect(String(decoding: r.stderr, as: UTF8.self) == expectedErr)
    }

    @Test func feedsStdinAndSurvivesEarlyExitWithoutCrashing() {
        let echo = Shell.run("/bin/cat", [], stdin: Data("hello stdin".utf8))
        #expect(echo.ok)
        #expect(echo.text == "hello stdin")

        // Child exits immediately without reading stdin: must not raise NSException or SIGPIPE.
        let bigInput = Data(repeating: 0x41, count: 128 * 1024)
        let early = Shell.run("/usr/bin/true", [], stdin: bigInput)
        #expect(early.ok)
    }

    @Test func missingExecutableReturnsFailureWithoutHanging() {
        let r = Shell.run("/nonexistent/vibejuice-binary", [])
        #expect(r.status == -1)
        #expect(!r.ok)
        #expect(!r.stderr.isEmpty)
    }

    @Test func enforcesTimeout() {
        let r = Shell.run("/bin/sleep", ["30"], timeout: 0.2)
        #expect(r.timedOut)
        #expect(!r.ok)
    }
}
