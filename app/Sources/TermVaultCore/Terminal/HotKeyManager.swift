import Carbon
import Foundation
import os.log

public struct HotKeyCombo: Codable, Equatable, Hashable, Sendable {
    public let keyCode: UInt32
    public let modifiers: UInt32 // Carbon modifier flags (cmdKey, optionKey, controlKey, shiftKey)

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// Default: ⌥⌘\ (Option + Command + Backslash)
    public static let defaultQuickAccess = HotKeyCombo(
        keyCode: UInt32(kVK_ANSI_Backslash),
        modifiers: UInt32(cmdKey | optionKey)
    )

    public var displayString: String {
        var s = ""
        if (modifiers & UInt32(controlKey)) != 0 { s += "⌃" }
        if (modifiers & UInt32(optionKey)) != 0 { s += "⌥" }
        if (modifiers & UInt32(shiftKey)) != 0 { s += "⇧" }
        if (modifiers & UInt32(cmdKey)) != 0 { s += "⌘" }
        s += Self.keyName(for: keyCode)
        return s
    }

    private static func keyName(for code: UInt32) -> String {
        switch Int(code) {
        case kVK_ANSI_Backslash: return "\\"
        case kVK_Space: return "Space"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_Slash: return "/"
        case kVK_ANSI_Semicolon: return ";"
        default: return "Key\(code)"
        }
    }
}

/// Uses Carbon RegisterEventHotKey so the shortcut still works reliably even while Secure Event Input is enabled.
public final class HotKeyManager {
    private let logger = Logger(subsystem: TermVaultIdentifiers.logSubsystem, category: "HotKeyManager")
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var onTrigger: (() -> Void)?
    private static weak var sharedInstance: HotKeyManager?

    public init() {}

    public func register(combo: HotKeyCombo, handler: @escaping () -> Void) {
        unregister()
        self.onTrigger = handler
        Self.sharedInstance = self

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let statusHandler = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, _ -> OSStatus in
                if let cb = HotKeyManager.sharedInstance?.onTrigger {
                    DispatchQueue.main.async {
                        cb()
                    }
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )
        if statusHandler != noErr {
            logger.error("InstallEventHandler failed: \(statusHandler)")
            return
        }

        let hotKeyID = EventHotKeyID(signature: 0x5456_4C54 /* TVLT */, id: 1)
        let status = RegisterEventHotKey(
            combo.keyCode,
            combo.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if status != noErr {
            logger.error("RegisterEventHotKey failed for \(combo.displayString, privacy: .public): \(status)")
        } else {
            logger.info("Registered global hotkey \(combo.displayString, privacy: .public)")
        }
    }

    public func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    deinit {
        unregister()
    }
}
