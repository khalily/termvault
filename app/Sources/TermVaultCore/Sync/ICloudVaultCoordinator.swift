import Foundation
import os.log

public enum ICloudSyncState: Equatable, Sendable {
    case idle
    case synced(Date)
    case missingVault
    case conflictDetected(count: Int)
    case error(String)
}

public struct VaultBackupFile: Identifiable, Sendable {
    public let url: URL
    public let createdAt: Date
    public let sizeBytes: Int64
    public var id: String { url.path }
}

/// Coordinates atomic reads/writes to iCloud Drive `terminal.kdbx`, suppresses self-triggered reloads,
/// detects NSFileVersion conflict copies, and maintains rolling 0600 snapshots locally and in iCloud.
public final class ICloudVaultCoordinator: NSObject, NSFilePresenter, @unchecked Sendable {
    private let logger = Logger(subsystem: TermVaultIdentifiers.logSubsystem, category: "ICloudVaultCoordinator")
    public let presentedItemOperationQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = TermVaultIdentifiers.queueLabel("icloud")
        q.maxConcurrentOperationCount = 1
        return q
    }()

    public private(set) var vaultURL: URL
    public var presentedItemURL: URL? { vaultURL }
    public let localBackupDir: URL
    public var iCloudBackupDir: URL {
        vaultURL.deletingLastPathComponent().appendingPathComponent("Backups", isDirectory: true)
    }

    private var suppressReloadUntil: Date = .distantPast
    private var isRegistered = false

    public var onExternalChange: (() -> Void)?
    public var onConflictDetected: (([URL]) -> Void)?

    public static func resolveDefaultVaultPath(
        env: [String: String] = ProcessInfo.processInfo.environment,
        homeDir: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        if let override = env["TERMVAULT_VAULT_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        return homeDir
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/Vault/terminal.kdbx").path
    }

    public static func resolveCreateDefaultVaultPath(
        env: [String: String] = ProcessInfo.processInfo.environment,
        homeDir: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> String {
        if let override = env["TERMVAULT_VAULT_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        let iCloudRoot = homeDir.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        var isDir: ObjCBool = false
        if fileManager.fileExists(atPath: iCloudRoot.path, isDirectory: &isDir), isDir.boolValue {
            return iCloudRoot.appendingPathComponent("Vault/terminal.kdbx").path
        }
        return homeDir.appendingPathComponent("Documents/TermVault/terminal.kdbx").path
    }

    public static func resolveInitialVaultPath(
        env: [String: String] = ProcessInfo.processInfo.environment,
        savedVaultPath: String?,
        homeDir: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        if let override = env["TERMVAULT_VAULT_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        if let saved = savedVaultPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !saved.isEmpty {
            return saved
        }
        return resolveDefaultVaultPath(env: env, homeDir: homeDir)
    }

    public static var defaultVaultPath: String {
        resolveDefaultVaultPath()
    }

    public init(vaultPath: String? = nil, dataDir: String? = nil) {
        self.vaultURL = URL(fileURLWithPath: vaultPath ?? Self.defaultVaultPath)
        let baseDir = URL(fileURLWithPath: dataDir ?? TermVaultIdentifiers.defaultDataDir)
        self.localBackupDir = baseDir.appendingPathComponent("backups", isDirectory: true)
        super.init()
    }

    public func startMonitoring() {
        guard !isRegistered else { return }
        NSFileCoordinator.addFilePresenter(self)
        isRegistered = true
        checkForConflicts()
        logger.info("Monitoring iCloud vault at \(self.vaultURL.path, privacy: .public)")
    }

    public func stopMonitoring() {
        guard isRegistered else { return }
        NSFileCoordinator.removeFilePresenter(self)
        isRegistered = false
    }

    public func updateVaultPath(_ newPath: String) {
        let wasReg = isRegistered
        if wasReg { stopMonitoring() }
        vaultURL = URL(fileURLWithPath: newPath)
        if wasReg { startMonitoring() }
    }

    public func coordinateWrite<T>(_ work: () async throws -> T) async throws -> T {
        suppressReloadUntil = Date().addingTimeInterval(3.0)
        // Snapshot current file locally before replacing.
        createRollingLocalBackup()
        let coordinator = NSFileCoordinator(filePresenter: self)
        var coordErr: NSError?
        var ready = false
        coordinator.coordinate(writingItemAt: vaultURL, options: .forReplacing, error: &coordErr) { _ in
            ready = true
        }
        if let err = coordErr {
            logger.error("NSFileCoordinator write check warning: \(err.localizedDescription, privacy: .public)")
        }
        _ = ready
        let result = try await work()
        suppressReloadUntil = Date().addingTimeInterval(2.5)
        return result
    }

    public func presentedItemDidChange() {
        guard Date() > suppressReloadUntil else { return }
        logger.info("Detected external change on \(self.vaultURL.lastPathComponent, privacy: .public)")
        checkForConflicts()
        let cb = onExternalChange
        Task { @MainActor in cb?() }
    }

    public func presentedItemDidGain(_ version: NSFileVersion) {
        guard version.isConflict else { return }
        checkForConflicts()
    }

    public func unresolvedConflictURLs() -> [URL] {
        var urls: [URL] = []
        if let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: vaultURL) {
            for v in versions where v.isConflict {
                urls.append(v.url)
            }
        }
        // Also scan sibling conflict copies produced by Finder/iCloud/KeePassXC sync.
        let dir = vaultURL.deletingLastPathComponent()
        let stem = vaultURL.deletingPathExtension().lastPathComponent
        if let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for item in items where item != vaultURL && item.pathExtension == "kdbx" {
                let name = item.deletingPathExtension().lastPathComponent
                if name != "\(stem).old" && (name.contains("冲突") || name.lowercased().contains("conflict") || name.contains("\(stem) ")) {
                    urls.append(item)
                }
            }
        }
        return Array(Set(urls)).sorted { $0.path < $1.path }
    }

    public func checkForConflicts() {
        let conflicts = unresolvedConflictURLs()
        if !conflicts.isEmpty {
            logger.warning("Detected \(conflicts.count) unresolved conflict version(s)")
            let cb = onConflictDetected
            Task { @MainActor in cb?(conflicts) }
        }
    }

    public func markConflictResolved(_ url: URL) {
        if let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: vaultURL) {
            for v in versions where v.url == url {
                v.isResolved = true
                try? v.remove()
                return
            }
        }
        // If it was a sibling conflict copy file, move it into localBackupDir instead of deleting silently.
        if FileManager.default.fileExists(atPath: url.path), url.deletingLastPathComponent() == vaultURL.deletingLastPathComponent() {
            try? FileManager.default.createDirectory(at: localBackupDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let dst = localBackupDir.appendingPathComponent("resolved-\(Int(Date().timeIntervalSince1970))-\(url.lastPathComponent)")
            try? FileManager.default.moveItem(at: url, to: dst)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
        }
    }

    public func createRollingLocalBackup(keep: Int = 10) {
        guard FileManager.default.fileExists(atPath: vaultURL.path) else { return }
        do {
            try FileManager.default.createDirectory(at: localBackupDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyyMMdd-HHmmss"
            let dst = localBackupDir.appendingPathComponent("terminal-\(fmt.string(from: Date())).kdbx")
            if FileManager.default.fileExists(atPath: dst.path) {
                try? FileManager.default.removeItem(at: dst)
            }
            try FileManager.default.copyItem(at: vaultURL, to: dst)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
            pruneBackups(in: localBackupDir, keep: keep)
        } catch {
            logger.error("Local rolling backup failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    public func nextICloudBackupDestination() -> String {
        let dir = iCloudBackupDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        return dir.appendingPathComponent("terminal-\(fmt.string(from: Date())).kdbx").path
    }

    public func pruneBackups(in dir: URL, keep: Int = 10) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let kdbxFiles = files.filter { $0.pathExtension == "kdbx" }
        let sorted = kdbxFiles.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        if sorted.count > keep {
            for old in sorted.dropFirst(keep) {
                try? FileManager.default.removeItem(at: old)
            }
        }
    }

    public func listBackups() -> [VaultBackupFile] {
        var result: [VaultBackupFile] = []
        for dir in [iCloudBackupDir, localBackupDir] {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for f in files where f.pathExtension == "kdbx" {
                let rv = try? f.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                result.append(VaultBackupFile(
                    url: f,
                    createdAt: rv?.contentModificationDate ?? .distantPast,
                    sizeBytes: Int64(rv?.fileSize ?? 0)
                ))
            }
        }
        return result.sorted { $0.createdAt > $1.createdAt }
    }

    deinit {
        stopMonitoring()
    }
}
