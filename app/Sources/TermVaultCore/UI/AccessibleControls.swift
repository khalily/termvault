import AppKit
import SwiftUI

private func extractAXString(_ value: Any?) -> String {
    if let str = value as? String { return str }
    if let attr = value as? NSAttributedString { return attr.string }
    return String(describing: value ?? "")
}

// MARK: - AppKit AX-Synced Text Field

public final class AXSyncedNSTextFieldCell: NSTextFieldCell {
    override public func setAccessibilityValue(_ value: Any?) {
        let stringValue = extractAXString(value)
        super.setAccessibilityValue(value)
        if let field = controlView as? AXSyncedNSTextField {
            field.handleAXCellTextUpdated(stringValue)
        }
    }

    override public func setAccessibilitySelectedText(_ value: String?) {
        if let field = controlView as? AXSyncedNSTextField {
            field.applyAccessibilitySelectedText(value)
            return
        }
        super.setAccessibilitySelectedText(value)
    }
}

public final class AXSyncedNSTextField: NSTextField {
    override public class var cellClass: AnyClass? {
        get { AXSyncedNSTextFieldCell.self }
        set { super.cellClass = newValue }
    }

    public var onTextChange: ((String) -> Void)?
    private var isProgrammaticUpdate = false
    private var isHandlingAXUpdate = false

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        if !(cell is AXSyncedNSTextFieldCell) {
            cell = AXSyncedNSTextFieldCell(textCell: "")
        }
        isBezeled = true
        isBordered = true
        bezelStyle = .roundedBezel
        isEditable = true
        isSelectable = true
        usesSingleLineMode = true
        lineBreakMode = .byTruncatingTail
        cell?.isScrollable = true
        cell?.wraps = false
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    public func setProgrammaticText(_ text: String) {
        guard stringValue != text else { return }
        isProgrammaticUpdate = true
        stringValue = text
        isProgrammaticUpdate = false
    }

    fileprivate func handleAXCellTextUpdated(_ newValue: String) {
        guard !isHandlingAXUpdate else { return }
        isHandlingAXUpdate = true
        defer { isHandlingAXUpdate = false }
        if stringValue != newValue {
            stringValue = newValue
        }
        notifyTextChangeIfNeeded(newValue)
    }

    fileprivate func applyAccessibilitySelectedText(_ replacement: String?) {
        guard !isHandlingAXUpdate else { return }
        isHandlingAXUpdate = true
        defer { isHandlingAXUpdate = false }
        let value = replacement ?? ""
        if let editor = currentEditor() as? NSTextView {
            let range = editor.selectedRange()
            editor.insertText(value, replacementRange: range)
            NSAccessibility.post(element: self, notification: .valueChanged)
            return
        }
        let updated = Self.spliceUnfocusedText(
            current: stringValue,
            range: accessibilitySelectedTextRange(),
            replacement: value
        )
        stringValue = updated
        notifyTextChangeIfNeeded(updated)
    }

    fileprivate static func spliceUnfocusedText(current: String, range: NSRange, replacement: String) -> String {
        let ns = current as NSString
        if range.location != NSNotFound,
           range.location >= 0,
           range.length >= 0,
           range.location <= ns.length,
           range.length <= ns.length - range.location {
            return ns.replacingCharacters(in: range, with: replacement)
        }
        return replacement
    }

    private func notifyTextChangeIfNeeded(_ value: String) {
        guard !isProgrammaticUpdate else { return }
        onTextChange?(value)
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    override public func setAccessibilityValue(_ value: Any?) {
        guard !isHandlingAXUpdate else { return }
        isHandlingAXUpdate = true
        defer { isHandlingAXUpdate = false }
        let newValue = extractAXString(value)
        super.setAccessibilityValue(value)
        if stringValue != newValue {
            stringValue = newValue
        }
        notifyTextChangeIfNeeded(newValue)
    }

    override public func setAccessibilitySelectedText(_ value: String?) {
        applyAccessibilitySelectedText(value)
    }
}

public struct AXTextField: NSViewRepresentable {
    public let title: String
    @Binding public var text: String
    public let font: NSFont?
    public let accessibilityIdentifier: String?
    public let accessibilityLabel: String?
    public let isBordered: Bool
    public let drawsBackground: Bool
    public let focusRingType: NSFocusRingType
    public let focusRequestID: Int
    public let onSubmit: (() -> Void)?

    public init(
        _ title: String,
        text: Binding<String>,
        font: NSFont? = nil,
        accessibilityIdentifier: String? = nil,
        accessibilityLabel: String? = nil,
        isBordered: Bool = true,
        drawsBackground: Bool = true,
        focusRingType: NSFocusRingType = .default,
        focusRequestID: Int = 0,
        onSubmit: (() -> Void)? = nil
    ) {
        self.title = title
        self._text = text
        self.font = font
        self.accessibilityIdentifier = accessibilityIdentifier
        self.accessibilityLabel = accessibilityLabel
        self.isBordered = isBordered
        self.drawsBackground = drawsBackground
        self.focusRingType = focusRingType
        self.focusRequestID = focusRequestID
        self.onSubmit = onSubmit
    }

    public func makeCoordinator() -> Coordinator {
        // Defer non-zero initial focus requests so a newly mounted field (e.g. Quick Access after unlock)
        // still claims first responder during its first `updateNSView`.
        Coordinator(text: $text, lastFocusRequestID: focusRequestID > 0 ? 0 : focusRequestID, onSubmit: onSubmit)
    }

    public func makeNSView(context: Context) -> AXSyncedNSTextField {
        let field = AXSyncedNSTextField(frame: .zero)
        field.placeholderString = title
        field.font = font ?? .systemFont(ofSize: NSFont.systemFontSize)
        field.isBordered = isBordered
        field.isBezeled = isBordered
        field.drawsBackground = drawsBackground
        field.focusRingType = focusRingType
        field.delegate = context.coordinator
        field.setAccessibilityLabel(accessibilityLabel ?? title)
        if let accessibilityIdentifier {
            field.setAccessibilityIdentifier(accessibilityIdentifier)
        }
        field.onTextChange = { [weak coordinator = context.coordinator] value in
            coordinator?.syncText(value)
        }
        field.setProgrammaticText(text)
        return field
    }

    public func updateNSView(_ nsView: AXSyncedNSTextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.onSubmit = onSubmit
        let targetFont = font ?? .systemFont(ofSize: NSFont.systemFontSize)
        if nsView.placeholderString != title {
            nsView.placeholderString = title
        }
        if nsView.font != targetFont {
            nsView.font = targetFont
        }
        if nsView.isBordered != isBordered {
            nsView.isBordered = isBordered
            nsView.isBezeled = isBordered
        }
        if nsView.drawsBackground != drawsBackground {
            nsView.drawsBackground = drawsBackground
        }
        if nsView.focusRingType != focusRingType {
            nsView.focusRingType = focusRingType
        }
        let targetLabel = accessibilityLabel ?? title
        if nsView.accessibilityLabel() != targetLabel {
            nsView.setAccessibilityLabel(targetLabel)
        }
        if let accessibilityIdentifier, nsView.accessibilityIdentifier() != accessibilityIdentifier {
            nsView.setAccessibilityIdentifier(accessibilityIdentifier)
        }
        if (nsView.currentEditor() as? NSTextView)?.hasMarkedText() != true,
           nsView.stringValue != text {
            nsView.setProgrammaticText(text)
        }
        if context.coordinator.lastFocusRequestID != focusRequestID {
            context.coordinator.lastFocusRequestID = focusRequestID
            DispatchQueue.main.async { [weak nsView] in
                guard let nsView, let window = nsView.window else { return }
                if window.firstResponder === nsView { return }
                if let editor = window.firstResponder as? NSTextView, editor.delegate === nsView { return }
                window.makeFirstResponder(nsView)
            }
        }
    }

    public final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var lastFocusRequestID: Int
        var onSubmit: (() -> Void)?

        init(text: Binding<String>, lastFocusRequestID: Int = 0, onSubmit: (() -> Void)? = nil) {
            self.text = text
            self.lastFocusRequestID = lastFocusRequestID
            self.onSubmit = onSubmit
        }

        public func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            syncText(field.stringValue)
        }

        public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)), let onSubmit {
                onSubmit()
                return true
            }
            return false
        }

        func syncText(_ newValue: String) {
            if text.wrappedValue != newValue {
                text.wrappedValue = newValue
            }
        }
    }
}

public struct AXFormTextField: View {
    public let label: String
    public let placeholder: String
    @Binding public var text: String
    public let font: NSFont?
    public let accessibilityIdentifier: String?

    public init(
        _ label: String,
        text: Binding<String>,
        placeholder: String = "",
        font: NSFont? = nil,
        accessibilityIdentifier: String? = nil
    ) {
        self.label = label
        self._text = text
        self.placeholder = placeholder
        self.font = font
        self.accessibilityIdentifier = accessibilityIdentifier
    }

    public var body: some View {
        LabeledContent(label) {
            AXTextField(
                placeholder,
                text: $text,
                font: font,
                accessibilityIdentifier: accessibilityIdentifier,
                accessibilityLabel: label
            )
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - AppKit AX-Synced Search Field

public final class AXSyncedNSSearchFieldCell: NSSearchFieldCell {
    override public func setAccessibilityValue(_ value: Any?) {
        let stringValue = extractAXString(value)
        super.setAccessibilityValue(value)
        if let field = controlView as? AXSyncedNSSearchField {
            field.handleAXCellTextUpdated(stringValue)
        }
    }

    override public func setAccessibilitySelectedText(_ value: String?) {
        if let field = controlView as? AXSyncedNSSearchField {
            field.applyAccessibilitySelectedText(value)
            return
        }
        super.setAccessibilitySelectedText(value)
    }
}

public final class AXSyncedNSSearchField: NSSearchField {
    override public class var cellClass: AnyClass? {
        get { AXSyncedNSSearchFieldCell.self }
        set { super.cellClass = newValue }
    }

    public var onTextChange: ((String) -> Void)?
    private var isProgrammaticUpdate = false
    private var isHandlingAXUpdate = false

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        if !(cell is AXSyncedNSSearchFieldCell) {
            cell = AXSyncedNSSearchFieldCell(textCell: "")
        }
        sendsSearchStringImmediately = true
        sendsWholeSearchString = false
        usesSingleLineMode = true
        cell?.isScrollable = true
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        target = self
        action = #selector(handleSearchAction(_:))
    }

    @objc private func handleSearchAction(_ sender: Any?) {
        notifyTextChangeIfNeeded(stringValue)
    }

    public func setProgrammaticText(_ text: String) {
        guard stringValue != text else { return }
        isProgrammaticUpdate = true
        stringValue = text
        isProgrammaticUpdate = false
    }

    fileprivate func handleAXCellTextUpdated(_ newValue: String) {
        guard !isHandlingAXUpdate else { return }
        isHandlingAXUpdate = true
        defer { isHandlingAXUpdate = false }
        if stringValue != newValue {
            stringValue = newValue
        }
        notifyTextChangeIfNeeded(newValue)
    }

    fileprivate func applyAccessibilitySelectedText(_ replacement: String?) {
        guard !isHandlingAXUpdate else { return }
        isHandlingAXUpdate = true
        defer { isHandlingAXUpdate = false }
        let value = replacement ?? ""
        if let editor = currentEditor() as? NSTextView {
            let range = editor.selectedRange()
            editor.insertText(value, replacementRange: range)
            NSAccessibility.post(element: self, notification: .valueChanged)
            return
        }
        let updated = AXSyncedNSTextField.spliceUnfocusedText(
            current: stringValue,
            range: accessibilitySelectedTextRange(),
            replacement: value
        )
        stringValue = updated
        notifyTextChangeIfNeeded(updated)
    }

    private func notifyTextChangeIfNeeded(_ value: String) {
        guard !isProgrammaticUpdate else { return }
        onTextChange?(value)
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    override public func setAccessibilityValue(_ value: Any?) {
        guard !isHandlingAXUpdate else { return }
        isHandlingAXUpdate = true
        defer { isHandlingAXUpdate = false }
        let newValue = extractAXString(value)
        super.setAccessibilityValue(value)
        if stringValue != newValue {
            stringValue = newValue
        }
        notifyTextChangeIfNeeded(newValue)
    }

    override public func setAccessibilitySelectedText(_ value: String?) {
        applyAccessibilitySelectedText(value)
    }
}

public struct AXSearchField: NSViewRepresentable {
    @Binding public var text: String
    public let prompt: String
    public let focusRequestID: Int
    public let accessibilityIdentifier: String?

    public init(
        text: Binding<String>,
        prompt: String,
        focusRequestID: Int = 0,
        accessibilityIdentifier: String? = "toolbar-search-field"
    ) {
        self._text = text
        self.prompt = prompt
        self.focusRequestID = focusRequestID
        self.accessibilityIdentifier = accessibilityIdentifier
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, lastFocusRequestID: focusRequestID)
    }

    public func makeNSView(context: Context) -> AXSyncedNSSearchField {
        let field = AXSyncedNSSearchField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = prompt
        field.setAccessibilityLabel(prompt)
        if let accessibilityIdentifier {
            field.setAccessibilityIdentifier(accessibilityIdentifier)
        }
        field.delegate = context.coordinator
        field.onTextChange = { [weak coordinator = context.coordinator] value in
            coordinator?.syncText(value)
        }
        field.setProgrammaticText(text)
        return field
    }

    public func updateNSView(_ nsView: AXSyncedNSSearchField, context: Context) {
        context.coordinator.text = $text
        if nsView.placeholderString != prompt {
            nsView.placeholderString = prompt
        }
        if nsView.accessibilityLabel() != prompt {
            nsView.setAccessibilityLabel(prompt)
        }
        if let accessibilityIdentifier, nsView.accessibilityIdentifier() != accessibilityIdentifier {
            nsView.setAccessibilityIdentifier(accessibilityIdentifier)
        }
        if (nsView.currentEditor() as? NSTextView)?.hasMarkedText() != true,
           nsView.stringValue != text {
            nsView.setProgrammaticText(text)
        }
        if context.coordinator.lastFocusRequestID != focusRequestID {
            context.coordinator.lastFocusRequestID = focusRequestID
            DispatchQueue.main.async { [weak nsView] in
                guard let nsView, let window = nsView.window else { return }
                if window.firstResponder === nsView { return }
                if let editor = window.firstResponder as? NSTextView, editor.delegate === nsView { return }
                window.makeFirstResponder(nsView)
            }
        }
    }

    public final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        var lastFocusRequestID: Int

        init(text: Binding<String>, lastFocusRequestID: Int) {
            self.text = text
            self.lastFocusRequestID = lastFocusRequestID
        }

        public func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSSearchField else { return }
            syncText(field.stringValue)
        }

        func syncText(_ newValue: String) {
            if text.wrappedValue != newValue {
                text.wrappedValue = newValue
            }
        }
    }
}

// MARK: - AppKit AX-Synced PopUp Button

public final class AXSyncedNSPopUpButtonCell: NSPopUpButtonCell {
    override public func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(NSAccessibilityProtocol.setAccessibilityValue(_:)) {
            return isEnabled
        }
        if selector == #selector(NSAccessibilityProtocol.accessibilityValue) {
            return true
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    override public func accessibilityValue() -> Any? {
        if let popUp = controlView as? AXSyncedNSPopUpButton {
            return popUp.currentTitleValue
        }
        return super.accessibilityValue()
    }

    override public func setAccessibilityValue(_ value: Any?) {
        let title = extractAXString(value)
        if let popUp = controlView as? AXSyncedNSPopUpButton {
            popUp.selectByAccessibilityTitle(title)
            return
        }
        super.setAccessibilityValue(value)
    }
}

public final class AXSyncedNSPopUpButton: NSPopUpButton {
    override public class var cellClass: AnyClass? {
        get { AXSyncedNSPopUpButtonCell.self }
        set { super.cellClass = newValue }
    }

    public var onSelectionTitleChange: ((String) -> Void)?
    private var isHandlingAXUpdate = false

    fileprivate var currentTitleValue: String {
        titleOfSelectedItem ?? ""
    }

    override public init(frame buttonFrame: NSRect, pullsDown flag: Bool) {
        super.init(frame: buttonFrame, pullsDown: flag)
        configure(pullsDown: flag)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure(pullsDown: false)
    }

    private func configure(pullsDown flag: Bool) {
        if !(cell is AXSyncedNSPopUpButtonCell) {
            cell = AXSyncedNSPopUpButtonCell(textCell: "", pullsDown: flag)
        }
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    override public func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(NSAccessibilityProtocol.setAccessibilityValue(_:)) {
            return isEnabled
        }
        if selector == #selector(NSAccessibilityProtocol.accessibilityValue) {
            return true
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    override public func accessibilityValue() -> Any? {
        currentTitleValue
    }

    override public func setAccessibilityValue(_ value: Any?) {
        let title = extractAXString(value)
        selectByAccessibilityTitle(title)
    }

    fileprivate func selectByAccessibilityTitle(_ rawTitle: String) {
        guard isEnabled, !isHandlingAXUpdate else { return }
        isHandlingAXUpdate = true
        defer { isHandlingAXUpdate = false }
        let target = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let idx = indexOfItem(withTitle: target)
        guard idx >= 0 else { return }
        selectItem(at: idx)
        let selected = itemTitle(at: idx)
        onSelectionTitleChange?(selected)
        NSAccessibility.post(element: self, notification: .valueChanged)
    }
}

public struct AXPopUpOption<Selection: Hashable>: Identifiable {
    public let id: Selection
    public let title: String
    public let value: Selection

    public init(title: String, value: Selection) {
        self.id = value
        self.title = title
        self.value = value
    }
}

public struct AXPopUpButton<Selection: Hashable>: NSViewRepresentable {
    public let label: String
    public let options: [AXPopUpOption<Selection>]
    @Binding public var selection: Selection
    public let accessibilityIdentifier: String?
    public let onSelect: ((Selection) -> Void)?

    public init(
        _ label: String,
        options: [AXPopUpOption<Selection>],
        selection: Binding<Selection>,
        accessibilityIdentifier: String? = nil,
        onSelect: ((Selection) -> Void)? = nil
    ) {
        self.label = label
        self.options = options
        self._selection = selection
        self.accessibilityIdentifier = accessibilityIdentifier
        self.onSelect = onSelect
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(options: options, selection: $selection, onSelect: onSelect)
    }

    public func makeNSView(context: Context) -> AXSyncedNSPopUpButton {
        let popUp = AXSyncedNSPopUpButton(frame: .zero, pullsDown: false)
        popUp.target = context.coordinator
        popUp.action = #selector(Coordinator.handleSelectionChanged(_:))
        popUp.onSelectionTitleChange = { [weak coordinator = context.coordinator] title in
            coordinator?.handleTitleSelection(title)
        }
        popUp.setAccessibilityLabel(label)
        if let accessibilityIdentifier {
            popUp.setAccessibilityIdentifier(accessibilityIdentifier)
        }
        syncItems(popUp)
        return popUp
    }

    public func updateNSView(_ nsView: AXSyncedNSPopUpButton, context: Context) {
        context.coordinator.options = options
        context.coordinator.selection = $selection
        context.coordinator.onSelect = onSelect
        nsView.setAccessibilityLabel(label)
        if let accessibilityIdentifier {
            nsView.setAccessibilityIdentifier(accessibilityIdentifier)
        }
        syncItems(nsView)
    }

    private func syncItems(_ popUp: AXSyncedNSPopUpButton) {
        let expectedTitles = options.map(\.title)
        if popUp.itemTitles != expectedTitles {
            popUp.removeAllItems()
            popUp.addItems(withTitles: expectedTitles)
        }
        if let idx = options.firstIndex(where: { $0.value == selection }),
           popUp.indexOfSelectedItem != idx {
            popUp.selectItem(at: idx)
        }
    }

    public final class Coordinator: NSObject {
        var options: [AXPopUpOption<Selection>]
        var selection: Binding<Selection>
        var onSelect: ((Selection) -> Void)?

        init(
            options: [AXPopUpOption<Selection>],
            selection: Binding<Selection>,
            onSelect: ((Selection) -> Void)?
        ) {
            self.options = options
            self.selection = selection
            self.onSelect = onSelect
        }

        @objc func handleSelectionChanged(_ sender: NSPopUpButton) {
            let idx = sender.indexOfSelectedItem
            guard options.indices.contains(idx) else { return }
            let val = options[idx].value
            selection.wrappedValue = val
            onSelect?(val)
        }

        func handleTitleSelection(_ title: String) {
            guard let opt = options.first(where: { $0.title == title }) else { return }
            selection.wrappedValue = opt.value
            onSelect?(opt.value)
        }
    }
}

// MARK: - AppKit AX-Synced Text View (Editor)

public final class AXSyncedNSTextView: NSTextView {
    public var onTextChange: ((String) -> Void)?
    private var isProgrammaticUpdate = false
    private var isHandlingAXUpdate = false

    public func setProgrammaticText(_ text: String) {
        guard string != text else { return }
        isProgrammaticUpdate = true
        string = text
        isProgrammaticUpdate = false
    }

    override public func setAccessibilityFocused(_ accessibilityFocused: Bool) {
        if accessibilityFocused, let window = window {
            window.makeFirstResponder(self)
        }
        super.setAccessibilityFocused(accessibilityFocused)
    }

    override public func accessibilityPerformPress() -> Bool {
        window?.makeFirstResponder(self)
        return true
    }

    override public func setAccessibilitySelectedText(_ value: String?) {
        guard !isHandlingAXUpdate else { return }
        isHandlingAXUpdate = true
        defer { isHandlingAXUpdate = false }
        let replacement = value ?? ""
        let range = selectedRange()
        applyUndoSafeReplacement(range: range, replacement: replacement)
    }

    override public func setAccessibilityValue(_ value: Any?) {
        guard !isHandlingAXUpdate else { return }
        isHandlingAXUpdate = true
        defer { isHandlingAXUpdate = false }
        let newValue = extractAXString(value)
        let fullRange = NSRange(location: 0, length: (string as NSString).length)
        if isEditable {
            applyUndoSafeReplacement(range: fullRange, replacement: newValue)
            return
        }
        super.setAccessibilityValue(value)
        if string != newValue {
            string = newValue
        }
        if !isProgrammaticUpdate {
            onTextChange?(newValue)
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }

    private func applyUndoSafeReplacement(range: NSRange, replacement: String) {
        let nsLength = (string as NSString).length
        let clampedRange: NSRange
        if range.location != NSNotFound,
           range.location >= 0,
           range.length >= 0,
           range.location <= nsLength,
           range.length <= nsLength - range.location {
            clampedRange = range
        } else {
            clampedRange = NSRange(location: 0, length: nsLength)
        }
        if shouldChangeText(in: clampedRange, replacementString: replacement) {
            replaceCharacters(in: clampedRange, with: replacement)
            didChangeText()
            if delegate == nil && !isProgrammaticUpdate {
                onTextChange?(string)
            }
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }
}

public struct AXTextEditor: NSViewRepresentable {
    @Binding public var text: String
    public let font: NSFont
    public let accessibilityLabel: String
    public let accessibilityIdentifier: String?

    public init(
        text: Binding<String>,
        font: NSFont = .systemFont(ofSize: NSFont.systemFontSize),
        accessibilityLabel: String,
        accessibilityIdentifier: String? = nil
    ) {
        self._text = text
        self.font = font
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityIdentifier = accessibilityIdentifier
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder

        let textView = AXSyncedNSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.font = font
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.minSize = NSSize(width: 0, height: 60)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width, .height]
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = context.coordinator
        textView.setAccessibilityLabel(accessibilityLabel)
        if let accessibilityIdentifier {
            textView.setAccessibilityIdentifier(accessibilityIdentifier)
        }
        textView.onTextChange = { [weak coordinator = context.coordinator] value in
            coordinator?.syncText(value)
        }
        textView.setProgrammaticText(text)
        scroll.documentView = textView
        return scroll
    }

    public func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let textView = nsView.documentView as? AXSyncedNSTextView else { return }
        let clipHeight = nsView.contentView.bounds.height
        if clipHeight > 0 && textView.minSize.height != clipHeight {
            textView.minSize = NSSize(width: 0, height: clipHeight)
        }
        if textView.font != font {
            textView.font = font
        }
        if textView.accessibilityLabel() != accessibilityLabel {
            textView.setAccessibilityLabel(accessibilityLabel)
        }
        if let accessibilityIdentifier, textView.accessibilityIdentifier() != accessibilityIdentifier {
            textView.setAccessibilityIdentifier(accessibilityIdentifier)
        }
        if !textView.hasMarkedText(), textView.string != text {
            let previousRanges = textView.selectedRanges
            textView.setProgrammaticText(text)
            let newLength = (text as NSString).length
            let clamped = previousRanges.compactMap { value -> NSValue? in
                let r = value.rangeValue
                let loc = min(max(0, r.location), newLength)
                let len = min(max(0, r.length), newLength - loc)
                return NSValue(range: NSRange(location: loc, length: len))
            }
            if !clamped.isEmpty {
                textView.selectedRanges = clamped
            }
        }
    }

    public final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        public func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            syncText(tv.string)
        }

        func syncText(_ newValue: String) {
            if text.wrappedValue != newValue {
                text.wrappedValue = newValue
            }
        }
    }
}

// MARK: - E2E Background Window Orderer

public struct WindowBackgroundOrderer: NSViewRepresentable {
    public let enabled: Bool

    public init(enabled: Bool) {
        self.enabled = enabled
    }

    public func makeNSView(context: Context) -> BackgroundOrderingView {
        let view = BackgroundOrderingView(frame: .zero)
        view.isHidden = true
        view.enabled = enabled
        return view
    }

    public func updateNSView(_ nsView: BackgroundOrderingView, context: Context) {
        nsView.enabled = enabled
        nsView.orderBackIfNeeded()
    }

    public final class BackgroundOrderingView: NSView {
        var enabled: Bool = false
        private weak var orderedWindow: NSWindow?
        private var sheetObservers: [NSObjectProtocol] = []

        deinit {
            removeSheetObservers()
        }

        private func removeSheetObservers() {
            for observer in sheetObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            sheetObservers.removeAll()
        }

        private func installSheetObservers(for window: NSWindow) {
            removeSheetObservers()
            let nc = NotificationCenter.default
            let willBegin = nc.addObserver(
                forName: NSWindow.willBeginSheetNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                Task { @MainActor in
                    guard let self, self.enabled, let window else { return }
                    self.enforceBackgroundLevel(for: window)
                }
            }
            let didEnd = nc.addObserver(
                forName: NSWindow.didEndSheetNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                Task { @MainActor in
                    guard let self, self.enabled, let window else { return }
                    self.enforceBackgroundLevel(for: window)
                }
            }
            sheetObservers = [willBegin, didEnd]
        }

        private func enforceBackgroundLevel(for window: NSWindow) {
            let level = E2ERuntimeConfig.backgroundWindowLevel
            window.level = level
            for sheet in window.sheets {
                sheet.level = level
                if sheet.isVisible {
                    sheet.orderBack(nil)
                }
            }
            if window.isVisible {
                window.orderBack(nil)
            }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, self.enabled, let window else { return }
                window.level = level
                for sheet in window.sheets {
                    sheet.level = level
                    if sheet.isVisible {
                        sheet.orderBack(nil)
                    }
                }
                if window.isVisible {
                    window.orderBack(nil)
                }
            }
        }

        override public func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                removeSheetObservers()
                orderedWindow = nil
                return
            }
            orderBackIfNeeded()
        }

        func orderBackIfNeeded() {
            guard enabled, let window else {
                removeSheetObservers()
                return
            }
            guard orderedWindow !== window else { return }
            orderedWindow = window
            installSheetObservers(for: window)
            enforceBackgroundLevel(for: window)
        }
    }
}
