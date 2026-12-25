import AppKit
import CoreServices
import Foundation

public struct FocusedGhosttyTerminal: Equatable, Sendable {
    public let id: String
    public let tty: String
    public let pid: Int32
    public let title: String

    public init(id: String, tty: String, pid: Int32, title: String) {
        self.id = id
        self.tty = tty
        self.pid = pid
        self.title = title
    }
}

public enum GhosttyBridgeError: LocalizedError {
    case scriptCompileFailed(String)
    case scriptExecutionFailed(code: Int, message: String)
    case noFocusedTerminal

    public var isPermissionDenied: Bool {
        if case let .scriptExecutionFailed(code, _) = self {
            return code == -1743
        }
        return false
    }

    public var errorDescription: String? {
        switch self {
        case let .scriptCompileFailed(msg):
            return "Ghostty AppleScript 编译失败: \(msg)"
        case let .scriptExecutionFailed(_, msg):
            return "Ghostty 控制失败: \(msg)"
        case .noFocusedTerminal:
            return "未检测到打开的 Ghostty 终端窗口"
        }
    }
}

public struct DetectedTerminalSnapshot: Sendable, Equatable {
    public let terminal: GhosttyTerminalInfo
    /// Non-nil when the terminal is currently waiting at a password/OTP prompt suitable for auto-popup.
    public let autoPromptKey: String?
}

/// Strictly @MainActor in-process NSAppleScript bridge for direct Ghostty injection.
/// Detection does NOT use AppleScript at all (handled via kernel process/TTY inspection in TTYInspector).
public enum GhosttyBridge {
    public static let bundleIdentifier = "com.mitchellh.ghostty"

    public static func escapeAppleScriptLiteral(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for ch in raw {
            switch ch {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.append(ch)
            }
        }
        return out
    }

    /// Encodes every UTF-8 byte as `\xHH` for Ghostty's `text:` action string.
    public static func encodeGhosttyTextAction(_ text: String) -> String {
        var out = "text:"
        out.reserveCapacity(5 + text.utf8.count * 4)
        for byte in text.utf8 {
            out += String(format: "\\x%02x", byte)
        }
        return out
    }

    public static func isGhosttyRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty
    }

    public static func ghosttyPID() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first?.processIdentifier
    }

    @MainActor
    private static var focusedTerminalScript: NSAppleScript? = {
        let source = """
        with timeout of 1 seconds
            tell application "Ghostty"
                set w to front window
                set t to focused terminal of selected tab of w
                return (id of t) & (character id 31) & (tty of t) & (character id 31) & (pid of t) & (character id 31) & (name of t)
            end tell
        end timeout
        """
        guard let script = NSAppleScript(source: source) else { return nil }
        var errDict: NSDictionary?
        return script.compileAndReturnError(&errDict) ? script : nil
    }()

    public static func hasAutomationPermissionWithoutPrompt() -> Bool {
        guard isGhosttyRunning() else { return false }
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleIdentifier)
        guard let aeDesc = target.aeDesc else { return false }
        return AEDeterminePermissionToAutomateTarget(aeDesc, typeWildCard, typeWildCard, false) == noErr
    }

    public static func parseFocusedTerminalOutput(_ raw: String) -> FocusedGhosttyTerminal? {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        let parts = trimmed.split(separator: "\u{001F}", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let id = String(parts[0])
        let tty = String(parts[1])
        guard !id.isEmpty, !tty.isEmpty else { return nil }
        let pid = Int32(parts[2].trimmingCharacters(in: .whitespaces)) ?? 0
        let title = String(parts[3])
        return FocusedGhosttyTerminal(id: id, tty: tty, pid: pid, title: title)
    }

    @MainActor
    public static func focusedTerminalIfAuthorized() -> FocusedGhosttyTerminal? {
        guard hasAutomationPermissionWithoutPrompt(),
              let script = focusedTerminalScript else {
            return nil
        }
        var errDict: NSDictionary?
        let descriptor = script.executeAndReturnError(&errDict)
        if errDict != nil {
            return nil
        }
        guard let value = descriptor.stringValue else { return nil }
        return parseFocusedTerminalOutput(value)
    }

    /// Looks up a Ghostty terminal ID matching the given TTY path (called only on explicit Enter injection).
    @MainActor
    public static func resolveTerminalID(forTTY ttyPath: String) throws -> String? {
        guard isGhosttyRunning(), !ttyPath.isEmpty else { return nil }
        let escTTY = escapeAppleScriptLiteral(ttyPath)
        let script = """
        tell application "Ghostty"
            repeat with w in windows
                repeat with t in terminals of w
                    if (tty of t) is "\(escTTY)" then return id of t
                end repeat
            end repeat
            return ""
        end tell
        """
        let res = try runAppleScript(script)
        return res.isEmpty ? nil : res
    }

    @MainActor
    public static func terminalExists(id: String) -> Bool {
        guard isGhosttyRunning(), !id.isEmpty else { return false }
        let escID = escapeAppleScriptLiteral(id)
        let script = """
        tell application "Ghostty"
            repeat with w in windows
                repeat with t in terminals of w
                    if (id of t) is "\(escID)" then return "yes"
                end repeat
            end repeat
            return "no"
        end tell
        """
        return (try? runAppleScript(script)) == "yes"
    }

    @MainActor
    public static func sendText(_ text: String, toTerminalID id: String) throws {
        let escID = escapeAppleScriptLiteral(id)
        let action = encodeGhosttyTextAction(text)
        let escAction = escapeAppleScriptLiteral(action)
        let script = """
        tell application "Ghostty"
            set targetTerm to first terminal whose id is "\(escID)"
            perform action "\(escAction)" on targetTerm
        end tell
        """
        // Intentionally do NOT log secret content or script body on error!
        guard let appleScript = NSAppleScript(source: script) else {
            throw GhosttyBridgeError.scriptCompileFailed("无法创建 NSAppleScript")
        }
        var errDict: NSDictionary?
        appleScript.executeAndReturnError(&errDict)
        if let err = errDict {
            let code = (err[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? -1
            let msg = (err[NSAppleScript.errorMessage] as? String) ?? "unknown AppleScript error"
            TVLog.error("GhosttyBridge", "sendText failed id=\(id) code=\(code): \(msg)")
            throw GhosttyBridgeError.scriptExecutionFailed(code: code, message: msg)
        }
    }

    @MainActor
    public static func sendKey(_ keyName: String, toTerminalID id: String) throws {
        let escID = escapeAppleScriptLiteral(id)
        let escKey = escapeAppleScriptLiteral(keyName)
        let script = """
        tell application "Ghostty"
            set targetTerm to first terminal whose id is "\(escID)"
            send key "\(escKey)" to targetTerm
        end tell
        """
        _ = try runAppleScript(script)
    }

    public static func focusTerminalScript(id: String) -> String {
        let escID = escapeAppleScriptLiteral(id)
        return """
        tell application "Ghostty"
            set targetTerm to first terminal whose id is "\(escID)"
            focus targetTerm
            activate
        end tell
        """
    }

    @MainActor
    public static func focusTerminal(id: String) {
        _ = try? runAppleScript(focusTerminalScript(id: id))
    }

    @MainActor
    private static func runAppleScript(_ source: String) throws -> String {
        guard let appleScript = NSAppleScript(source: source) else {
            throw GhosttyBridgeError.scriptCompileFailed("NSAppleScript 初始化失败")
        }
        var errDict: NSDictionary?
        let descriptor = appleScript.executeAndReturnError(&errDict)
        if let err = errDict {
            let code = (err[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? -1
            let msg = (err[NSAppleScript.errorMessage] as? String) ?? "unknown error"
            TVLog.warn("GhosttyBridge", "AppleScript failed code=\(code): \(msg)")
            throw GhosttyBridgeError.scriptExecutionFailed(code: code, message: msg)
        }
        return descriptor.stringValue ?? ""
    }
}
