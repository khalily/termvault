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
}
