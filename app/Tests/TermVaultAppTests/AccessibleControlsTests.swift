import AppKit
import SwiftUI
import XCTest
@testable import TermVaultCore

@MainActor
final class AccessibleControlsTests: XCTestCase {
    func testAXSyncedTextFieldAndCellSyncWithoutFocus() {
        var observed: [String] = []
        let field = AXSyncedNSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.onTextChange = { observed.append($0) }

        XCTAssertNil(field.window, "field must be tested without attaching to a key window")
        XCTAssertTrue(field.usesSingleLineMode)
        XCTAssertEqual(field.contentHuggingPriority(for: .horizontal), .defaultLow)
        XCTAssertEqual(field.contentCompressionResistancePriority(for: .horizontal), .defaultLow)
        XCTAssertEqual(field.cell?.isScrollable, true)

        field.setAccessibilityValue("alice")
        XCTAssertEqual(field.stringValue, "alice")
        XCTAssertEqual(observed, ["alice"])

        let cell = field.cell as? AXSyncedNSTextFieldCell
        XCTAssertNotNil(cell)
        cell?.setAccessibilityValue("bob")
        XCTAssertEqual(field.stringValue, "bob")
        XCTAssertEqual(observed, ["alice", "bob"])

        field.setProgrammaticText("server-sync")
        XCTAssertEqual(field.stringValue, "server-sync")
        XCTAssertEqual(observed, ["alice", "bob"], "programmatic update must not re-fire callback")

        field.setAccessibilitySelectedText("deploy")
        XCTAssertEqual(field.stringValue, "deployserver-sync")
        XCTAssertEqual(observed, ["alice", "bob", "deployserver-sync"])

        field.setProgrammaticText("hello world")
        field.setAccessibilitySelectedTextRange(NSRange(location: 6, length: 5))
        field.setAccessibilitySelectedText("swift")
        XCTAssertEqual(field.stringValue, "hello swift")
        XCTAssertEqual(observed, ["alice", "bob", "deployserver-sync", "hello swift"])

        field.setAccessibilitySelectedTextRange(NSRange(location: 0, length: (field.stringValue as NSString).length))
        field.setAccessibilitySelectedText("full-replace")
        XCTAssertEqual(field.stringValue, "full-replace")
        XCTAssertEqual(observed, ["alice", "bob", "deployserver-sync", "hello swift", "full-replace"])
    }

    func testAXSyncedTextFieldCellAndControlDoNotDoubleFire() {
        var observed: [String] = []
        let field = AXSyncedNSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.onTextChange = { observed.append($0) }
        let cell = field.cell as? AXSyncedNSTextFieldCell
        XCTAssertNotNil(cell)

        cell?.setAccessibilityValue("one")
        XCTAssertEqual(observed, ["one"])

        field.setAccessibilityValue("two")
        XCTAssertEqual(observed, ["one", "two"])
    }

    func testAXSyncedSearchFieldAndCellSyncWithoutFocus() {
        var observed: [String] = []
        let searchField = AXSyncedNSSearchField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        searchField.onTextChange = { observed.append($0) }

        XCTAssertTrue(searchField.sendsSearchStringImmediately)

        searchField.setAccessibilityValue("bastion")
        XCTAssertEqual(searchField.stringValue, "bastion")
        XCTAssertEqual(observed, ["bastion"])

        let cell = searchField.cell as? AXSyncedNSSearchFieldCell
        XCTAssertNotNil(cell)
        cell?.setAccessibilityValue("")
        XCTAssertEqual(searchField.stringValue, "")
        XCTAssertEqual(observed, ["bastion", ""])

        searchField.setProgrammaticText("kinit")
        XCTAssertEqual(searchField.stringValue, "kinit")
        XCTAssertEqual(observed, ["bastion", ""])
    }

    func testAXSyncedPopUpButtonAndCellAllowAXSetValueAndIgnoreUnknownTitle() {
        var selectedTitles: [String] = []
        let popUp = AXSyncedNSPopUpButton(frame: NSRect(x: 0, y: 0, width: 180, height: 24), pullsDown: false)
        popUp.addItems(withTitles: ["5 分钟", "15 分钟", "30 分钟", "60 分钟"])
        popUp.selectItem(at: 1)
        popUp.onSelectionTitleChange = { selectedTitles.append($0) }

        let setValueSelector = #selector(NSAccessibilityProtocol.setAccessibilityValue(_:))
        XCTAssertTrue(popUp.isAccessibilitySelectorAllowed(setValueSelector))
        XCTAssertEqual(popUp.accessibilityValue() as? String, "15 分钟")

        popUp.setAccessibilityValue("30 分钟")
        XCTAssertEqual(popUp.titleOfSelectedItem, "30 分钟")
        XCTAssertEqual(selectedTitles, ["30 分钟"])

        let cell = popUp.cell as? AXSyncedNSPopUpButtonCell
        XCTAssertNotNil(cell)
        XCTAssertTrue(cell?.isAccessibilitySelectorAllowed(setValueSelector) == true)
        cell?.setAccessibilityValue("60 分钟")
        XCTAssertEqual(popUp.titleOfSelectedItem, "60 分钟")
        XCTAssertEqual(selectedTitles, ["30 分钟", "60 分钟"])

        popUp.setAccessibilityValue("不存在的选项")
        XCTAssertEqual(popUp.titleOfSelectedItem, "60 分钟")
        XCTAssertEqual(selectedTitles, ["30 分钟", "60 分钟"])

        popUp.isEnabled = false
        XCTAssertFalse(popUp.isAccessibilitySelectorAllowed(setValueSelector))
        popUp.setAccessibilityValue("5 分钟")
        XCTAssertEqual(popUp.titleOfSelectedItem, "60 分钟")
        XCTAssertEqual(selectedTitles, ["30 分钟", "60 分钟"])
    }

    func testAXSyncedTextViewSyncsWithoutFocus() {
        var observed: [String] = []
        let textView = AXSyncedNSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 80))
        textView.onTextChange = { observed.append($0) }

        XCTAssertNil(textView.window)
        textView.setAccessibilityValue("initial-note")
        XCTAssertEqual(textView.string, "initial-note")
        XCTAssertEqual(observed, ["initial-note"])

        textView.setProgrammaticText("from-model")
        XCTAssertEqual(textView.string, "from-model")
        XCTAssertEqual(observed, ["initial-note"])

        textView.setSelectedRange(NSRange(location: 5, length: 5))
        textView.setAccessibilitySelectedText("ax")
        XCTAssertEqual(textView.string, "from-ax")
        XCTAssertEqual(observed, ["initial-note", "from-ax"])
        XCTAssertTrue(textView.accessibilityPerformPress())
    }

    func testPanelTitlesAndSettingsPresetsMetadata() {
        XCTAssertEqual(QuickAccessPanelController.panelTitle, "Quick Access")
        XCTAssertEqual(QuickAccessPanelController.panelAccessibilityIdentifier, "termvault.quick-access-hud")
        XCTAssertEqual(SSHAuthPanelController.panelTitle, "SSH 签名授权请求")
        XCTAssertEqual(SSHAuthPanelController.panelAccessibilityIdentifier, "termvault.ssh-auth-panel")
        XCTAssertEqual(CLIAuthPanelController.panelTitle, "CLI 访问授权请求")
        XCTAssertEqual(CLIAuthPanelController.panelAccessibilityIdentifier, "termvault.cli-auth-panel")

        XCTAssertEqual(SettingsView.sshPolicyOptions.map(\.value), ["always", "session"])
        XCTAssertEqual(SettingsView.cliPolicyOptions.map(\.value), ["always", "tty_session", "disabled"])

        let labels = SettingsView.quickAccessPresets.map(\.label)
        XCTAssertEqual(labels, [
            "⌥⌘\\（默认）",
            "⌥⌘Space",
            "⌥⌘K",
            "⌃⌥P"
        ])
        XCTAssertEqual(Set(labels).count, 4)
        let combos = SettingsView.quickAccessPresets.map(\.combo)
        XCTAssertEqual(Set(combos).count, 4)
    }

    func testAXTextFieldBorderlessOptionsAndInsertNewlineOnSubmit() {
        var submitted = 0
        var bindingValue = ""
        let binding = Binding<String>(get: { bindingValue }, set: { bindingValue = $0 })
        let field = AXTextField(
            "搜索",
            text: binding,
            accessibilityIdentifier: "quick-access-search",
            isBordered: false,
            drawsBackground: false,
            focusRingType: .none,
            onSubmit: { submitted += 1 }
        )
        let coordinator = field.makeCoordinator()
        let control = AXSyncedNSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        control.isBordered = field.isBordered
        control.isBezeled = field.isBordered
        control.drawsBackground = field.drawsBackground
        control.focusRingType = field.focusRingType
        control.onTextChange = { coordinator.syncText($0) }
        control.setAccessibilityIdentifier("quick-access-search")

        XCTAssertFalse(control.isBordered)
        XCTAssertFalse(control.drawsBackground)
        XCTAssertEqual(control.focusRingType, .none)

        control.setAccessibilityValue("kinit")
        XCTAssertEqual(bindingValue, "kinit")

        let handled = coordinator.control(
            control,
            textView: NSTextView(),
            doCommandBy: #selector(NSResponder.insertNewline(_:))
        )
        XCTAssertTrue(handled)
        XCTAssertEqual(submitted, 1)

        // Newly mounted AXTextField with focusRequestID > 0 must start with lastFocusRequestID == 0
        // so Quick Access search regains focus when mounted after unlocking inside the HUD.
        let deferred = AXTextField("搜索", text: binding, focusRequestID: 2)
        XCTAssertEqual(deferred.makeCoordinator().lastFocusRequestID, 0)
        let defaultField = AXTextField("普通字段", text: binding)
        XCTAssertEqual(defaultField.makeCoordinator().lastFocusRequestID, 0)
    }
}
