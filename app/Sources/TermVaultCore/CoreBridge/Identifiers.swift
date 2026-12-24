import Foundation

public enum TermVaultIdentifiers {
    public static let defaultBundleID = "io.termvault.app"

    public static func resolveBundleID(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> String {
        guard let bid = bundleIdentifier, !bid.isEmpty, !bid.hasPrefix("com.apple.dt.") else {
            return defaultBundleID
        }
        return bid
    }

    public static var bundleID: String { resolveBundleID() }
    public static var logSubsystem: String { bundleID }
    public static var keychainService: String { "\(bundleID).masterkey" }
    public static func queueLabel(_ suffix: String) -> String { "\(bundleID).\(suffix)" }
}
