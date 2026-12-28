import ApplicationServices
import Foundation

public struct AXTerminalTextSnapshot: Equatable, Sendable {
    public let text: String
    public let cursorUTF16Offset: Int?

    public init(text: String, cursorUTF16Offset: Int? = nil) {
        self.text = text
        self.cursorUTF16Offset = cursorUTF16Offset
    }
}

/// Reads a bounded tail of the focused terminal's Accessibility text buffer.
/// All reads are strictly gated behind `AXIsProcessTrusted()` so background polling never triggers TCC prompts.
public enum TerminalAccessibilityReader {
    public static func isTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    public static func requestPermissionPrompt() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    public static func computeReadRange(
        totalChars: Int,
        visibleRange: CFRange?,
        selectedRange: CFRange?,
        maxChars: Int = 4096
    ) -> (range: CFRange, relativeCaretUTF16: Int?) {
        guard totalChars > 0, maxChars > 0 else {
            return (CFRange(location: 0, length: 0), nil)
        }

        if let sel = selectedRange, sel.length == 0, sel.location > 0, sel.location <= totalChars {
            let before = max(0, maxChars - 512)
            let start = max(0, sel.location - before)
            let rawEnd = min(totalChars, sel.location + 512)
            let end = min(rawEnd, start + maxChars)
            let length = max(0, end - start)
            return (CFRange(location: start, length: length), sel.location - start)
        }

        if let vis = visibleRange, vis.length > 0, vis.location >= 0 {
            let visEnd = min(totalChars, vis.location + vis.length)
            let len = min(vis.length, maxChars, visEnd)
            let start = max(0, visEnd - len)
            return (CFRange(location: start, length: max(0, visEnd - start)), nil)
        }

        let len = min(totalChars, maxChars)
        let start = totalChars - len
        return (CFRange(location: start, length: len), nil)
    }

    public static func resolveTerminalTail(
        totalChars: Int?,
        visibleRange: CFRange?,
        selectedRange: CFRange?,
        maxChars: Int = 4096,
        readRange: (CFRange) -> String?,
        readFullValue: () -> String?
    ) -> AXTerminalTextSnapshot? {
        guard maxChars > 0 else { return nil }

        func sliceFullValue(_ fullText: String) -> AXTerminalTextSnapshot {
            let utf16 = fullText.utf16
            if utf16.count <= maxChars {
                let caret: Int?
                if let sel = selectedRange, sel.length == 0, sel.location > 0, sel.location <= utf16.count {
                    caret = sel.location
                } else {
                    caret = nil
                }
                return AXTerminalTextSnapshot(text: fullText, cursorUTF16Offset: caret)
            }

            let startOffset = utf16.count - maxChars
            let startIdx = utf16.index(utf16.startIndex, offsetBy: startOffset)
            let tail = String(decoding: utf16[startIdx...], as: UTF16.self)
            let relCaret: Int?
            if let sel = selectedRange, sel.length == 0, sel.location >= startOffset, sel.location <= utf16.count {
                relCaret = sel.location - startOffset
            } else {
                relCaret = nil
            }
            return AXTerminalTextSnapshot(text: tail, cursorUTF16Offset: relCaret)
        }

        if let totalChars, totalChars > 0 {
            let (range, relCaret) = computeReadRange(
                totalChars: totalChars,
                visibleRange: visibleRange,
                selectedRange: selectedRange,
                maxChars: maxChars
            )

            // Prefer AXValue directly for small viewports without a caret to avoid Ghostty's
            // String.count vs UTF-16 NSRange truncation when emoji/CRLF characters are present.
            if relCaret == nil && totalChars <= maxChars {
                if let full = readFullValue() {
                    return sliceFullValue(full)
                }
                if range.length > 0, let chunk = readRange(range), !chunk.isEmpty {
                    return AXTerminalTextSnapshot(text: chunk, cursorUTF16Offset: nil)
                }
                return nil
            }

            if range.length > 0, let chunk = readRange(range), !chunk.isEmpty {
                if relCaret != nil {
                    return AXTerminalTextSnapshot(text: chunk, cursorUTF16Offset: relCaret)
                }
                let trailing = readRange(CFRange(location: range.location + range.length, length: 1))
                if trailing == nil || trailing!.isEmpty {
                    return AXTerminalTextSnapshot(text: chunk, cursorUTF16Offset: nil)
                }
            }
        }

        if let full = readFullValue() {
            return sliceFullValue(full)
        }
        return nil
    }

    public static func readFocusedTerminalTail(
        appPID: pid_t,
        maxChars: Int = 16384
    ) -> AXTerminalTextSnapshot? {
        guard AXIsProcessTrusted(), appPID > 0, maxChars > 0 else {
            return nil
        }

        let axApp = AXUIElementCreateApplication(appPID)
        AXUIElementSetMessagingTimeout(axApp, 0.4)

        guard let target = findTextElement(in: axApp) else {
            return nil
        }

        let totalChars = copyIntAttribute(target, kAXNumberOfCharactersAttribute as CFString)
        let visibleRange = copyCFRangeAttribute(target, kAXVisibleCharacterRangeAttribute as CFString)
        let selectedRange = copyCFRangeAttribute(target, kAXSelectedTextRangeAttribute as CFString)

        return resolveTerminalTail(
            totalChars: totalChars,
            visibleRange: visibleRange,
            selectedRange: selectedRange,
            maxChars: maxChars,
            readRange: { range in
                var mutableRange = range
                guard let axRange = AXValueCreate(.cfRange, &mutableRange) else { return nil }
                var valueRef: CFTypeRef?
                guard AXUIElementCopyParameterizedAttributeValue(
                    target,
                    kAXStringForRangeParameterizedAttribute as CFString,
                    axRange,
                    &valueRef
                ) == .success else {
                    return nil
                }
                return valueRef as? String
            },
            readFullValue: {
                var rawValue: CFTypeRef?
                guard AXUIElementCopyAttributeValue(target, kAXValueAttribute as CFString, &rawValue) == .success else {
                    return nil
                }
                return rawValue as? String
            }
        )
    }

    private static func findTextElement(in axApp: AXUIElement) -> AXUIElement? {
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focusedRef,
           CFGetTypeID(focusedRef) == AXUIElementGetTypeID() {
            let focused = unsafeBitCast(focusedRef, to: AXUIElement.self)
            if hasTextAttributes(focused) {
                return focused
            }
        }

        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
              let windowRef,
              CFGetTypeID(windowRef) == AXUIElementGetTypeID() else {
            return nil
        }

        let windowEl = unsafeBitCast(windowRef, to: AXUIElement.self)
        var queue: [(AXUIElement, Int)] = [(windowEl, 0)]
        var visited = 0
        let maxNodes = 40
        let maxDepth = 5

        while !queue.isEmpty && visited < maxNodes {
            let (node, depth) = queue.removeFirst()
            visited += 1

            var roleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &roleRef) == .success,
               let role = roleRef as? String,
               role == (kAXTextAreaRole as String),
               hasTextAttributes(node) {
                return node
            }

            guard depth < maxDepth else { continue }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children {
                    queue.append((child, depth + 1))
                }
            }
        }
        return nil
    }

    private static func hasTextAttributes(_ element: AXUIElement) -> Bool {
        var numRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &numRef) == .success {
            return true
        }
        var valRef: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valRef) == .success
    }

    private static func copyIntAttribute(_ element: AXUIElement, _ attribute: CFString) -> Int? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success,
              let number = ref as? NSNumber else {
            return nil
        }
        return number.intValue
    }

    private static func copyCFRangeAttribute(_ element: AXUIElement, _ attribute: CFString) -> CFRange? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success,
              let ref,
              CFGetTypeID(ref) == AXValueGetTypeID() else {
            return nil
        }
        let axVal = unsafeBitCast(ref, to: AXValue.self)
        guard AXValueGetType(axVal) == .cfRange else {
            return nil
        }
        var range = CFRange()
        guard AXValueGetValue(axVal, .cfRange, &range) else {
            return nil
        }
        return range
    }
}
