import Foundation
import Testing
@testable import VibeJuice

@Suite struct SessionsParsingTests {
    @Test func parsesPsParentLine() {
        let r = Sessions.parseParent("  20200 /Users/samuel/.local/bin/claude\n")
        #expect(r?.ppid == 20200)
        #expect(r?.command == "/Users/samuel/.local/bin/claude")
        #expect(Sessions.parseParent("")?.ppid == nil)
        #expect(Sessions.parseParent("garbage line")?.ppid == nil)
    }

    @Test func appNameFromBundlePath() {
        #expect(Sessions.appName(fromCommandPath: "/Applications/cmux.app/Contents/MacOS/cmux") == "cmux")
        #expect(Sessions.appName(fromCommandPath: "/Applications/Ghostty.app/Contents/MacOS/ghostty") == "Ghostty")
        #expect(Sessions.appName(fromCommandPath: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal") == "Terminal")
        #expect(Sessions.appName(fromCommandPath: "-/bin/zsh") == nil)
        #expect(Sessions.appName(fromCommandPath: "/usr/bin/login") == nil)
    }

    @Test func parsesProcessTableFiltersHelpersAndFindsHostApp() {
        let ps = """
          100     1 /Applications/Ghostty.app/Contents/MacOS/ghostty
          101   100 /bin/zsh
          102   101 /opt/homebrew/bin/codex
          103   102 /opt/homebrew/bin/codex
          200     1 /Applications/Visual Studio Code.app/Contents/MacOS/Electron
          201   200 /opt/homebrew/bin/codex
          bad line
        """
        let table = Sessions.parseProcessTable(ps)
        #expect(table.count == 6)
        #expect(table[200]?.command == "/Applications/Visual Studio Code.app/Contents/MacOS/Electron")
        #expect(Sessions.topLevelPids([102, 103, 201], in: table) == [102, 201])
        #expect(Sessions.hostApp(of: 102, in: table) == "Ghostty")
        #expect(Sessions.hostApp(of: 201, in: table) == "Visual Studio Code")
        #expect(Sessions.hostApp(of: 999, in: table) == nil)
    }

    @Test func hostAppStopsOnSelfParentCycle() {
        let table = [Int32(50): Sessions.ProcessEntry(pid: 50, ppid: 50, command: "/bin/zsh")]
        #expect(Sessions.hostApp(of: 50, in: table) == nil)
    }

    @Test func parsesBatchedLsofCwds() {
        let out = """
        p102
        fcwd
        n/Users/sam/my project
        p201
        fcwd
        n/Users/sam/other
        p300
        fcwd
        """
        let cwds = Sessions.parseLsofCwds(out)
        #expect(cwds == [102: "/Users/sam/my project", 201: "/Users/sam/other"])
    }
}

@Suite struct TerminalTests {
    @Test func choosesTheHostWhenInstalledElseFirstInstalled() {
        let only = { (app: String) in app == "Ghostty" || app == "Terminal" }
        #expect(Terminal.choose(host: "Ghostty", installed: only) == "Ghostty")
        #expect(Terminal.choose(host: "cmux", installed: only) == "Ghostty")
        #expect(Terminal.choose(host: "Zed", installed: only) == "Ghostty")
        #expect(Terminal.choose(host: nil, installed: only) == "Ghostty")
        #expect(Terminal.choose(host: nil, installed: { _ in false }) == "Terminal")
        #expect(Terminal.choose(host: "cmux", installed: { _ in true }) == "cmux")
    }

    @Test func shellLineQuotesTheFolder() {
        #expect(Terminal.shellLine("claude --continue", cwd: "/Users/x/my project") == "cd '/Users/x/my project' && claude --continue; exec zsh -l")
        #expect(Terminal.quoted("it's") == "'it'\\''s'")
        #expect(Terminal.escaped("say \"hi\" \\ bye") == "say \\\"hi\\\" \\\\ bye")
    }
}

@Suite struct InstalledTests {
    @Test func configDirOrBinaryOnPath() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("vibejuice-installed-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home"), bin = root.appendingPathComponent("bin")
        try fm.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: bin.appendingPathComponent("grok"))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("grok").path)
        defer { try? fm.removeItem(at: root) }

        let found = Installed.providers(home: home, pathDirs: [bin.path])
        #expect(found.contains(.claude))
        #expect(found.contains(.grok))
        // Codex resolves through CodexMain.home (the real ~/.codex), so it is not asserted here.
        #expect(Installed.providers(home: home, pathDirs: []).contains(.grok) == false)
    }
}
