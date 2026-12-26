import Foundation
import XCTest
@testable import TermVaultCore

final class UIHelpersTests: XCTestCase {
    func testPasswordEditorAutoTypePresetsAvoidDuplicateCustomTag() {
        let presetSequences = PasswordEditorSheet.autoTypePresets.map(\.sequence)
        XCTAssertEqual(presetSequences, [
            "{PASSWORD}{ENTER}",
            "{PASSWORD}{TOTP}{ENTER}",
            "{PASSWORD}{ENTER}{DELAY 1500}{TOTP}{ENTER}"
        ])
        XCTAssertEqual(Set(presetSequences).count, presetSequences.count)

        for preset in presetSequences {
            XCTAssertFalse(
                PasswordEditorSheet.shouldShowCustomAutoTypeOption(for: preset),
                "preset \(preset) must not duplicate the custom Picker tag"
            )
        }

        XCTAssertTrue(PasswordEditorSheet.shouldShowCustomAutoTypeOption(for: "{USERNAME}{TAB}{PASSWORD}{ENTER}"))
        XCTAssertTrue(PasswordEditorSheet.shouldShowCustomAutoTypeOption(for: ""))
    }

    func testPasswordRevealAccessibilityLabels() {
        XCTAssertEqual(MainVaultView.passwordRevealAccessibilityLabel(revealed: false), "显示密码")
        XCTAssertEqual(MainVaultView.passwordRevealAccessibilityLabel(revealed: true), "隐藏密码")
    }

    func testPasswordGeneratorProducesStrongPassword() {
        let generated = PasswordGenerator.generate(length: 24, includeSymbols: true)
        XCTAssertEqual(generated.count, 24)
        let strength = PasswordGenerator.strengthScore(generated)
        XCTAssertEqual(strength.label, "极强")
        XCTAssertEqual(strength.score, 1.0, accuracy: 0.001)
    }

    @MainActor
    func testShouldRefreshSelectedTOTPDecision() throws {
        func makeSecret(hasTOTP: Bool, withCode: Bool) throws -> EntrySecret {
            let totpJSON = withCode ? #"{"value":"123456","remainingSeconds":15,"period":30}"# : "null"
            let raw = """
            {
              "uuid": "00000000000000000000000000000001",
              "kind": "terminal_password",
              "title": "bastion-totp",
              "username": "alice",
              "url": "ssh://bastion.example.com",
              "tags": ["e2e"],
              "groupName": "Root",
              "favorite": true,
              "inRecycleBin": false,
              "hasTOTP": \(hasTOTP),
              "autoTypeSequence": "{PASSWORD}{TOTP}{ENTER}",
              "sshAttachment": null,
              "sshAddAtOpen": false,
              "sshRemoveAtClose": false,
              "sshConfirm": false,
              "historyCount": 0,
              "password": "",
              "notes": "",
              "totpURI": null,
              "totp": \(totpJSON),
              "customFields": null
            }
            """
            return try JSONDecoder().decode(EntrySecret.self, from: Data(raw.utf8))
        }

        let totpEntry = try makeSecret(hasTOTP: true, withCode: true)
        let totpFlagOnly = try makeSecret(hasTOTP: true, withCode: false)
        let plainEntry = try makeSecret(hasTOTP: false, withCode: false)

        XCTAssertFalse(AppModel.shouldRefreshSelectedTOTP(isMainWindowVisible: false, isUnlocked: true, selectedSecret: totpEntry))
        XCTAssertFalse(AppModel.shouldRefreshSelectedTOTP(isMainWindowVisible: true, isUnlocked: false, selectedSecret: totpEntry))
        XCTAssertFalse(AppModel.shouldRefreshSelectedTOTP(isMainWindowVisible: true, isUnlocked: true, selectedSecret: nil))
        XCTAssertFalse(AppModel.shouldRefreshSelectedTOTP(isMainWindowVisible: true, isUnlocked: true, selectedSecret: plainEntry))
        XCTAssertTrue(AppModel.shouldRefreshSelectedTOTP(isMainWindowVisible: true, isUnlocked: true, selectedSecret: totpEntry))
        XCTAssertTrue(AppModel.shouldRefreshSelectedTOTP(isMainWindowVisible: true, isUnlocked: true, selectedSecret: totpFlagOnly))
    }

    @MainActor
    func testRankEntriesPrioritizesPromptHintOverOuterSSHHost() throws {
        func makeEntry(uuid: String, title: String, url: String, tags: [String]) throws -> EntrySummary {
            let tagsJSON = try String(decoding: JSONEncoder().encode(tags), as: UTF8.self)
            let raw = """
            {
              "uuid": "\(uuid)",
              "kind": "terminal_password",
              "title": "\(title)",
              "username": "alice",
              "url": "\(url)",
              "tags": \(tagsJSON),
              "groupName": "Root",
              "favorite": false,
              "inRecycleBin": false,
              "hasTOTP": false,
              "autoTypeSequence": "{PASSWORD}{ENTER}",
              "sshAttachment": null,
              "sshAddAtOpen": false,
              "sshRemoveAtClose": false,
              "sshConfirm": false,
              "lastModified": null,
              "historyCount": 0
            }
            """
            return try JSONDecoder().decode(EntrySummary.self, from: Data(raw.utf8))
        }

        let devHost = try makeEntry(uuid: "0001", title: "dev.example.com", url: "ssh://dev.example.com", tags: ["dev"])
        let kinit = try makeEntry(uuid: "0002", title: "kinit", url: "krb5://EXAMPLE.COM", tags: ["kerberos"])
        let bastion = try makeEntry(uuid: "0003", title: "bastion.example.com", url: "ssh://bastion.example.com", tags: ["jump"])
        let ecs = try makeEntry(uuid: "0004", title: "ecs", url: "ssh://ecs", tags: ["prod"])

        let kinitAXTerm = GhosttyTerminalInfo(
            id: "term-24",
            name: "Ghostty · ssh dev.example.com",
            tty: "/dev/ttys024",
            pid: 57260,
            safety: .safePasswordPrompt(terminalTitle: "Ghostty · ssh dev.example.com"),
            foregroundCommand: "ssh dev.example.com",
            promptHint: "kinit Password for alice@EXAMPLE.COM:"
        )
        let rankedAX = AppModel.rankEntries([devHost, kinit], query: "", terminal: kinitAXTerm)
        XCTAssertEqual(rankedAX.first?.title, "kinit")

        let kinitTitleTerm = GhosttyTerminalInfo(
            id: "term-24",
            name: "Ghostty · kinit",
            tty: "/dev/ttys024",
            pid: 57260,
            safety: .remoteRawSession(terminalTitle: "Ghostty · kinit", command: "ssh dev.example.com"),
            foregroundCommand: "ssh dev.example.com",
            promptHint: "kinit"
        )
        let rankedTitle = AppModel.rankEntries([devHost, kinit], query: "", terminal: kinitTitleTerm)
        XCTAssertEqual(rankedTitle.first?.title, "kinit")

        let nestedSSHTerm = GhosttyTerminalInfo(
            id: "term-25",
            name: "Ghostty · ssh bastion.example.com",
            tty: "/dev/ttys025",
            pid: 57261,
            safety: .safePasswordPrompt(terminalTitle: "Ghostty · ssh bastion.example.com"),
            foregroundCommand: "ssh bastion.example.com",
            promptHint: "alice@ecs's password:"
        )
        let rankedNested = AppModel.rankEntries([bastion, ecs], query: "", terminal: nestedSSHTerm)
        XCTAssertEqual(rankedNested.first?.title, "ecs")
    }

    @MainActor
    func testPreviousExternalAppPIDIgnoresSelfAndNil() {
        XCTAssertEqual(AppModel.previousExternalAppPID(frontmostPID: nil, selfPID: 4200), 0)
        XCTAssertEqual(AppModel.previousExternalAppPID(frontmostPID: 0, selfPID: 4200), 0)
        XCTAssertEqual(AppModel.previousExternalAppPID(frontmostPID: -1, selfPID: 4200), 0)
        XCTAssertEqual(AppModel.previousExternalAppPID(frontmostPID: 4200, selfPID: 4200), 0)
        XCTAssertEqual(AppModel.previousExternalAppPID(frontmostPID: 9999, selfPID: 4200), 9999)
    }

    func testQuickAccessBannerContentReflectsAppAndInjectionChannel() {
        let ghosttyTmux = GhosttyTerminalInfo(
            id: "%8",
            name: "tmux · kinit",
            tty: "/dev/ttys023",
            pid: 1001,
            safety: .safePasswordPrompt(terminalTitle: "tmux · kinit"),
            foregroundCommand: "kinit",
            tmuxPaneID: "%8",
            appBundleID: GhosttyBridge.bundleIdentifier,
            appPID: 14128
        )
        let ghosttyTmuxBanner = QuickAccessView.bannerContent(for: ghosttyTmux)
        XCTAssertEqual(ghosttyTmuxBanner.title, "Ghostty · tmux · kinit")
        XCTAssertTrue(ghosttyTmuxBanner.subtitle.contains("检测到无回显密码框"))
        XCTAssertTrue(ghosttyTmuxBanner.subtitle.contains("安全直写注入"))

        let ghosttyDirect = GhosttyTerminalInfo(
            id: "/dev/ttys024",
            name: "Ghostty · kinit",
            tty: "/dev/ttys024",
            pid: 1002,
            safety: .safePasswordPrompt(terminalTitle: "Ghostty · kinit"),
            foregroundCommand: "kinit",
            tmuxPaneID: nil,
            appBundleID: GhosttyBridge.bundleIdentifier,
            appPID: 14128
        )
        let ghosttyDirectBanner = QuickAccessView.bannerContent(for: ghosttyDirect)
        XCTAssertEqual(ghosttyDirectBanner.title, "Ghostty · kinit")
        XCTAssertTrue(ghosttyDirectBanner.subtitle.contains("安全直写注入"))

        let orcaDirect = GhosttyTerminalInfo(
            id: "/dev/ttys029",
            name: "Orca · kinit",
            tty: "/dev/ttys029",
            pid: 1003,
            safety: .safePasswordPrompt(terminalTitle: "Orca · kinit"),
            foregroundCommand: "kinit",
            tmuxPaneID: nil,
            appBundleID: "com.stablyai.orca",
            appPID: 81610
        )
        let orcaDirectBanner = QuickAccessView.bannerContent(for: orcaDirect)
        XCTAssertEqual(orcaDirectBanner.title, "Orca · kinit")
        XCTAssertTrue(orcaDirectBanner.subtitle.contains("检测到无回显密码框"))
        XCTAssertTrue(orcaDirectBanner.subtitle.contains("隐匿复制并切回 Orca ⌘V"))

        let orcaTmux = GhosttyTerminalInfo(
            id: "%8",
            name: "tmux · kinit",
            tty: "/dev/ttys023",
            pid: 1004,
            safety: .safePasswordPrompt(terminalTitle: "tmux · kinit"),
            foregroundCommand: "kinit",
            tmuxPaneID: "%8",
            appBundleID: "com.stablyai.orca",
            appPID: 81610
        )
        let orcaTmuxBanner = QuickAccessView.bannerContent(for: orcaTmux)
        XCTAssertEqual(orcaTmuxBanner.title, "Orca · tmux · kinit")
        XCTAssertTrue(orcaTmuxBanner.subtitle.contains("安全直写注入"))

        let ghosttyEmptyTTY = GhosttyTerminalInfo(
            id: "",
            name: "Ghostty",
            tty: "",
            pid: 14128,
            safety: .safePasswordPrompt(terminalTitle: "Ghostty"),
            foregroundCommand: "kinit",
            tmuxPaneID: nil,
            appBundleID: GhosttyBridge.bundleIdentifier,
            appPID: 14128
        )
        XCTAssertFalse(ghosttyEmptyTTY.supportsDirectInjectionChannel)
        XCTAssertFalse(ghosttyEmptyTTY.willDirectInjectOnPrimaryAction)
        let ghosttyEmptyTTYBanner = QuickAccessView.bannerContent(for: ghosttyEmptyTTY)
        XCTAssertEqual(ghosttyEmptyTTYBanner.title, "Ghostty")
        XCTAssertTrue(ghosttyEmptyTTYBanner.subtitle.contains("隐匿复制并切回 Ghostty ⌘V"))

        let orcaDevDirect = GhosttyTerminalInfo(
            id: "/dev/ttys030",
            name: "Orca Dev · kinit",
            tty: "/dev/ttys030",
            pid: 1005,
            safety: .safePasswordPrompt(terminalTitle: "Orca Dev · kinit"),
            foregroundCommand: "kinit",
            tmuxPaneID: nil,
            appBundleID: "com.stablyai.orca-dev",
            appPID: 91000
        )
        let orcaDevBanner = QuickAccessView.bannerContent(for: orcaDevDirect)
        XCTAssertEqual(orcaDevBanner.title, "Orca Dev · kinit")
        XCTAssertTrue(orcaDevBanner.subtitle.contains("隐匿复制并切回 Orca Dev ⌘V"))

        let orcaDevBlocked = GhosttyTerminalInfo(
            id: "",
            name: "Orca Dev",
            tty: "",
            pid: 91000,
            safety: .plainEchoBlocked(terminalTitle: "Orca Dev", command: "shell"),
            foregroundCommand: "",
            tmuxPaneID: nil,
            appBundleID: "com.stablyai.orca-dev",
            appPID: 91000
        )
        XCTAssertEqual(QuickAccessView.bannerContent(for: orcaDevBlocked).title, "已拦截自动输入 · Orca Dev (shell)")

        let orcaRemote = GhosttyTerminalInfo(
            id: "/dev/ttys029",
            name: "Orca · ssh dev.example.com",
            tty: "/dev/ttys029",
            pid: 1006,
            safety: .remoteRawSession(terminalTitle: "Orca · ssh dev.example.com", command: "ssh dev.example.com"),
            foregroundCommand: "ssh dev.example.com",
            tmuxPaneID: nil,
            appBundleID: "com.stablyai.orca",
            appPID: 81610
        )
        let orcaRemoteBanner = QuickAccessView.bannerContent(for: orcaRemote)
        XCTAssertEqual(orcaRemoteBanner.title, "Orca · ssh dev.example.com (ssh dev.example.com)")
        XCTAssertTrue(orcaRemoteBanner.subtitle.contains("远端会话 Raw 模式"))
        XCTAssertTrue(orcaRemoteBanner.subtitle.contains("隐匿复制并切回 Orca ⌘V"))

        let ghosttyRemote = GhosttyTerminalInfo(
            id: "/dev/ttys024",
            name: "Ghostty · kinit",
            tty: "/dev/ttys024",
            pid: 1007,
            safety: .remoteRawSession(terminalTitle: "Ghostty · kinit", command: "ssh dev.example.com"),
            foregroundCommand: "ssh dev.example.com",
            tmuxPaneID: nil,
            appBundleID: GhosttyBridge.bundleIdentifier,
            appPID: 14128
        )
        XCTAssertTrue(QuickAccessView.bannerContent(for: ghosttyRemote).subtitle.contains("↩ 直接注入"))

        let blockedWithTmux = GhosttyTerminalInfo(
            id: "%9",
            name: "tmux · zsh",
            tty: "/dev/ttys023",
            pid: 1008,
            safety: .plainEchoBlocked(terminalTitle: "tmux · zsh", command: "zsh"),
            foregroundCommand: "zsh",
            tmuxPaneID: "%9",
            appBundleID: "com.stablyai.orca",
            appPID: 81610
        )
        XCTAssertTrue(blockedWithTmux.supportsDirectInjectionChannel)
        XCTAssertFalse(blockedWithTmux.willDirectInjectOnPrimaryAction)

        let unknownTerm = GhosttyTerminalInfo(
            id: "",
            name: "Orca",
            tty: "",
            pid: 81610,
            safety: .unknown(reason: "无法读取 TTY 状态"),
            foregroundCommand: "",
            tmuxPaneID: nil,
            appBundleID: "com.stablyai.orca",
            appPID: 81610
        )
        XCTAssertEqual(QuickAccessView.bannerContent(for: unknownTerm).title, "终端状态未知 (无法读取 TTY 状态)")

        let otherTmux = GhosttyTerminalInfo(
            id: "%10",
            name: "tmux · kinit",
            tty: "/dev/ttys031",
            pid: 1009,
            safety: .safePasswordPrompt(terminalTitle: "tmux · kinit"),
            foregroundCommand: "kinit",
            tmuxPaneID: "%10",
            appBundleID: "com.googlecode.iterm2",
            appPID: 5000
        )
        XCTAssertEqual(QuickAccessView.bannerContent(for: otherTmux).title, "终端 · tmux · kinit")

        let noneBanner = QuickAccessView.bannerContent(for: nil)
        XCTAssertEqual(noneBanner.title, "未捕获到 Ghostty 前台窗口")
    }
}
