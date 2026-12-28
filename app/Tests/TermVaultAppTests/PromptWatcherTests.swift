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

    // MARK: - Remote SSH Prompt Detection Tests

    private func makeDirectSSHProcessRows() -> [ProcessRow] {
        let psOutput = """
        14128     1 ??       S    /Applications/Ghostty.app/Contents/MacOS/ghostty /Applications/Ghostty.app/Contents/MacOS/ghostty
        57488 14128 ttys024  Ss   /usr/bin/login /usr/bin/login -flp alice
        57490 57488 ttys024  S    -/bin/zsh -/bin/zsh
        57260 57490 ttys024  S+   ssh ssh dev.example.com
        """
        return TTYInspector.parseProcessTable(psOutput)
    }

    func testDirectRemoteSSHDetectsPromptViaAccessibilityScreenText() {
        let rows = makeDirectSSHProcessRows()
        let probes = TTYInspectionProbes(
            scanProcessTable: { rows },
            isSecureInputActive: { _ in false },
            readTTYFlags: { tty in tty == "/dev/ttys024" ? (isCanon: false, isEcho: false) : nil },
            resolveTmuxActivePane: { _ in nil },
            captureTmuxActivePromptLine: { _ in nil },
            readAXFocusedTerminalTail: { _ in
                AXTerminalTextSnapshot(text: "Last login: Fri Dec 25 10:00:00 2026 from 192.0.2.1\n~ kinit\nPassword for alice@EXAMPLE.COM:")
            }
        )

        let snap = TTYInspector.findActivePromptInFrontmostApp(
            frontAppPID: 14128,
            frontAppBundleID: GhosttyBridge.bundleIdentifier,
            frontAppName: "Ghostty",
            checkRemotePrompt: true,
            probes: probes
        )
        XCTAssertNotNil(snap)
        guard let snap else { return }
        if case .safePasswordPrompt = snap.terminal.safety {
            XCTAssertTrue(snap.terminal.safety.allowsDirectInjection)
        } else {
            XCTFail("expected safePasswordPrompt, got \(snap.terminal.safety)")
        }
        XCTAssertEqual(snap.terminal.tty, "/dev/ttys024")
        XCTAssertNil(snap.terminal.tmuxPaneID)
        XCTAssertNotNil(snap.autoPromptKey)
        XCTAssertTrue(snap.terminal.promptHint?.contains("kinit") == true, "expected promptHint to contain kinit, got: \(String(describing: snap.terminal.promptHint))")
        XCTAssertTrue(snap.terminal.promptHint?.contains("EXAMPLE.COM") == true, "expected promptHint to contain EXAMPLE.COM, got: \(String(describing: snap.terminal.promptHint))")
    }

    func testDirectRemoteSSHResetsAfterPromptLeavesActiveLine() {
        let rows = makeDirectSSHProcessRows()
        let probes = TTYInspectionProbes(
            scanProcessTable: { rows },
            isSecureInputActive: { _ in false },
            readTTYFlags: { tty in tty == "/dev/ttys024" ? (isCanon: false, isEcho: false) : nil },
            resolveTmuxActivePane: { _ in nil },
            captureTmuxActivePromptLine: { _ in nil },
            readAXFocusedTerminalTail: { _ in
                AXTerminalTextSnapshot(text: "~ kinit\nPassword for alice@EXAMPLE.COM:\n~ ")
            }
        )

        let snap = TTYInspector.findActivePromptInFrontmostApp(
            frontAppPID: 14128,
            frontAppBundleID: GhosttyBridge.bundleIdentifier,
            frontAppName: "Ghostty",
            checkRemotePrompt: true,
            probes: probes
        )
        XCTAssertNil(snap)
    }

    func testExtractActivePromptLineWithCursorOffsetIgnoresStatusBarAndWrappedPrompt() {
        // Case 1: Remote tmux status bar sits below cursor row.
        let withStatus = "Last login\n~ kinit\nPassword for alice@EXAMPLE.COM: \n\n\n[0] 0:kinit* \"dev\""
        let promptLine = "Password for alice@EXAMPLE.COM: "
        let promptRange = (withStatus as NSString).range(of: promptLine)
        let caretAtPromptEnd = promptRange.location + promptRange.length
        XCTAssertEqual(
            TTYInspector.extractActivePromptLine(fromScreenText: withStatus, cursorUTF16Offset: caretAtPromptEnd),
            "Password for alice@EXAMPLE.COM:"
        )

        // Case 2: Prompt exited back to shell on next row; cursor sits on shell row.
        let afterExit = "~ kinit\nPassword for alice@EXAMPLE.COM:\n➜ ~ "
        let caretAtShell = afterExit.utf16.count
        XCTAssertNil(
            TTYInspector.extractActivePromptLine(fromScreenText: afterExit, cursorUTF16Offset: caretAtShell)
        )

        // Case 3: Narrow wrapped prompt spanning two lines.
        let wrapped = "Password for alice@EXAMPLE.\nCOM:"
        XCTAssertEqual(
            TTYInspector.extractActivePromptLine(fromScreenText: wrapped, cursorUTF16Offset: wrapped.utf16.count),
            "Password for alice@EXAMPLE.COM:"
        )
    }

    func testDirectRemoteSSHDetectsKinitViaGhosttyFocusedTitleFallbackWhenAXUnavailable() {
        let rows = makeDirectSSHProcessRows()
        let probes = TTYInspectionProbes(
            scanProcessTable: { rows },
            isSecureInputActive: { _ in false },
            readTTYFlags: { tty in tty == "/dev/ttys024" ? (isCanon: false, isEcho: false) : nil },
            resolveTmuxActivePane: { _ in nil },
            captureTmuxActivePromptLine: { _ in nil },
            readAXFocusedTerminalTail: { _ in nil }
        )
        let focused = FocusedGhosttyTerminal(
            id: "term-24",
            tty: "/dev/ttys024",
            pid: 57260,
            title: "kinit"
        )

        let snap = TTYInspector.findActivePromptInFrontmostApp(
            frontAppPID: 14128,
            frontAppBundleID: GhosttyBridge.bundleIdentifier,
            frontAppName: "Ghostty",
            checkRemotePrompt: true,
            focusedGhostty: focused,
            probes: probes
        )
        XCTAssertNotNil(snap)
        guard let snap else { return }
        if case .remoteRawSession = snap.terminal.safety {
            XCTAssertTrue(snap.terminal.safety.allowsDirectInjection)
        } else {
            XCTFail("expected remoteRawSession, got \(snap.terminal.safety)")
        }
        XCTAssertEqual(snap.terminal.id, "term-24")
        XCTAssertEqual(snap.terminal.tty, "/dev/ttys024")
        XCTAssertEqual(snap.terminal.promptHint, "kinit")
        XCTAssertEqual(snap.autoPromptKey, "direct-title|/dev/ttys024|57260|kinit")
    }

    func testMatchesRemotePasswordCommandTitlePositivesAndNegatives() {
        let positives: [(String, String)] = [
            ("kinit", "kinit"),
            ("kinit alice@EXAMPLE.COM", "kinit"),
            ("kinit -f -l 7d alice@EXAMPLE.COM", "kinit"),
            ("/usr/bin/kinit", "kinit"),
            ("alice@dev.example.com: kinit", "kinit"),
            ("dev.example.com — kpasswd", "kpasswd"),
            ("passwd", "passwd")
        ]
        for (title, expected) in positives {
            XCTAssertEqual(
                TTYInspector.matchesRemotePasswordCommandTitle(title),
                expected,
                "expected '\(expected)' for title: \(title)"
            )
        }

        let negatives = [
            "~",
            "~/work/kinit",
            "/tmp/kinit",
            "vim kinit.go",
            "man kinit",
            "kinit -R",
            "kinit -kt /etc/krb5.keytab",
            "kinit --version",
            "sudo vim /etc/hosts",
            "ssh bastion.example.com",
            "zsh"
        ]
        for title in negatives {
            XCTAssertNil(
                TTYInspector.matchesRemotePasswordCommandTitle(title),
                "expected nil for title: \(title)"
            )
        }
    }

    func testMultiTabGhosttySelectsFocusedRemoteTTYOverBackgroundTabs() {
        let psOutput = """
        14128     1 ??       S    /Applications/Ghostty.app/Contents/MacOS/ghostty /Applications/Ghostty.app/Contents/MacOS/ghostty
        14134 14128 ttys004  Ss   /usr/bin/login /usr/bin/login -flp alice
        14137 14134 ttys004  S    -/bin/zsh -/bin/zsh
        14267 14137 ttys004  S+   tmux tmux a
        20100 14128 ttys010  Ss   /usr/bin/login /usr/bin/login -flp alice
        20101 20100 ttys010  S    -/bin/zsh -/bin/zsh
        20102 20101 ttys010  S+   ssh ssh bastion.example.com
        57488 14128 ttys024  Ss   /usr/bin/login /usr/bin/login -flp alice
        57490 57488 ttys024  S    -/bin/zsh -/bin/zsh
        57260 57490 ttys024  S+   ssh ssh dev.example.com
        """
        let rows = TTYInspector.parseProcessTable(psOutput)
        let probes = TTYInspectionProbes(
            scanProcessTable: { rows },
            isSecureInputActive: { _ in false },
            readTTYFlags: { tty in
                if tty == "/dev/ttys010" || tty == "/dev/ttys024" || tty == "/dev/ttys003" {
                    return (isCanon: false, isEcho: false)
                }
                return nil
            },
            resolveTmuxActivePane: { clientTTY in
                if clientTTY == "/dev/ttys004" {
                    return TmuxPaneInfo(paneID: "%16", paneTTY: "/dev/ttys003", currentCommand: "zsh", panePID: 57356, title: "work", cursorY: 10)
                }
                return nil
            },
            captureTmuxActivePromptLine: { _ in nil },
            readAXFocusedTerminalTail: { _ in
                AXTerminalTextSnapshot(text: "~ kinit\nPassword for alice@EXAMPLE.COM:")
            }
        )
        let focused = FocusedGhosttyTerminal(id: "term-24", tty: "/dev/ttys024", pid: 57260, title: "kinit")

        let detected = TTYInspector.findActivePromptInFrontmostApp(
            frontAppPID: 14128,
            frontAppBundleID: GhosttyBridge.bundleIdentifier,
            frontAppName: "Ghostty",
            checkRemotePrompt: true,
            focusedGhostty: focused,
            probes: probes
        )
        XCTAssertEqual(detected?.terminal.tty, "/dev/ttys024")
        XCTAssertEqual(detected?.terminal.id, "term-24")

        // Also test HUD inspection with NO active prompt (idle focused ssh tab must win over background tmux tab).
        let idleProbes = TTYInspectionProbes(
            scanProcessTable: { rows },
            isSecureInputActive: { _ in false },
            readTTYFlags: probes.readTTYFlags,
            resolveTmuxActivePane: probes.resolveTmuxActivePane,
            captureTmuxActivePromptLine: { _ in nil },
            readAXFocusedTerminalTail: { _ in AXTerminalTextSnapshot(text: "alice@dev:~$ ") }
        )
        let hudInfo = TTYInspector.inspectFrontmostTerminalForHUD(
            frontAppPID: 14128,
            frontAppBundleID: GhosttyBridge.bundleIdentifier,
            frontAppName: "Ghostty",
            focusedGhostty: FocusedGhosttyTerminal(id: "term-24", tty: "/dev/ttys024", pid: 57260, title: "dev"),
            probes: idleProbes
        )
        XCTAssertEqual(hudInfo?.tty, "/dev/ttys024")
        XCTAssertEqual(hudInfo?.id, "term-24")
        if case .remoteRawSession = hudInfo?.safety {
            XCTAssertTrue(hudInfo?.safety.allowsDirectInjection == true)
        } else {
            XCTFail("expected remoteRawSession for focused direct SSH tab, got \(String(describing: hudInfo?.safety))")
        }
    }

    func testInspectFrontmostTerminalForHUDReturnsRemoteRawSessionForDirectSSH() {
        let rows = makeDirectSSHProcessRows()
        let probes = TTYInspectionProbes(
            scanProcessTable: { rows },
            isSecureInputActive: { _ in false },
            readTTYFlags: { tty in tty == "/dev/ttys024" ? (isCanon: false, isEcho: false) : nil },
            resolveTmuxActivePane: { _ in nil },
            captureTmuxActivePromptLine: { _ in nil },
            readAXFocusedTerminalTail: { _ in AXTerminalTextSnapshot(text: "alice@dev:~$ ") }
        )

        let info = TTYInspector.inspectFrontmostTerminalForHUD(
            frontAppPID: 14128,
            frontAppBundleID: GhosttyBridge.bundleIdentifier,
            frontAppName: "Ghostty",
            probes: probes
        )
        XCTAssertNotNil(info)
        XCTAssertEqual(info?.tty, "/dev/ttys024")
        if case .remoteRawSession = info?.safety {
            XCTAssertTrue(info?.safety.allowsDirectInjection == true)
        } else {
            XCTFail("expected remoteRawSession, got \(String(describing: info?.safety))")
        }
    }

    func testTmuxCursorCaptureDetectsPromptAndClearsWhenCursorAdvances() throws {
        // 7-column parseTmuxClientOutput test.
        let output = "/dev/ttys004\t%12\t/dev/ttys008\tssh\t88166\tdev-host\t14\n"
        let parsed = TTYInspector.parseTmuxClientOutput(output, clientTTY: "/dev/ttys004")
        XCTAssertEqual(parsed?.cursorY, 14)

        guard TTYInspector.findTmuxExecutable() != nil else {
            throw XCTSkip("tmux not installed")
        }
        let socketName = "tv-cursor-test-\(getpid())"
        defer {
            _ = try? TmuxInjector.runTmux(["-L", socketName, "kill-server"])
        }

        // Start a pane with a prompt on row 1 and a simulated remote status bar on row 23 (bottom row),
        // keeping cursor positioned on row 1.
        let script = """
        printf 'hello\\nPassword for alice@EXAMPLE.COM: \\033[s\\033[24;1H[0] 0:kinit* "dev"\\033[u'
        sleep 10
        """
        let startRes = try TmuxInjector.runTmux([
            "-L", socketName, "-f", "/dev/null", "new-session", "-d", "-s", "s",
            "-x", "80", "-y", "24", "sh", "-c", script
        ])
        XCTAssertEqual(startRes.status, 0, startRes.stderr)
        usleep(300_000)

        let infoRes = try TmuxInjector.runTmux([
            "-L", socketName, "list-panes", "-a", "-F", "#{pane_id}\t#{cursor_y}"
        ])
        let parts = infoRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
        XCTAssertEqual(parts.count, 2)
        let paneID = parts[0]
        let cursorY = Int(parts[1])
        XCTAssertEqual(cursorY, 1)

        let matched = TTYInspector.captureTmuxCursorContext(paneID: paneID, cursorY: cursorY, socketName: socketName)
        XCTAssertEqual(matched, "Password for alice@EXAMPLE.COM:")

        // Now start a second window where cursor has moved past the password prompt onto a shell line.
        let afterScript = """
        printf 'hello\\nPassword for alice@EXAMPLE.COM:\\n~ '
        sleep 10
        """
        let afterRes = try TmuxInjector.runTmux([
            "-L", socketName, "new-window", "-t", "s:", "sh", "-c", afterScript
        ])
        XCTAssertEqual(afterRes.status, 0, afterRes.stderr)
        usleep(300_000)

        let panesRes = try TmuxInjector.runTmux([
            "-L", socketName, "list-panes", "-t", "s:1", "-F", "#{pane_id}\t#{cursor_y}"
        ])
        let afterParts = panesRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
        XCTAssertEqual(afterParts.count, 2)
        guard afterParts.count == 2 else { return }
        let cleared = TTYInspector.captureTmuxCursorContext(
            paneID: afterParts[0],
            cursorY: Int(afterParts[1]),
            socketName: socketName
        )
        XCTAssertNil(cleared)
    }

    func testAccessibilityReadRangeCapsLargeScrollbackAndRespectsValidCaret() {
        // Large buffer with valid caret near end -> bounded to maxChars, relative caret preserved.
        let caretPlan = TerminalAccessibilityReader.computeReadRange(
            totalChars: 100_000,
            visibleRange: nil,
            selectedRange: CFRange(location: 99_500, length: 0),
            maxChars: 4096
        )
        XCTAssertLessThanOrEqual(caretPlan.range.length, 4096)
        XCTAssertEqual(caretPlan.range.location + (caretPlan.relativeCaretUTF16 ?? -1), 99_500)

        // (0, 0) caret with visible range -> ignores bogus caret, takes tail of visible range capped to maxChars.
        let visiblePlan = TerminalAccessibilityReader.computeReadRange(
            totalChars: 100_000,
            visibleRange: CFRange(location: 80_000, length: 10_000),
            selectedRange: CFRange(location: 0, length: 0),
            maxChars: 4096
        )
        XCTAssertEqual(visiblePlan.range.location, 85_904)
        XCTAssertEqual(visiblePlan.range.length, 4096)
        XCTAssertNil(visiblePlan.relativeCaretUTF16)

        // No visible or valid caret -> tail of totalChars capped to maxChars.
        let tailPlan = TerminalAccessibilityReader.computeReadRange(
            totalChars: 100_000,
            visibleRange: nil,
            selectedRange: nil,
            maxChars: 4096
        )
        XCTAssertEqual(tailPlan.range.location, 95_904)
        XCTAssertEqual(tailPlan.range.length, 4096)
        XCTAssertNil(tailPlan.relativeCaretUTF16)
    }

    func testAccessibilityResolveTailHandlesGhosttyEmojiCountMismatchSmallAndLargeBuffers() {
        func ghosttySlice(_ text: String, _ range: CFRange) -> String? {
            guard range.location >= 0, range.length >= 0,
                  let swiftRange = Range(NSRange(location: range.location, length: range.length), in: text) else {
                return nil
            }
            return String(text[swiftRange])
        }

        // 1. Small buffer (<= maxChars) with emojis: String.count < utf16.count.
        let smallText = "🚀✨✅\n~ kinit\nPassword for alice@EXAMPLE.COM:"
        XCTAssertLessThan(smallText.count, smallText.utf16.count)
        let smallSnap = TerminalAccessibilityReader.resolveTerminalTail(
            totalChars: smallText.count,
            visibleRange: CFRange(location: 0, length: smallText.count),
            selectedRange: CFRange(location: 0, length: 0),
            maxChars: 4096,
            readRange: { ghosttySlice(smallText, $0) },
            readFullValue: { smallText }
        )
        XCTAssertNotNil(smallSnap)
        XCTAssertEqual(
            TTYInspector.extractActivePromptLine(
                fromScreenText: smallSnap?.text ?? "",
                cursorUTF16Offset: smallSnap?.cursorUTF16Offset
            ),
            "Password for alice@EXAMPLE.COM:"
        )

        // 2. Large buffer (> maxChars) with emojis: AXStringForRange misses trailing UTF-16 units.
        let largeEmojiText = String(repeating: "🚀", count: 20)
            + String(repeating: "a", count: 5000)
            + "\nPassword for alice@EXAMPLE.COM:"
        var largeEmojiReadFullCount = 0
        let largeEmojiSnap = TerminalAccessibilityReader.resolveTerminalTail(
            totalChars: largeEmojiText.count,
            visibleRange: CFRange(location: 0, length: largeEmojiText.count),
            selectedRange: CFRange(location: 0, length: 0),
            maxChars: 4096,
            readRange: { ghosttySlice(largeEmojiText, $0) },
            readFullValue: {
                largeEmojiReadFullCount += 1
                return largeEmojiText
            }
        )
        XCTAssertEqual(largeEmojiReadFullCount, 1)
        XCTAssertLessThanOrEqual(largeEmojiSnap?.text.utf16.count ?? Int.max, 4096)
        XCTAssertEqual(
            TTYInspector.extractActivePromptLine(
                fromScreenText: largeEmojiSnap?.text ?? "",
                cursorUTF16Offset: largeEmojiSnap?.cursorUTF16Offset
            ),
            "Password for alice@EXAMPLE.COM:"
        )

        // 3. Large ASCII-only buffer (> maxChars): stays on readRange and must NOT call readFullValue.
        let largeASCIIText = String(repeating: "a", count: 5000) + "\nPassword for alice@EXAMPLE.COM:"
        var asciiReadFullCalled = false
        let asciiSnap = TerminalAccessibilityReader.resolveTerminalTail(
            totalChars: largeASCIIText.count,
            visibleRange: CFRange(location: 0, length: largeASCIIText.count),
            selectedRange: CFRange(location: 0, length: 0),
            maxChars: 4096,
            readRange: { ghosttySlice(largeASCIIText, $0) },
            readFullValue: {
                asciiReadFullCalled = true
                return largeASCIIText
            }
        )
        XCTAssertFalse(asciiReadFullCalled)
        XCTAssertEqual(
            TTYInspector.extractActivePromptLine(
                fromScreenText: asciiSnap?.text ?? "",
                cursorUTF16Offset: asciiSnap?.cursorUTF16Offset
            ),
            "Password for alice@EXAMPLE.COM:"
        )

        // 4. Empty AXStringForRange fallback: must fall back to readFullValue instead of returning empty text.
        let fallbackText = "Password for alice@EXAMPLE.COM:"
        let emptyRangeSnap = TerminalAccessibilityReader.resolveTerminalTail(
            totalChars: 6000,
            visibleRange: nil,
            selectedRange: nil,
            maxChars: 4096,
            readRange: { _ in "" },
            readFullValue: { fallbackText }
        )
        XCTAssertEqual(emptyRangeSnap?.text, fallbackText)
    }

    // MARK: - Orca Terminal Detection Tests

    private func makeOrcaProcessRows(
        includeTerminalHost: Bool = true,
        includeDirectKinit: Bool = true,
        includeProviderExecKinit: Bool = true,
        includeTmuxClient: Bool = false,
        includePlainCommand: String? = nil
    ) -> [ProcessRow] {
        var lines: [String] = [
            "14128     1 ??       S    /Applications/Gh /Applications/Ghostty.app/Contents/MacOS/ghostty",
            "81610     1 ??       S    /Applications/Or /Applications/Orca.app/Contents/MacOS/Orca",
            "87146     1 ??       S    /Users/alice/Lib /Users/alice/Library/Application Support/orca/daemon-host/macos/terminal-host-abc/app.noindex/Orca Agents.app/Contents/MacOS/Orca Agents --max-semi-space-size=4 daemon-entry.js"
        ]
        if includeTerminalHost {
            lines.append("87211 87146 ??       Ss   /Users/alice/Lib /Users/alice/Library/Application Support/orca/daemon-host/macos/terminal-host-abc/app.noindex/Orca Agents.app/Contents/MacOS/orca-terminal-host --listen /Users/alice/Library/Application Support/orca/daemon/pty-host-v2.sock")
        }
        if includeProviderExecKinit {
            lines.append("64829 87146 ??       Ss   /Applications/Or /Applications/Orca.app/Contents/MacOS/orca-provider-exec --cli-input-fd7 -- agy acp")
            lines.append("64830 64829 ??       S    /Users/alice/.lo /Users/alice/.local/bin/agy acp")
            lines.append("64831 64830 ttys002  S+   /usr/bin/kinit /usr/bin/kinit alice@EXAMPLE.COM")
        }
        let hostPPID = includeTerminalHost ? 87211 : 1
        lines.append("1700 \(hostPPID) ttys028  Ss   /usr/bin/login   /usr/bin/login -flpq alice /bin/bash --noprofile --norc -p -c export SHELL=\"$1\"; shift; exec -l -- \"$@\" orca-tcc-login /bin/zsh /bin/zsh -l")
        lines.append("1702  1700 ttys028  S+   -/bin/zsh        -/bin/zsh -l")
        lines.append("79010 \(hostPPID) ttys029  Ss   /usr/bin/login   /usr/bin/login -flpq alice /bin/bash --noprofile --norc -p -c export SHELL=\"$1\"; shift; exec -l -- \"$@\" orca-tcc-login /bin/zsh /bin/zsh -l")
        if includeDirectKinit {
            lines.append("79020 79010 ttys029  S    -/bin/zsh        -/bin/zsh -l")
            lines.append("79500 79020 ttys029  S+   /usr/bin/kinit   /usr/bin/kinit alice@EXAMPLE.COM")
        } else if includeTmuxClient {
            lines.append("79020 79010 ttys029  S    -/bin/zsh        -/bin/zsh -l")
            lines.append("79501 79020 ttys029  S+   tmux             tmux attach")
            lines.append("84435     1 ??       Ss   tmux             tmux")
            lines.append("85378 84435 ttys023  Ss   /bin/zsh         /bin/zsh")
            lines.append("86112 85378 ttys023  S+   /usr/bin/kinit   /usr/bin/kinit alice@EXAMPLE.COM")
        } else if let plainCmd = includePlainCommand {
            lines.append("79020 79010 ttys029  S    -/bin/zsh        -/bin/zsh -l")
            lines.append("79502 79020 ttys029  S+   node             \(plainCmd)")
        } else {
            lines.append("79020 79010 ttys029  S+   -/bin/zsh        -/bin/zsh -l")
        }
        return TTYInspector.parseProcessTable(lines.joined(separator: "\n"))
    }

    func testIsSupportedTerminalRecognizesOrcaAndRejectsUnrelatedApps() {
        XCTAssertTrue(TTYInspector.isSupportedTerminal(bundleID: "com.stablyai.orca", name: "Orca"))
        XCTAssertTrue(TTYInspector.isSupportedTerminal(bundleID: "com.stablyai.orca-dev", name: "Orca Dev"))
        XCTAssertTrue(TTYInspector.isSupportedTerminal(bundleID: "com.stablyai.orca.nightly", name: "Orca Nightly"))
        XCTAssertFalse(TTYInspector.isSupportedTerminal(bundleID: "com.softfever3d.orca-slicer", name: "OrcaSlicer"))
        XCTAssertFalse(TTYInspector.isSupportedTerminal(bundleID: nil, name: "OrcaSlicer"))
        XCTAssertFalse(TTYInspector.isSupportedTerminal(bundleID: nil, name: "Orca"))
    }

    func testOrcaDetachedTerminalHostDetectsLocalKinitAndExcludesProviderExecPTYs() {
        let rows = makeOrcaProcessRows(
            includeTerminalHost: true,
            includeDirectKinit: true,
            includeProviderExecKinit: true
        )
        let probes = TTYInspectionProbes(
            scanProcessTable: { rows },
            isSecureInputActive: { _ in false },
            readTTYFlags: { tty in
                if tty == "/dev/ttys029" || tty == "/dev/ttys002" {
                    return (isCanon: true, isEcho: false)
                }
                return (isCanon: false, isEcho: false)
            },
            resolveTmuxActivePane: { _ in nil },
            captureTmuxActivePromptLine: { _ in nil },
            readAXFocusedTerminalTail: { _ in nil }
        )

        let outcome = TTYInspector.scanActivePromptInFrontmostApp(
            frontAppPID: 81610,
            frontAppBundleID: "com.stablyai.orca",
            frontAppName: "Orca",
            checkRemotePrompt: true,
            probes: probes
        )
        guard case let .detected(snap) = outcome else {
            XCTFail("expected detected Orca kinit prompt, got \(outcome)")
            return
        }
        XCTAssertEqual(snap.terminal.tty, "/dev/ttys029")
        XCTAssertEqual(snap.terminal.appPID, 81610)
        XCTAssertEqual(snap.terminal.appBundleID, "com.stablyai.orca")
        XCTAssertEqual(snap.terminal.promptHint, "kinit")
        XCTAssertEqual(snap.autoPromptKey, "direct|/dev/ttys029|79500")
        XCTAssertNil(snap.terminal.tmuxPaneID)
        XCTAssertFalse(snap.terminal.supportsDirectInjectionChannel)
        XCTAssertFalse(snap.terminal.willDirectInjectOnPrimaryAction)

        let hudInfo = TTYInspector.inspectFrontmostTerminalForHUD(
            frontAppPID: 81610,
            frontAppBundleID: "com.stablyai.orca",
            frontAppName: "Orca",
            probes: probes
        )
        XCTAssertEqual(hudInfo?.tty, "/dev/ttys029")
        XCTAssertEqual(hudInfo?.appPID, 81610)
        XCTAssertEqual(hudInfo?.appBundleID, "com.stablyai.orca")
        XCTAssertEqual(hudInfo?.promptHint, "kinit")
        XCTAssertNil(hudInfo?.tmuxPaneID)
        XCTAssertEqual(hudInfo?.supportsDirectInjectionChannel, false)
        XCTAssertEqual(hudInfo?.willDirectInjectOnPrimaryAction, false)

        // When ONLY orca-provider-exec ttys002 has kinit, Orca watcher must ignore it.
        let agentOnlyRows = makeOrcaProcessRows(
            includeTerminalHost: true,
            includeDirectKinit: false,
            includeProviderExecKinit: true
        )
        let agentOnlyProbes = TTYInspectionProbes(
            scanProcessTable: { agentOnlyRows },
            isSecureInputActive: { _ in false },
            readTTYFlags: probes.readTTYFlags,
            resolveTmuxActivePane: { _ in nil },
            captureTmuxActivePromptLine: { _ in nil },
            readAXFocusedTerminalTail: { _ in nil }
        )
        XCTAssertEqual(
            TTYInspector.scanActivePromptInFrontmostApp(
                frontAppPID: 81610,
                frontAppBundleID: "com.stablyai.orca",
                frontAppName: "Orca",
                checkRemotePrompt: true,
                probes: agentOnlyProbes
            ),
            .none
        )

        // When Ghostty is frontmost while Orca ttys029 has kinit, Ghostty scan must return .none.
        XCTAssertEqual(
            TTYInspector.scanActivePromptInFrontmostApp(
                frontAppPID: 14128,
                frontAppBundleID: GhosttyBridge.bundleIdentifier,
                frontAppName: "Ghostty",
                checkRemotePrompt: true,
                probes: probes
            ),
            .none
        )
    }

    func testOrcaDetectsTmuxKinitAndEnablesDirectInjection() {
        let rows = makeOrcaProcessRows(
            includeTerminalHost: true,
            includeDirectKinit: false,
            includeProviderExecKinit: false,
            includeTmuxClient: true
        )
        let probes = TTYInspectionProbes(
            scanProcessTable: { rows },
            isSecureInputActive: { _ in false },
            readTTYFlags: { tty in
                tty == "/dev/ttys023" ? (isCanon: true, isEcho: false) : (isCanon: false, isEcho: false)
            },
            resolveTmuxActivePane: { clientTTY in
                guard clientTTY == "/dev/ttys029" else { return nil }
                return TmuxPaneInfo(
                    paneID: "%8",
                    paneTTY: "/dev/ttys023",
                    currentCommand: "kinit",
                    panePID: 85378,
                    title: "kinit",
                    cursorY: 5
                )
            },
            captureTmuxActivePromptLine: { _ in nil },
            readAXFocusedTerminalTail: { _ in nil }
        )

        let outcome = TTYInspector.scanActivePromptInFrontmostApp(
            frontAppPID: 81610,
            frontAppBundleID: "com.stablyai.orca",
            frontAppName: "Orca",
            checkRemotePrompt: true,
            probes: probes
        )
        guard case let .detected(snap) = outcome else {
            XCTFail("expected detected Orca tmux kinit prompt, got \(outcome)")
            return
        }
        XCTAssertEqual(snap.terminal.tmuxPaneID, "%8")
        XCTAssertEqual(snap.terminal.appPID, 81610)
        XCTAssertEqual(snap.terminal.appBundleID, "com.stablyai.orca")
        XCTAssertTrue(snap.terminal.supportsDirectInjectionChannel)
        XCTAssertTrue(snap.terminal.willDirectInjectOnPrimaryAction)
    }

    func testOrcaDoesNotFalseTriggerFromBrowserSecureInputOnPlainEchoCommand() {
        let rows = makeOrcaProcessRows(
            includeTerminalHost: true,
            includeDirectKinit: false,
            includeProviderExecKinit: false,
            includePlainCommand: "pnpm dev"
        )
        final class CallCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.lock(); value += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let secureInputCalls = CallCounter()
        let probes = TTYInspectionProbes(
            scanProcessTable: { rows },
            isSecureInputActive: { _ in
                secureInputCalls.increment()
                return true
            },
            readTTYFlags: { _ in (isCanon: true, isEcho: true) },
            resolveTmuxActivePane: { _ in nil },
            captureTmuxActivePromptLine: { _ in nil },
            readAXFocusedTerminalTail: { _ in nil }
        )

        let outcome = TTYInspector.scanActivePromptInFrontmostApp(
            frontAppPID: 81610,
            frontAppBundleID: "com.stablyai.orca",
            frontAppName: "Orca",
            checkRemotePrompt: true,
            probes: probes
        )
        XCTAssertEqual(outcome, .none)
        XCTAssertEqual(secureInputCalls.count, 0)
    }

    func testOrcaTerminalHostRowFilteringAndLoginFallbackAnchor() {
        let candidateLines = [
            "100 1 ?? Ss /Users/alice/Lib /Users/alice/Library/Application Support/orca/daemon-host/macos/terminal-host-abc/app.noindex/Orca Agents.app/Contents/MacOS/orca-terminal-host --listen /Users/alice/Library/Application Support/orca/daemon/pty-host-v2.sock",
            "101 1 ?? Ss orca-terminal-host orca-terminal-host --listen /tmp/pty.sock",
            "102 1 ?? S  /usr/bin/grep /usr/bin/grep /Users/alice/Library/Application Support/orca/orca-terminal-host",
            "103 1 ?? S  /bin/sh /bin/sh -c /path/to/orca-terminal-host",
            "104 1 ?? S  /Users/alice/Lib /Users/alice/Library/Application Support/orca/Orca Agents.app/Contents/MacOS/Orca Agents --max-semi-space-size=4 daemon-entry.js",
            "105 1 ttys029 Ss orca-terminal-host orca-terminal-host --listen /tmp/pty.sock",
            "106 1 ?? S  python3 python3 /Users/alice/Library/Application Support/orca/orca-terminal-host",
            "107 1 ?? S  grep grep foo /Users/alice/Library/Application Support/orca/orca-terminal-host",
            "108 1 ?? S  /usr/bin/cat /usr/bin/cat docs/orca-terminal-host",
            "109 1 ?? S  /opt/homebrew/bi /opt/homebrew/bin/python3 docs/orca-terminal-host",
            "110 1 ?? Ss orca-terminal-ho orca-terminal-host -l /tmp/s --verbose",
            "111 1 ?? Ss /Users/alice/My  /Users/alice/My - Dir/Orca Agents.app/Contents/MacOS/orca-terminal-host --listen /tmp/s"
        ]
        let candidateRows = TTYInspector.parseProcessTable(candidateLines.joined(separator: "\n"))
        XCTAssertEqual(candidateRows.count, 12)
        XCTAssertTrue(TTYInspector.isOrcaTerminalHostRow(candidateRows[0]))
        XCTAssertTrue(TTYInspector.isOrcaTerminalHostRow(candidateRows[1]))
        XCTAssertFalse(TTYInspector.isOrcaTerminalHostRow(candidateRows[2]))
        XCTAssertFalse(TTYInspector.isOrcaTerminalHostRow(candidateRows[3]))
        XCTAssertFalse(TTYInspector.isOrcaTerminalHostRow(candidateRows[4]))
        XCTAssertFalse(TTYInspector.isOrcaTerminalHostRow(candidateRows[5]))
        XCTAssertFalse(TTYInspector.isOrcaTerminalHostRow(candidateRows[6]))
        XCTAssertFalse(TTYInspector.isOrcaTerminalHostRow(candidateRows[7]))
        XCTAssertFalse(TTYInspector.isOrcaTerminalHostRow(candidateRows[8]))
        XCTAssertFalse(TTYInspector.isOrcaTerminalHostRow(candidateRows[9]))
        XCTAssertTrue(TTYInspector.isOrcaTerminalHostRow(candidateRows[10]))
        XCTAssertTrue(TTYInspector.isOrcaTerminalHostRow(candidateRows[11]))

        let loginLines = [
            "200 1 ttys029 Ss /usr/bin/login /usr/bin/login -flpq alice /bin/bash --noprofile --norc -p -c export SHELL=\"$1\"; shift; exec -l -- \"$@\" orca-tcc-login /bin/zsh /bin/zsh -l",
            "201 1 ?? Ss /usr/bin/login /usr/bin/login -flpq alice orca-tcc-login /bin/zsh",
            "202 1 ttys029 Ss /usr/bin/login /usr/bin/login -flp alice /bin/bash -c exec -l /bin/zsh"
        ]
        let loginRows = TTYInspector.parseProcessTable(loginLines.joined(separator: "\n"))
        XCTAssertTrue(TTYInspector.isOrcaLoginSessionRow(loginRows[0]))
        XCTAssertFalse(TTYInspector.isOrcaLoginSessionRow(loginRows[1]))
        XCTAssertFalse(TTYInspector.isOrcaLoginSessionRow(loginRows[2]))

        let fallbackRows = makeOrcaProcessRows(
            includeTerminalHost: false,
            includeDirectKinit: true,
            includeProviderExecKinit: true
        )
        let probes = TTYInspectionProbes(
            scanProcessTable: { fallbackRows },
            isSecureInputActive: { _ in false },
            readTTYFlags: { tty in tty == "/dev/ttys029" || tty == "/dev/ttys002" ? (isCanon: true, isEcho: false) : (isCanon: false, isEcho: false) },
            resolveTmuxActivePane: { _ in nil },
            captureTmuxActivePromptLine: { _ in nil },
            readAXFocusedTerminalTail: { _ in nil }
        )

        let outcome = TTYInspector.scanActivePromptInFrontmostApp(
            frontAppPID: 81610,
            frontAppBundleID: "com.stablyai.orca",
            frontAppName: "Orca",
            checkRemotePrompt: true,
            probes: probes
        )
        guard case let .detected(snap) = outcome else {
            XCTFail("expected login fallback anchor to detect Orca kinit, got \(outcome)")
            return
        }
        XCTAssertEqual(snap.terminal.tty, "/dev/ttys029")
        XCTAssertEqual(snap.terminal.appPID, 81610)
    }

    func testOrcaTerminalRootPIDsIsolatesProdAndDevChannels() {
        let prodOnlyLines = [
            "81610 1 ?? S /Applications/Or /Applications/Orca.app/Contents/MacOS/Orca",
            "87211 1 ?? Ss /Users/alice/Lib /Users/alice/Library/Application Support/orca/daemon-host/macos/terminal-host-abc/app.noindex/Orca Agents.app/Contents/MacOS/orca-terminal-host --listen /Users/alice/Library/Application Support/orca/daemon/pty-host-v2.sock",
            "79010 87211 ttys029 Ss /usr/bin/login /usr/bin/login -flpq alice orca-tcc-login /bin/zsh"
        ]
        let prodOnlyRows = TTYInspector.parseProcessTable(prodOnlyLines.joined(separator: "\n"))
        XCTAssertEqual(
            TTYInspector.terminalRootPIDs(frontAppPID: 81610, frontAppBundleID: "com.stablyai.orca", rows: prodOnlyRows),
            Set([81610, 87211])
        )
        // orca-dev must NOT adopt prod host or fall back to prod login rows when a host row exists.
        XCTAssertEqual(
            TTYInspector.terminalRootPIDs(frontAppPID: 91000, frontAppBundleID: "com.stablyai.orca-dev", rows: prodOnlyRows),
            Set([91000])
        )

        let devOnlyLines = [
            "91000 1 ?? S /Applications/Or /Applications/Orca Dev.app/Contents/MacOS/Orca Dev",
            "97211 1 ?? Ss /Users/alice/Lib /Users/alice/Library/Application Support/orca-dev/daemon-host/macos/terminal-host-def/app.noindex/Orca Agents.app/Contents/MacOS/orca-terminal-host --listen /Users/alice/Library/Application Support/orca-dev/daemon/pty-host-v2.sock"
        ]
        let devOnlyRows = TTYInspector.parseProcessTable(devOnlyLines.joined(separator: "\n"))
        XCTAssertEqual(
            TTYInspector.terminalRootPIDs(frontAppPID: 81610, frontAppBundleID: "com.stablyai.orca", rows: devOnlyRows),
            Set([81610])
        )

        let bothRows = prodOnlyRows + devOnlyRows
        XCTAssertEqual(
            TTYInspector.terminalRootPIDs(frontAppPID: 81610, frontAppBundleID: "com.stablyai.orca", rows: bothRows),
            Set([81610, 87211])
        )
        XCTAssertEqual(
            TTYInspector.terminalRootPIDs(frontAppPID: 91000, frontAppBundleID: "com.stablyai.orca-dev", rows: bothRows),
            Set([91000, 97211])
        )
    }

    func testOrcaPIDWraparoundPrefersLeafEvenAcrossNonForegroundIntermediate() {
        let lines = [
            "81610 1 ?? S /Applications/Or /Applications/Orca.app/Contents/MacOS/Orca",
            "87211 1 ?? Ss orca-terminal-host orca-terminal-host --listen /tmp/pty.sock",
            "99499 87211 ttys029 Ss /usr/bin/login /usr/bin/login -flpq alice orca-tcc-login /bin/zsh",
            "99500 99499 ttys029 S+ -/bin/zsh -/bin/zsh -l",
            "99501 99500 ttys029 S  /bin/sh /bin/sh -c kinit",
            "1705  99501 ttys029 S+ /usr/bin/kinit /usr/bin/kinit alice@EXAMPLE.COM"
        ]
        let rows = TTYInspector.parseProcessTable(lines.joined(separator: "\n"))
        let probes = TTYInspectionProbes(
            scanProcessTable: { rows },
            isSecureInputActive: { _ in false },
            readTTYFlags: { tty in tty == "/dev/ttys029" ? (isCanon: true, isEcho: false) : nil },
            resolveTmuxActivePane: { _ in nil },
            captureTmuxActivePromptLine: { _ in nil },
            readAXFocusedTerminalTail: { _ in nil }
        )

        let outcome = TTYInspector.scanActivePromptInFrontmostApp(
            frontAppPID: 81610,
            frontAppBundleID: "com.stablyai.orca",
            frontAppName: "Orca",
            checkRemotePrompt: true,
            probes: probes
        )
        guard case let .detected(snap) = outcome else {
            XCTFail("expected wrapped-PID kinit leaf to be detected, got \(outcome)")
            return
        }
        XCTAssertEqual(snap.terminal.pid, 1705)
        XCTAssertEqual(snap.autoPromptKey, "direct|/dev/ttys029|1705")
    }

    @MainActor
    func testWatcherSimulatedFrontmostProviderDetectsAndResetsGate() {
        final class ProviderBox: @unchecked Sendable {
            private let lock = NSLock()
            var frontmost: FrontmostAppSnapshot?
            func get() -> FrontmostAppSnapshot? { lock.lock(); defer { lock.unlock() }; return frontmost }
            func set(_ val: FrontmostAppSnapshot?) { lock.lock(); frontmost = val; lock.unlock() }
        }

        let box = ProviderBox()
        box.set(FrontmostAppSnapshot(pid: 900, bundleID: "com.mitchellh.ghostty", name: "Ghostty"))

        let rows = TTYInspector.parseProcessTable(
            """
            900 1 ?? S /Applications/Ghostty.app/Contents/MacOS/Ghostty /Applications/Ghostty.app/Contents/MacOS/Ghostty
            901 900 ttys099 S+ /usr/bin/kinit /usr/bin/kinit alice@EXAMPLE.COM
            """
        )

        let watcher = TerminalPromptWatcher()
        watcher.inspectionProbes = TTYInspectionProbes(
            scanProcessTable: { rows },
            isSecureInputActive: { _ in false },
            readTTYFlags: { tty in tty == "/dev/ttys099" ? (isCanon: true, isEcho: false) : nil },
            resolveTmuxActivePane: { _ in nil },
            captureTmuxActivePromptLine: { _ in nil },
            readAXFocusedTerminalTail: { _ in nil }
        )
        watcher.simulatedFrontmostProvider = { box.get() }

        let detectedFirst = expectation(description: "first simulated prompt detected")
        let detectedSecond = expectation(description: "second simulated prompt detected after nil reset")
        var callCount = 0
        watcher.onPromptDetected = { info, key in
            callCount += 1
            XCTAssertEqual(info.appPID, 900)
            XCTAssertEqual(info.tty, "/dev/ttys099")
            XCTAssertEqual(key, "direct|/dev/ttys099|901")
            if callCount == 1 {
                detectedFirst.fulfill()
            } else if callCount == 2 {
                detectedSecond.fulfill()
            }
        }

        watcher.start()
        defer { watcher.stop() }
        wait(for: [detectedFirst], timeout: 2.0)

        box.set(nil)
        let waitReset = expectation(description: "gate reset tick")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            waitReset.fulfill()
        }
        wait(for: [waitReset], timeout: 1.5)

        box.set(FrontmostAppSnapshot(pid: 900, bundleID: "com.mitchellh.ghostty", name: "Ghostty"))
        wait(for: [detectedSecond], timeout: 2.0)
        XCTAssertEqual(callCount, 2)
    }

    // MARK: - Remote SSH Inside Tmux Detection Regression Tests

    func testDirectRemoteSSHInsideTmuxDetectsKinitWithoutAXCursorOffset() {
        let rows = makeDirectSSHProcessRows()
        let focused = FocusedGhosttyTerminal(
            id: "term-24",
            tty: "/dev/ttys024",
            pid: 57260,
            title: "ssh dev.example.com"
        )

        let statusBars = [
            // Default tmux status bar
            "[0] 0:kinit*                                        \"dev-host\" 19:23 28-Dec-26",
            // CJK window name in tmux status bar
            "[0] 0:开发*                                         \"dev-host\" 19:23 28-Dec-26",
            // Powerline tmux status bar (no [session] or * flag)
            " 0  0  kinit  1  zsh                            2026-12-28  19:23  dev-host ",
            // Oh-my-tmux style
            " ❐ 0 │ 1 kinit* │ 2 zsh                             19:23 │ 28 Dec │ alice │ dev-host ",
            // Catppuccin rounded pill style
            " main 0 kinit 1 zsh                           dev-host 19:23 ",
            // 2-line tmux status bar (primary on line 1, metrics on line 2)
            "[0] 0:bash*                                         \"dev-host\" 19:23 28-Dec-26\nCPU 12% | MEM 40%",
            // 2-line tmux status bar (metrics on line 1, primary on line 2)
            "CPU 12% | MEM 40%\n[0] 0:bash*                                         \"dev-host\" 19:23 28-Dec-26"
        ]

        for bar in statusBars {
            let screen = """
            alice@dev:~$ kinit
            Password for alice@EXAMPLE.COM:




            \(bar)
            """
            let probes = TTYInspectionProbes(
                scanProcessTable: { rows },
                isSecureInputActive: { _ in false },
                readTTYFlags: { tty in tty == "/dev/ttys024" ? (isCanon: false, isEcho: false) : nil },
                resolveTmuxActivePane: { _ in nil },
                captureTmuxActivePromptLine: { _ in nil },
                readAXFocusedTerminalTail: { _ in
                    // Ghostty returns selectedRange=(0,0) -> cursorUTF16Offset is nil.
                    AXTerminalTextSnapshot(text: screen, cursorUTF16Offset: nil)
                }
            )
            let snap = TTYInspector.findActivePromptInFrontmostApp(
                frontAppPID: 14128,
                frontAppBundleID: GhosttyBridge.bundleIdentifier,
                frontAppName: "Ghostty",
                checkRemotePrompt: true,
                focusedGhostty: focused,
                probes: probes
            )
            XCTAssertNotNil(snap, "expected remote tmux kinit prompt to be detected with status bar: \(bar)")
            XCTAssertEqual(snap?.terminal.tty, "/dev/ttys024")
            if case .safePasswordPrompt = snap?.terminal.safety {
                XCTAssertTrue(snap?.terminal.safety.allowsDirectInjection == true)
            } else {
                XCTFail("single-pane remote tmux prompt should be safePasswordPrompt, got \(String(describing: snap?.terminal.safety))")
            }
            XCTAssertTrue(snap?.terminal.promptHint?.contains("kinit") == true)
            XCTAssertTrue(snap?.autoPromptKey?.hasPrefix("direct-ax|/dev/ttys024|57260|") == true)

            // Once kinit exits and returns to shell above the same status bar, prompt must clear!
            let afterExitScreen = """
            alice@dev:~$ kinit
            Password for alice@EXAMPLE.COM:
            alice@dev:~$




            \(bar)
            """
            XCTAssertNil(
                TTYInspector.extractActivePromptLine(fromScreenText: afterExitScreen, cursorUTF16Offset: nil),
                "prompt must clear once shell returns above status bar: \(bar)"
            )
        }

        // Full scrolled pane (0 blank lines between prompt and status bar).
        let fullPane = "alice@dev:~$ kinit\nPassword for alice@EXAMPLE.COM:\n[0] 0:kinit*  \"dev-host\" 19:23 28-Dec-26"
        XCTAssertEqual(
            TTYInspector.extractActivePromptLine(fromScreenText: fullPane, cursorUTF16Offset: nil),
            "Password for alice@EXAMPLE.COM:"
        )
    }

    func testDirectRemoteSSHInsideTmuxSplitPanesDetectsPromptAndResets() {
        // 1. Vertical split: kinit in LEFT pane, active shell in RIGHT pane.
        let vSplitLeft = """
        alice@dev:~$ kinit                      │alice@dev:~$ ls
        Password for alice@EXAMPLE.COM:         │foo bar
                                                │alice@dev:~$
                                                │
                                                │
        [0] 0:zsh*                                          "dev-host" 19:23 28-Dec-26
        """
        let vSplitLeftMatch = TTYInspector.extractActivePromptMatch(fromScreenText: vSplitLeft, cursorUTF16Offset: nil)
        XCTAssertEqual(vSplitLeftMatch?.line, "Password for alice@EXAMPLE.COM:")
        XCTAssertEqual(vSplitLeftMatch?.isUnverifiedSplitPane, true)

        // Verify cursorless multi-pane match downgrades safety banner to yellow .remoteRawSession.
        let rows = makeDirectSSHProcessRows()
        let splitSnap = TTYInspector.findActivePromptInFrontmostApp(
            frontAppPID: 14128,
            frontAppBundleID: GhosttyBridge.bundleIdentifier,
            frontAppName: "Ghostty",
            checkRemotePrompt: true,
            focusedGhostty: FocusedGhosttyTerminal(id: "term-24", tty: "/dev/ttys024", pid: 57260, title: "ssh dev.example.com"),
            probes: TTYInspectionProbes(
                scanProcessTable: { rows },
                isSecureInputActive: { _ in false },
                readTTYFlags: { tty in tty == "/dev/ttys024" ? (isCanon: false, isEcho: false) : nil },
                resolveTmuxActivePane: { _ in nil },
                captureTmuxActivePromptLine: { _ in nil },
                readAXFocusedTerminalTail: { _ in AXTerminalTextSnapshot(text: vSplitLeft, cursorUTF16Offset: nil) }
            )
        )
        if case .remoteRawSession = splitSnap?.terminal.safety {
            XCTAssertTrue(splitSnap?.terminal.safety.allowsDirectInjection == true)
        } else {
            XCTFail("cursorless multi-pane split match must downgrade to remoteRawSession, got \(String(describing: splitSnap?.terminal.safety))")
        }

        // 2. Vertical split: kinit in RIGHT pane, active shell in LEFT pane.
        let vSplitRight = """
        alice@dev:~$ ls                         │alice@dev:~$ kinit
        foo bar                                 │Password for alice@EXAMPLE.COM:
        alice@dev:~$                            │
                                                │
        [0] 0:zsh*                                          "dev-host" 19:23 28-Dec-26
        """
        XCTAssertEqual(
            TTYInspector.extractActivePromptLine(fromScreenText: vSplitRight, cursorUTF16Offset: nil),
            "Password for alice@EXAMPLE.COM:"
        )

        // 3. Vertical split with wrapped prompt in narrow LEFT pane.
        let vSplitWrapped = """
        Password for alice@EXAMPLE.             │alice@dev:~$ ls
        COM:                                    │foo bar
                                                │alice@dev:~$
        [0] 0:zsh*                                          "dev-host" 19:23 28-Dec-26
        """
        XCTAssertEqual(
            TTYInspector.extractActivePromptLine(fromScreenText: vSplitWrapped, cursorUTF16Offset: nil),
            "Password for alice@EXAMPLE.COM:"
        )

        // 4. Vertical split with BMP emoji (✅) & CJK in LEFT pane + Starship box prompt (╭─/╰─) in RIGHT pane.
        let vSplitEmojiAndBox = """
        ✅ kinit                                │╭─alice@dev ~/work
        请输入密码：                            │╰─$ ls
                                                │file.txt
        [0] 0:zsh*                                          "dev-host" 19:23 28-Dec-26
        """
        XCTAssertEqual(
            TTYInspector.extractActivePromptLine(fromScreenText: vSplitEmojiAndBox, cursorUTF16Offset: nil),
            "请输入密码："
        )

        // 5. Horizontal split: kinit in TOP pane, logs in BOTTOM pane (both bottom and top status bars).
        let hSplitTop = """
        alice@dev:~$ kinit
        Password for alice@EXAMPLE.COM:


        ────────────────────────────────────────────────────────────────────────────────
        alice@dev:~$ tail -f app.log
        INFO ok

        [0] 0:zsh*                                          "dev-host" 19:23 28-Dec-26
        """
        XCTAssertEqual(
            TTYInspector.extractActivePromptLine(fromScreenText: hSplitTop, cursorUTF16Offset: nil),
            "Password for alice@EXAMPLE.COM:"
        )

        let hSplitStatusTop = """
        [0] 0:zsh*                                          "dev-host" 19:23 28-Dec-26
        alice@dev:~$ kinit
        Password for alice@EXAMPLE.COM:

        ────────────────────────────────────────────────────────────────────────────────
        alice@dev:~$ tail -f app.log
        INFO ok
        """
        XCTAssertEqual(
            TTYInspector.extractActivePromptLine(fromScreenText: hSplitStatusTop, cursorUTF16Offset: nil),
            "Password for alice@EXAMPLE.COM:"
        )

        // 6. Main-vertical mixed split (1 left + 2 stacked right): after kinit exits in LEFT pane,
        // right-side horizontal divider (`├───`) must NOT slice the left pane and re-expose stale prompt!
        let mainVerticalCleared = """
        alice@dev:~$ kinit                      │alice@dev:~$ top
        Password for alice@EXAMPLE.COM:         │PID USER COMMAND
        alice@dev:~$ ls                         ├───────────────────────────────────────
        file1                                   │alice@dev:~$ ls
        alice@dev:~$                            │foo
        [0] 0:zsh*                                          "dev-host" 19:23 28-Dec-26
        """
        XCTAssertNil(
            TTYInspector.extractActivePromptLine(fromScreenText: mainVerticalCleared, cursorUTF16Offset: nil)
        )

        // 7. Cursor-verified AX offset inside vertical split marks match as verified (not unverified split).
        let vSplitCursorLine = "Password for alice@EXAMPLE.COM:         │foo bar"
        let caretInLeftPane = ("Password for alice@EXAMPLE.COM: " as NSString).length
        let verifiedMatch = TTYInspector.extractActivePromptMatch(
            fromScreenText: vSplitCursorLine,
            cursorUTF16Offset: caretInLeftPane
        )
        XCTAssertEqual(verifiedMatch?.line, "Password for alice@EXAMPLE.COM:")
        XCTAssertEqual(verifiedMatch?.isUnverifiedSplitPane, false)

        // 8. After kinit exits in split pane, must return nil.
        let vSplitCleared = """
        alice@dev:~$ kinit                      │alice@dev:~$ ls
        Password for alice@EXAMPLE.COM:         │foo bar
        alice@dev:~$                            │alice@dev:~$
                                                │
        [0] 0:zsh*                                          "dev-host" 19:23 28-Dec-26
        """
        XCTAssertNil(
            TTYInspector.extractActivePromptLine(fromScreenText: vSplitCleared, cursorUTF16Offset: nil)
        )
    }

    func testExtractActivePromptLineDoesNotFalsePositiveOnShellPromptsOrTables() {
        let negatives = [
            // Powerlevel10k rainbow RPROMPT with powerline arrows + clock right after kinit exits
            "alice@dev:~$ kinit\nPassword for alice@EXAMPLE.COM:\n ~/work   main                                    ✔  19:23:05 ",
            // Powerlevel10k with non-zero exit code + directory path
            "alice@dev:~$ kinit\nPassword for alice@EXAMPLE.COM:\n 1  /var/log   main                              19:23:05 ",
            // Starship prompt with right-side clock
            "alice@dev:~$ kinit\nPassword for alice@EXAMPLE.COM:\n❯                                                          19:23:05",
            // Root prompt with clock before '#'
            "alice@dev:~$ kinit\nPassword for alice@EXAMPLE.COM:\nroot@dev 19:23#",
            // Fish / custom '>' prompt
            "alice@dev:~$ kinit\nPassword for alice@EXAMPLE.COM:\nhost:/var/log>",
            // Bracketed log/error/job-PID lines right after password prompt
            "alice@dev:~$ kinit\nPassword for alice@EXAMPLE.COM:\n[ERROR] 19:23:05 Authentication failed",
            "alice@dev:~$ kinit\nPassword for alice@EXAMPLE.COM:\n[INFO] 401 Unauthorized",
            "alice@dev:~$ kinit\nPassword for alice@EXAMPLE.COM:\n[1] 48291",
            "alice@dev:~$ kinit\nPassword for alice@EXAMPLE.COM:\n[sudo] 1 incorrect password attempt",
            // Error printed after wrong password
            "alice@dev:~$ kinit\nPassword for alice@EXAMPLE.COM:\nkinit: Password incorrect",
            // Short decorative divider after Password: inside single tmux pane
            "alice@dev:~$ kinit\nPassword for alice@EXAMPLE.COM:\n────────\nLogin complete\n[0] 0:zsh*  \"dev-host\" 19:23 28-Dec-26",
            // tmux ls output
            "Password for alice@EXAMPLE.COM:\n0: 1 windows (created Mon Dec 28 19:00:00 2026)",
            // CLI box table followed by shell prompt
            """
            ┌─────────────────────────┬──────────┐
            │ Password for alice:     │ secret   │
            └─────────────────────────┴──────────┘
            alice@dev:~$
            """
        ]
        for screen in negatives {
            XCTAssertNil(
                TTYInspector.extractActivePromptLine(fromScreenText: screen, cursorUTF16Offset: nil),
                "must NOT falsely detect prompt for screen:\n\(screen)"
            )
        }
    }

    func testNestedLocalTmuxRemoteTmuxVerticalSplitDetectsPromptUsingCursorX() throws {
        // 8-column parseTmuxClientOutput test (includes cursor_x).
        let output = "/dev/ttys004\t%12\t/dev/ttys008\tssh\t88166\tdev-host\t14\t32\n"
        let parsed = TTYInspector.parseTmuxClientOutput(output, clientTTY: "/dev/ttys004")
        XCTAssertEqual(parsed?.cursorY, 14)
        XCTAssertEqual(parsed?.cursorX, 32)

        guard TTYInspector.findTmuxExecutable() != nil else {
            throw XCTSkip("tmux not installed")
        }
        let socketName = "tv-vsplit-test-\(getpid())"
        defer {
            _ = try? TmuxInjector.runTmux(["-L", socketName, "kill-server"])
        }

        // Simulate an outer local tmux pane displaying a remote vertically-split tmux line
        // with cursor positioned in the left pane after "Password for alice@EXAMPLE.COM: ".
        let script = """
        printf 'alice@dev:~$ kinit                      │alice@dev:~$ ls\\nPassword for alice@EXAMPLE.COM:         │foo bar\\033[2;33H'
        sleep 10
        """
        let startRes = try TmuxInjector.runTmux([
            "-L", socketName, "-f", "/dev/null", "new-session", "-d", "-s", "s",
            "-x", "80", "-y", "12", "sh", "-c", script
        ])
        XCTAssertEqual(startRes.status, 0, startRes.stderr)
        usleep(300_000)

        let infoRes = try TmuxInjector.runTmux([
            "-L", socketName, "list-panes", "-a", "-F", "#{pane_id}\t#{cursor_y}\t#{cursor_x}"
        ])
        let parts = infoRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
        XCTAssertEqual(parts.count, 3)
        guard parts.count == 3 else { return }

        let matched = TTYInspector.captureTmuxCursorContext(
            paneID: parts[0],
            cursorY: Int(parts[1]),
            cursorX: Int(parts[2]),
            socketName: socketName
        )
        XCTAssertEqual(matched, "Password for alice@EXAMPLE.COM:")
    }

    func testMatchesRemotePasswordCommandTitleSupportsTmuxSetTitlesFormat() {
        XCTAssertEqual(TTYInspector.matchesRemotePasswordCommandTitle("0:0:kinit - \"dev.example.com\""), "kinit")
        XCTAssertEqual(TTYInspector.matchesRemotePasswordCommandTitle("work:2:kpasswd - \"dev\""), "kpasswd")
        XCTAssertEqual(TTYInspector.matchesRemotePasswordCommandTitle("main:0:passwd"), "passwd")
        XCTAssertNil(TTYInspector.matchesRemotePasswordCommandTitle("0:0:zsh - \"dev.example.com\""))
        XCTAssertNil(TTYInspector.matchesRemotePasswordCommandTitle("0:0:vim - \"kinit.go\""))
        XCTAssertNil(TTYInspector.matchesRemotePasswordCommandTitle("man:1:passwd"))
        XCTAssertNil(TTYInspector.matchesRemotePasswordCommandTitle("0:-1:kinit"))
    }
}
