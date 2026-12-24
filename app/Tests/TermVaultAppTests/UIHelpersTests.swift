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
}
