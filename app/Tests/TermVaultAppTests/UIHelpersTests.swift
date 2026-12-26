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
}
