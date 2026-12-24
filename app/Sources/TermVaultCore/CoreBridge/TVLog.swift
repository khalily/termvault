import Foundation
import os.log

/// Writes structured diagnostic logs to both os.Logger and stderr (~/Library/Logs/TermVault.err.log).
/// Never pass passwords, TOTP codes, private keys, or master keys to these functions.
public enum TVLog {
    private static let queue = DispatchQueue(label: TermVaultIdentifiers.queueLabel("log"))
    private static let subsystem = TermVaultIdentifiers.logSubsystem
    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public static func info(_ category: String, _ message: String) {
        emit(level: "INFO", category: category, message: message)
    }

    public static func warn(_ category: String, _ message: String) {
        emit(level: "WARN", category: category, message: message)
    }

    public static func error(_ category: String, _ message: String) {
        emit(level: "ERROR", category: category, message: message)
    }

    private static func emit(level: String, category: String, message: String) {
        let logger = Logger(subsystem: subsystem, category: category)
        switch level {
        case "ERROR":
            logger.error("\(message, privacy: .public)")
        case "WARN":
            logger.warning("\(message, privacy: .public)")
        default:
            logger.info("\(message, privacy: .public)")
        }
        queue.async {
            let ts = isoFormatter.string(from: Date())
            let line = "[\(ts)] [\(level)] [\(category)] \(message)\n"
            if let data = line.data(using: .utf8) {
                FileHandle.standardError.write(data)
            }
        }
    }
}
