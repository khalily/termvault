import AppKit
import Foundation

/// E2E runtime configuration isolated strictly to `.e2e` bundle identifiers.
/// Production builds (`io.termvault.app`) unconditionally resolve to `.disabled`.
public struct E2ERuntimeConfig: Equatable, Sendable {
    /// Sub-normal window level (`layer = -1`) keeping E2E main windows, sheets, and panels
    /// strictly below normal user windows (`layer = 0`) in macOS WindowServer compositor order.
    public static let backgroundWindowLevel = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)

    public let noActivate: Bool
    public let terminalSocketPath: String?

    public var isEnabled: Bool {
        noActivate || terminalSocketPath != nil
    }

    public static let disabled = E2ERuntimeConfig(noActivate: false, terminalSocketPath: nil)

    public init(noActivate: Bool, terminalSocketPath: String?) {
        self.noActivate = noActivate
        self.terminalSocketPath = terminalSocketPath
    }

    public static func resolve(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleID: String? = Bundle.main.bundleIdentifier
    ) -> E2ERuntimeConfig {
        let allowedBundleID = "\(TermVaultIdentifiers.defaultBundleID).e2e"
        guard bundleID == allowedBundleID else {
            return .disabled
        }
        let noActivateArg = arguments.contains("--no-activate")
        let noActivateEnv = isTruthy(environment["TERMVAULT_E2E_NO_ACTIVATE"])
        let rawSock = environment["TERMVAULT_E2E_TERMINAL_SOCK"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sock = (rawSock?.hasPrefix("/") == true) ? rawSock : nil
        return E2ERuntimeConfig(
            noActivate: noActivateArg || noActivateEnv || sock != nil,
            terminalSocketPath: sock
        )
    }

    private static func isTruthy(_ raw: String?) -> Bool {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return false
        }
        return value == "1" || value == "true" || value == "yes"
    }
}
