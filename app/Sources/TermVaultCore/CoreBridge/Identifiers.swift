import Foundation

public enum TermVaultIdentifiers {
    public static let defaultBundleID = "io.termvault.app"

    public static func resolveBundleID(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> String {
        guard let bid = bundleIdentifier, !bid.isEmpty, !bid.hasPrefix("com.apple.dt.") else {
            return defaultBundleID
        }
        return bid
    }

    public static func resolveDataDir(
        env: [String: String] = ProcessInfo.processInfo.environment,
        homeDir: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        if let override = env["TERMVAULT_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        return homeDir
            .appendingPathComponent("Library/Application Support/TermVault").path
    }

    public static var defaultDataDir: String { resolveDataDir() }
    public static var bundleID: String { resolveBundleID() }
    public static var logSubsystem: String { bundleID }
    public static var keychainService: String { "\(bundleID).masterkey" }
    public static func queueLabel(_ suffix: String) -> String { "\(bundleID).\(suffix)" }
}
