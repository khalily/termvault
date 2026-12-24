import Foundation
import XCTest
@testable import TermVaultCore

final class PromptWatcherTests: XCTestCase {
    func testParseTmuxClientsOutputMapsActiveClientTTY() {
        let output = """
        /dev/ttys004\t%12\t/dev/ttys008\tkinit\t88166\tdev-host
        /dev/ttys009\t%15\t/dev/ttys002\tzsh\t29492\twork
        """
        let matched = TTYInspector.parseTmuxClientOutput(output, clientTTY: "/dev/ttys004")
        XCTAssertNotNil(matched)
        XCTAssertEqual(matched?.paneID, "%12")
        XCTAssertEqual(matched?.paneTTY, "/dev/ttys008")
        XCTAssertEqual(matched?.currentCommand, "kinit")
        XCTAssertEqual(matched?.panePID, 88166)

        XCTAssertNil(TTYInspector.parseTmuxClientOutput(output, clientTTY: "/dev/ttys999"))
    }

    func testParseProcessTableAndAncestorLookup() {
        let psOutput = """
        14128     1 ??       S    /Applications/Ghostty.app/Contents/MacOS/ghostty /Applications/Ghostty.app/Contents/MacOS/ghostty
        14131 14128 ttys000  Ss   /usr/bin/login /usr/bin/login -flp alice
        14138 14131 ttys000  S    -/bin/zsh -/bin/zsh
        14999 14138 ttys000  S+   kinit kinit
        14134 14128 ttys004  Ss   /usr/bin/login /usr/bin/login -flp alice
        14137 14134 ttys004  S    -/bin/zsh -/bin/zsh
        14267 14137 ttys004  S+   tmux tmux a
        14966     1 ??       Ss   tmux tmux
        88166 14966 ttys008  Ss   -zsh -zsh
        14073 88166 ttys008  S+   kinit kinit
        """
        let rows = TTYInspector.parseProcessTable(psOutput)
        XCTAssertEqual(rows.count, 10)
        XCTAssertTrue(TTYInspector.isDescendant(pid: 14999, of: 14128, rows: rows))
        XCTAssertTrue(TTYInspector.isDescendant(pid: 14267, of: 14128, rows: rows))
        XCTAssertFalse(TTYInspector.isDescendant(pid: 14073, of: 14128, rows: rows))

        let directFg = TTYInspector.foregroundProcess(onTTY: "/dev/ttys000", rows: rows)
        XCTAssertEqual(directFg?.pid, 14999)
        XCTAssertEqual(directFg?.args, "kinit")

        let tmuxPaneFg = TTYInspector.foregroundProcess(onTTY: "/dev/ttys008", rows: rows)
        XCTAssertEqual(tmuxPaneFg?.pid, 14073)
        XCTAssertEqual(tmuxPaneFg?.args, "kinit")
    }

    func testMatchesPasswordPromptLinePositiveAndNegative() {
        let positives = [
            "alice@EXAMPLE.COM's Password:",
            "[sudo] password for alice:",
            "Enter passphrase for key '/Users/alice/.ssh/id_rsa':",
            "Verification code:",
            "OTP:",
            "2FA code: ",
            "请输入密码："
        ]
        for line in positives {
            XCTAssertTrue(TTYInspector.matchesPasswordPromptLine(line), "expected match for: \(line)")
        }

        let negatives = [
            "root@host:~#",
            "ls -la",
            "vim foo.go",
            "password = \"abc\"",
            "export PASSWORD=secret",
            "Checking password strength... OK"
        ]
        for line in negatives {
            XCTAssertFalse(TTYInspector.matchesPasswordPromptLine(line), "expected NO match for: \(line)")
        }
    }

    func testPromptTriggerGateEdgeTriggeredAndResets() {
        var gate = PromptTriggerGate()

        XCTAssertTrue(gate.evaluate(promptKey: "direct|/dev/ttys008|14073"))
        XCTAssertFalse(gate.evaluate(promptKey: "direct|/dev/ttys008|14073"))

        gate.markHandled(promptKey: "direct|/dev/ttys008|14073")
        XCTAssertFalse(gate.evaluate(promptKey: "direct|/dev/ttys008|14073"))

        XCTAssertTrue(gate.evaluate(promptKey: "tmux-remote|%10|otp-hash-1"))
        XCTAssertFalse(gate.evaluate(promptKey: "tmux-remote|%10|otp-hash-1"))

        XCTAssertFalse(gate.evaluate(promptKey: nil))
        XCTAssertTrue(gate.evaluate(promptKey: "direct|/dev/ttys008|14073"))
    }

    func testTmuxInjectorRoundTripIsolatedServer() throws {
        guard TTYInspector.findTmuxExecutable() != nil else {
            throw XCTSkip("tmux not installed")
        }
        let socketName = "tv-unit-test-\(getpid())"
        let outFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("tv-tmux-inject-\(getpid()).txt").path
        defer {
            _ = try? TmuxInjector.runTmux(["-L", socketName, "kill-server"])
            try? FileManager.default.removeItem(atPath: outFile)
        }

        let startRes = try TmuxInjector.runTmux([
            "-L", socketName, "new-session", "-d", "-s", "t",
            "cat > \(outFile)"
        ])
        XCTAssertEqual(startRes.status, 0, startRes.stderr)
        let paneOut = try TmuxInjector.runTmux(["-L", socketName, "list-panes", "-a", "-F", "#{pane_id}"])
        let paneID = paneOut.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(paneID.isEmpty)

        XCTAssertTrue(TmuxInjector.paneExists(id: paneID, socketName: socketName))
        let secret = "p@ss\"'\\$()!"
        try TmuxInjector.sendText(secret, toPaneID: paneID, socketName: socketName)
        try TmuxInjector.sendKey("enter", toPaneID: paneID, socketName: socketName)
        // Send Ctrl-D so cat flushes and exits cleanly.
        _ = try TmuxInjector.runTmux(["-L", socketName, "send-keys", "-t", paneID, "C-d"])
        usleep(200_000)

        let written = try String(contentsOfFile: outFile, encoding: .utf8)
        XCTAssertEqual(written, secret + "\n")
        XCTAssertFalse(written.contains("\u{1b}[200~"))
    }

    func testDecodeCommandOutputToleratesInvalidUTF8Bytes() {
        let prefix = Data("""
        14128     1 ??       S    /Applications/Ghostty.app/Contents/MacOS/ghostty /Applications/Ghostty.app/Contents/MacOS/ghostty
        14267 14128 ttys004  S+   tmux tmux a
        14900     1 ??       S    noisy-proc noisy-proc 
        """.utf8)
        let badBytes = Data([0xFF, 0xFE, 0x80])
        let suffix = Data("""

        14073 14966 ttys008  S+   kinit kinit
        14074 14966 ttys009  S+   ssh ssh ecs
        """.utf8)

        var raw = Data()
        raw.append(prefix)
        raw.append(badBytes)
        raw.append(suffix)

        XCTAssertNil(String(data: raw, encoding: .utf8), "fixture must fail strict UTF-8 decoding")

        let decoded = TTYInspector.decodeCommandOutput(raw)
        let rows = TTYInspector.parseProcessTable(decoded)

        let kinitFg = TTYInspector.foregroundProcess(onTTY: "/dev/ttys008", rows: rows)
        XCTAssertEqual(kinitFg?.pid, 14073)
        XCTAssertEqual(kinitFg?.args, "kinit")

        let sshFg = TTYInspector.foregroundProcess(onTTY: "/dev/ttys009", rows: rows)
        XCTAssertEqual(sshFg?.pid, 14074)
        XCTAssertEqual(sshFg?.args, "ssh ecs")
    }

    func testTmuxEnvironmentAddsUTF8LocaleWhenMissing() {
        let bare = ["HOME": "/Users/alice", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let normalized = TTYInspector.tmuxEnvironment(base: bare)
        XCTAssertEqual(normalized["LC_CTYPE"], "UTF-8")

        let withLCAll = ["LC_ALL": "en_US.UTF-8", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let preservedLCAll = TTYInspector.tmuxEnvironment(base: withLCAll)
        XCTAssertEqual(preservedLCAll["LC_ALL"], "en_US.UTF-8")
        XCTAssertNil(preservedLCAll["LC_CTYPE"])

        let withLang = ["LANG": "zh_CN.UTF-8", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let preservedLang = TTYInspector.tmuxEnvironment(base: withLang)
        XCTAssertEqual(preservedLang["LANG"], "zh_CN.UTF-8")
        XCTAssertNil(preservedLang["LC_CTYPE"])
    }

    func testTmuxQueryPreservesTabDelimitersUnderBareLaunchAgentEnvironment() throws {
        guard let tmux = TTYInspector.findTmuxExecutable() else {
            throw XCTSkip("tmux not installed")
        }
        let tmpDir = "/tmp/tv-tmux-locale-\(getpid())"
        try FileManager.default.createDirectory(
            atPath: tmpDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let bareEnv: [String: String] = [
            "HOME": "/Users/alice",
            "USER": "alice",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMUX_TMPDIR": tmpDir
        ]
        defer {
            let killProc = Process()
            killProc.executableURL = URL(fileURLWithPath: tmux)
            killProc.arguments = ["kill-server"]
            killProc.environment = bareEnv
            killProc.standardOutput = FileHandle.nullDevice
            killProc.standardError = FileHandle.nullDevice
            try? killProc.run()
            killProc.waitUntilExit()
            try? FileManager.default.removeItem(atPath: tmpDir)
        }

        let startProc = Process()
        startProc.executableURL = URL(fileURLWithPath: tmux)
        startProc.arguments = ["-f", "/dev/null", "new-session", "-d", "-s", "t", "sleep 10"]
        startProc.environment = bareEnv
        startProc.standardOutput = FileHandle.nullDevice
        startProc.standardError = FileHandle.nullDevice
        try startProc.run()
        startProc.waitUntilExit()
        XCTAssertEqual(startProc.terminationStatus, 0)

        let out = TTYInspector.runTmuxCommand(
            ["list-panes", "-a", "-F", "#{pane_id}\t#{pane_tty}\t#{pane_current_command}"],
            environment: bareEnv
        )
        let firstLine = out.split(separator: "\n").first.map(String.init) ?? ""
        let fields = firstLine.components(separatedBy: "\t")
        XCTAssertEqual(fields.count, 3, "expected tab-delimited fields under bare env, got: \(firstLine)")
        XCTAssertTrue(fields[0].hasPrefix("%"))
        XCTAssertTrue(fields[1].hasPrefix("/dev/ttys"))
        XCTAssertFalse(fields[2].isEmpty)
    }

    func testQuickAccessResignGuardSuppressesDismissDuringBiometricAndRestoresAfter() {
        var guardState = QuickAccessResignGuard()
        XCTAssertTrue(guardState.shouldDismissOnResignKey)

        // Biometric prompt triggered while Quick Access is visible.
        guardState.beginBiometric(quickAccessWasVisible: true)
        XCTAssertFalse(guardState.shouldDismissOnResignKey)

        let shouldReopen = guardState.finishBiometric()
        XCTAssertTrue(shouldReopen)
        // Stay suppressed during post-sheet refocus grace window.
        XCTAssertFalse(guardState.shouldDismissOnResignKey)

        guardState.completePostBiometricRefocus()
        XCTAssertTrue(guardState.shouldDismissOnResignKey)

        // Biometric prompt triggered when Quick Access was NOT visible.
        guardState.beginBiometric(quickAccessWasVisible: false)
        XCTAssertFalse(guardState.shouldDismissOnResignKey)
        XCTAssertFalse(guardState.finishBiometric())
        XCTAssertTrue(guardState.shouldDismissOnResignKey)
    }
}
