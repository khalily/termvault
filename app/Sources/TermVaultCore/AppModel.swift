import AppKit
import Foundation
import SwiftUI
import os.log

public enum SidebarSection: String, CaseIterable, Identifiable, Hashable {
    case all = "全部"
    case favorites = "收藏"
    case passwords = "终端密码"
    case sshKeys = "SSH 密钥"
    case trash = "回收站"

    public var id: String { rawValue }
    public var systemImage: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .favorites: return "star.fill"
        case .passwords: return "terminal.fill"
        case .sshKeys: return "key.horizontal.fill"
        case .trash: return "trash"
        }
    }
}

public struct ToastMessage: Equatable, Identifiable {
    public let id = UUID()
    public let text: String
    public let isWarning: Bool
}

@MainActor
public final class AppModel: ObservableObject {
    public static weak var activeInstance: AppModel?
    private let logger = Logger(subsystem: TermVaultIdentifiers.logSubsystem, category: "AppModel")

    public let core: VaultCoreClient
    public let bioStore: BiometricKeyStore
    public let coordinator: ICloudVaultCoordinator
    public let e2eConfig: E2ERuntimeConfig
    public let hotKey = HotKeyManager()
    public let promptWatcher = TerminalPromptWatcher()
    public var autoLock: AutoLockManager!
    private let e2eTerminalClient: E2ESimulatedTerminalClient?
    private let sequenceExecutor: SequenceExecutor
    private let tmuxExecutor = SequenceExecutor.liveTmux()

    @Published public var status: VaultStatus?
    @Published public var entries: [EntrySummary] = []
    @Published public var selectedSection: SidebarSection = .all
    @Published public var selectedEntryID: String?
    @Published public var selectedSecret: EntrySecret?
    @Published public var selectedPublicKey: PublicKeyInfo?
    @Published public var searchText: String = ""

    @Published public var vaultPath: String
    @Published public var keyFilePath: String = ""
    @Published public var unlockError: String?
    @Published public var isBusy: Bool = false

    @Published public var syncState: ICloudSyncState = .idle
    @Published public var conflictURLs: [URL] = []
    @Published public var backups: [VaultBackupFile] = []

    @Published public var autoLockMinutes: Int
    @Published public var sshPolicy: String
    @Published public var cliPolicy: String
    @Published public var quickAccessCombo: HotKeyCombo
    @Published public var showDockIcon: Bool
    @Published public var autoPopOnPasswordPrompt: Bool

    @Published public var toast: ToastMessage?
    @Published public var lastCapturedTerminal: GhosttyTerminalInfo?
    @Published public var activeSSHAuth: SSHAuthRequest?
    @Published public var activeCLIAuth: CLIAuthRequest?
    @Published public var lockRemainingSeconds: Int?
    @Published public var totpTick: Int = 0
    @Published public var isQuickAccessVisible: Bool = false
    @Published public var isMainWindowVisible: Bool = false
    @Published public var isMainSheetOpen: Bool = false
    @Published public var hudSessionID: UUID = UUID()

    private var activePromptKey: String?
    private var previousExternalAppPID: pid_t = 0
    private var sshAuthPreviousAppPID: pid_t = 0
    private var cliAuthPreviousAppPID: pid_t = 0
    private var quickAccessResignGuard = QuickAccessResignGuard()

    // In-memory master password cache ONLY while unlocked for external iCloud reload.
    private var activeMasterPassword: String?
    private var quickAccessController: QuickAccessPanelController?
    private var sshAuthController: SSHAuthPanelController?
    private var cliAuthController: CLIAuthPanelController?
    private var sshAuthContinuation: CheckedContinuation<AuthCallbackResponse, Never>?
    private var cliAuthContinuation: CheckedContinuation<AuthCallbackResponse, Never>?
    private var cliAuthTimeoutTask: Task<Void, Never>?
    private var tickTimer: Timer?
    private var isRefreshingSelectedTOTP = false
    private var toastClearTask: Task<Void, Never>?

    public var isUnlocked: Bool { status?.unlocked ?? false }
    public var canRunMainWindowCommands: Bool {
        isUnlocked && isMainWindowVisible && !isMainSheetOpen && !isQuickAccessVisible && activeSSHAuth == nil && activeCLIAuth == nil
    }
    public var canLockFromMenu: Bool {
        isUnlocked && activeSSHAuth == nil && activeCLIAuth == nil
    }
    public var touchIDConfigured: Bool { bioStore.isConfigured }
    public var touchIDTier: BiometricTier { bioStore.activeTier }

    nonisolated public static func resolveInitialSSHPolicy(saved: String?) -> String {
        switch saved?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "session": return "session"
        case "always": return "always"
        default: return "always"
        }
    }

    nonisolated public static func resolveInitialCLIPolicy(saved: String?) -> String {
        switch saved?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "disabled": return "disabled"
        case "always": return "always"
        case "tty_session": return "tty_session"
        default: return "always"
        }
    }

    nonisolated public static func isHotKeyDisabled(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = env["TERMVAULT_DISABLE_HOTKEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() else {
            return false
        }
        return raw == "1" || raw == "true" || raw == "yes"
    }

    public init(e2eConfig: E2ERuntimeConfig = .resolve()) {
        self.e2eConfig = e2eConfig
        if let sock = e2eConfig.terminalSocketPath {
            let client = E2ESimulatedTerminalClient(socketPath: sock)
            self.e2eTerminalClient = client
            self.sequenceExecutor = .e2eSimulated(client: client)
        } else {
            self.e2eTerminalClient = nil
            self.sequenceExecutor = .liveGhostty()
        }
        let defaults = UserDefaults.standard
        let savedVault = ICloudVaultCoordinator.resolveInitialVaultPath(
            savedVaultPath: defaults.string(forKey: "tv.vaultPath")
        )
        let resolvedDataDir = TermVaultIdentifiers.defaultDataDir
        self.vaultPath = savedVault
        self.keyFilePath = defaults.string(forKey: "tv.keyFilePath") ?? ""
        self.autoLockMinutes = defaults.object(forKey: "tv.autoLockMinutes") as? Int ?? 15
        self.sshPolicy = Self.resolveInitialSSHPolicy(saved: defaults.string(forKey: "tv.sshPolicy"))
        self.cliPolicy = Self.resolveInitialCLIPolicy(saved: defaults.string(forKey: "tv.cliPolicy"))
        self.showDockIcon = defaults.object(forKey: "tv.showDockIcon") as? Bool ?? true
        self.autoPopOnPasswordPrompt = defaults.object(forKey: "tv.autoPopOnPasswordPrompt") as? Bool ?? true
        if let comboData = defaults.data(forKey: "tv.quickAccessCombo"),
           let decoded = try? JSONDecoder().decode(HotKeyCombo.self, from: comboData) {
            self.quickAccessCombo = decoded
        } else {
            self.quickAccessCombo = .defaultQuickAccess
        }

        self.core = VaultCoreClient(dataDir: resolvedDataDir)
        self.bioStore = BiometricKeyStore(dataDir: resolvedDataDir)
        self.coordinator = ICloudVaultCoordinator(vaultPath: savedVault, dataDir: resolvedDataDir)

        self.autoLock = AutoLockManager(timeoutMinutes: self.autoLockMinutes) { [weak self] in
            Task { @MainActor in
                await self?.lockVault()
            }
        }

        self.quickAccessController = QuickAccessPanelController(
            model: self,
            nonActivatingPresentation: e2eConfig.noActivate
        )
        self.sshAuthController = SSHAuthPanelController(
            model: self,
            nonActivatingPresentation: e2eConfig.noActivate
        )
        self.cliAuthController = CLIAuthPanelController(
            model: self,
            nonActivatingPresentation: e2eConfig.noActivate
        )

        wireCallbacks()
        startEngine()
        startTickTimer()
        refreshBackups()
        Self.activeInstance = self
    }

    private func wireCallbacks() {
        core.onVaultChanged = { [weak self] newStatus in
            guard let self else { return }
            self.status = newStatus
            Task { @MainActor in
                if newStatus.unlocked {
                    await self.refreshEntries()
                } else {
                    self.entries = []
                    self.selectedSecret = nil
                    self.activeMasterPassword = nil
                }
            }
        }

        core.onSSHAuthRequest = { [weak self] req in
            guard let self else { return AuthCallbackResponse(approved: false) }
            return await self.handleSSHAuthRequest(req)
        }

        core.onCLIAuthRequest = { [weak self] req in
            guard let self else { return AuthCallbackResponse(approved: false) }
            return await self.handleCLIAuthRequest(req)
        }

        coordinator.onExternalChange = { [weak self] in
            guard let self else { return }
            self.refreshBackups()
            if self.isUnlocked, let pw = self.activeMasterPassword {
                Task { @MainActor in
                    await self.reloadVaultFromDisk(password: pw)
                }
            }
        }

        coordinator.onConflictDetected = { [weak self] urls in
            guard let self else { return }
            self.conflictURLs = urls
            self.syncState = .conflictDetected(count: urls.count)
        }
    }

    private func startEngine() {
        do {
            try core.start(sshPolicy: sshPolicy, cliPolicy: cliPolicy)
        } catch {
            logger.error("Failed starting vaultcore: \(error.localizedDescription, privacy: .public)")
            showToast("核心引擎启动失败: \(error.localizedDescription)", isWarning: true)
            return
        }

        if FileManager.default.fileExists(atPath: vaultPath) {
            coordinator.startMonitoring()
            syncState = .idle
        } else {
            syncState = .missingVault
        }

        registerQuickAccessHotKey()
        configurePromptWatcher()

        Task { @MainActor in
            try? await core.setSSHPolicy(self.sshPolicy)
            if let st = try? await core.setCLIPolicy(self.cliPolicy) {
                self.status = st
            } else if let st = try? await core.status() {
                self.status = st
            }
        }
    }

    public func refreshStatus() async {
        if let st = try? await core.status() {
            self.status = st
        }
    }

    private func configurePromptWatcher() {
        promptWatcher.isEnabled = autoPopOnPasswordPrompt
        if let client = e2eTerminalClient {
            promptWatcher.simulatedFrontmostProvider = { client.frontmostApp() }
            promptWatcher.simulatedFocusedGhosttyProvider = { client.focusedTerminal() }
            promptWatcher.inspectionProbes = TTYInspectionProbes(
                readAXFocusedTerminalTail: { pid in client.readAXTail(pid: pid) }
            )
        }
        promptWatcher.shouldSuppressPolling = { [weak self] in
            guard let self else { return true }
            return self.isQuickAccessVisible || self.activeSSHAuth != nil || self.activeCLIAuth != nil
        }
        promptWatcher.onPromptDetected = { [weak self] term, promptKey in
            guard let self else { return }
            Task { @MainActor in
                await self.presentQuickAccessForDetectedPrompt(term, promptKey: promptKey)
            }
        }
        promptWatcher.start()
        TVLog.info("AppModel", "TermVault initialized vaultPath=\(vaultPath) touchID=\(bioStore.activeTier.rawValue) autoPop=\(autoPopOnPasswordPrompt) axTrusted=\(TerminalAccessibilityReader.isTrusted()) e2eNoActivate=\(e2eConfig.noActivate) e2eSimTerminal=\(e2eTerminalClient != nil)")
    }

    public func updateAutoPopOnPasswordPrompt(_ enabled: Bool) {
        autoPopOnPasswordPrompt = enabled
        UserDefaults.standard.set(enabled, forKey: "tv.autoPopOnPasswordPrompt")
        promptWatcher.isEnabled = enabled
    }

    public static func shouldRefreshSelectedTOTP(
        isMainWindowVisible: Bool,
        isUnlocked: Bool,
        selectedSecret: EntrySecret?
    ) -> Bool {
        guard isMainWindowVisible, isUnlocked, let secret = selectedSecret else {
            return false
        }
        return secret.hasTOTP || secret.totp != nil
    }

    public func refreshSelectedTOTP() async {
        guard !isRefreshingSelectedTOTP,
              Self.shouldRefreshSelectedTOTP(
                  isMainWindowVisible: isMainWindowVisible,
                  isUnlocked: isUnlocked,
                  selectedSecret: selectedSecret
              ),
              let uuid = selectedSecret?.uuid else {
            return
        }
        isRefreshingSelectedTOTP = true
        defer { isRefreshingSelectedTOTP = false }
        do {
            let sec = try await core.getEntrySecret(uuid: uuid)
            guard isUnlocked, selectedEntryID == uuid else { return }
            self.selectedSecret = sec
        } catch {
            logger.error("refreshSelectedTOTP failed uuid=\(uuid, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func startTickTimer() {
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard self.isQuickAccessVisible || self.isMainWindowVisible else { return }
                self.totpTick &+= 1
                self.lockRemainingSeconds = self.isUnlocked ? self.autoLock.remainingSeconds : nil
                if Self.shouldRefreshSelectedTOTP(
                    isMainWindowVisible: self.isMainWindowVisible,
                    isUnlocked: self.isUnlocked,
                    selectedSecret: self.selectedSecret
                ) {
                    await self.refreshSelectedTOTP()
                }
            }
        }
    }

    public func registerQuickAccessHotKey() {
        if Self.isHotKeyDisabled() {
            TVLog.info("AppModel", "Global hotkey registration disabled via TERMVAULT_DISABLE_HOTKEY")
            return
        }
        hotKey.register(combo: quickAccessCombo) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                await self.toggleQuickAccessHUD()
            }
        }
    }

    public func updateQuickAccessHotKey(_ combo: HotKeyCombo) {
        quickAccessCombo = combo
        if let data = try? JSONEncoder().encode(combo) {
            UserDefaults.standard.set(data, forKey: "tv.quickAccessCombo")
        }
        registerQuickAccessHotKey()
    }

    public func updateAutoLockMinutes(_ minutes: Int) {
        autoLockMinutes = minutes
        UserDefaults.standard.set(minutes, forKey: "tv.autoLockMinutes")
        autoLock.updateTimeout(minutes: minutes)
    }

    public func updateSSHPolicy(_ policy: String) {
        let resolved = Self.resolveInitialSSHPolicy(saved: policy)
        sshPolicy = resolved
        UserDefaults.standard.set(resolved, forKey: "tv.sshPolicy")
        Task {
            try? await core.setSSHPolicy(resolved)
            if let st = try? await core.status() {
                self.status = st
            }
        }
    }

    public func updateCLIPolicy(_ policy: String) {
        let resolved = Self.resolveInitialCLIPolicy(saved: policy)
        cliPolicy = resolved
        UserDefaults.standard.set(resolved, forKey: "tv.cliPolicy")
        Task {
            do {
                let st = try await core.setCLIPolicy(resolved)
                self.status = st
            } catch {
                logger.error("updateCLIPolicy failed policy=\(resolved, privacy: .public): \(error.localizedDescription, privacy: .public)")
                showToast("更新 CLI 策略失败: \(error.localizedDescription)", isWarning: true)
            }
        }
    }

    public func revokeCLISessions() {
        Task {
            do {
                let st = try await core.revokeCLISessions()
                self.status = st
                showToast("已撤销所有 CLI 临时会话授权")
            } catch {
                logger.error("revokeCLISessions failed: \(error.localizedDescription, privacy: .public)")
                showToast("撤销 CLI 会话失败: \(error.localizedDescription)", isWarning: true)
            }
        }
    }

    public func updateVaultPath(_ path: String) {
        vaultPath = path
        UserDefaults.standard.set(path, forKey: "tv.vaultPath")
        coordinator.updateVaultPath(path)
        syncState = FileManager.default.fileExists(atPath: path) ? .idle : .missingVault
        refreshBackups()
    }

    public func switchVault(to path: String) async {
        let changed = path != vaultPath
        if isUnlocked {
            await lockVault()
        }
        if changed {
            bioStore.clear()
            updateKeyFilePath("")
        }
        updateVaultPath(path)
        unlockError = nil
        if FileManager.default.fileExists(atPath: path) {
            coordinator.startMonitoring()
        }
    }

    public func createVault(
        at path: String,
        password: String,
        keyFilePath: String = "",
        databaseName: String = "TermVault",
        enableTouchID: Bool = false
    ) async -> Bool {
        let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPath.isEmpty else {
            unlockError = "请选择密码库保存路径"
            return false
        }
        guard !password.isEmpty else {
            unlockError = "请输入主密码"
            return false
        }
        isBusy = true
        unlockError = nil
        defer { isBusy = false }

        do {
            let previousPath = self.vaultPath
            let st = try await core.createVault(
                path: cleanPath,
                password: password,
                keyFilePath: keyFilePath,
                databaseName: databaseName
            )
            if cleanPath != previousPath && !enableTouchID {
                bioStore.clear()
            }
            self.vaultPath = cleanPath
            UserDefaults.standard.set(cleanPath, forKey: "tv.vaultPath")
            self.keyFilePath = keyFilePath
            UserDefaults.standard.set(keyFilePath, forKey: "tv.keyFilePath")
            self.coordinator.updateVaultPath(cleanPath)
            self.coordinator.startMonitoring()

            self.status = st
            self.activeMasterPassword = password
            self.entries = []
            self.searchText = ""
            self.selectedSection = .all
            self.selectedEntryID = nil
            self.selectedSecret = nil
            self.selectedPublicKey = nil
            self.syncState = .synced(Date())
            self.autoLock.recordActivity()

            if enableTouchID {
                do {
                    try bioStore.saveMasterPassword(password)
                    showToast("已创建并解锁密码库，已启用 Touch ID（\(bioStore.activeTier.rawValue)）")
                } catch {
                    showToast("密码库已创建，但 Touch ID 启用失败: \(error.localizedDescription)", isWarning: true)
                }
            } else {
                showToast("已创建并解锁密码库")
            }
            await refreshEntries()
            refreshBackups()
            return true
        } catch {
            unlockError = error.localizedDescription
            logger.error("Vault create failed path=\(cleanPath, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    public func updateKeyFilePath(_ path: String) {
        keyFilePath = path
        UserDefaults.standard.set(path, forKey: "tv.keyFilePath")
    }

    public func updateShowDockIcon(_ show: Bool) {
        showDockIcon = show
        UserDefaults.standard.set(show, forKey: "tv.showDockIcon")
        NSApp.setActivationPolicy(show ? .regular : .accessory)
    }

    public func showToast(_ text: String, isWarning: Bool = false) {
        toast = ToastMessage(text: text, isWarning: isWarning)
        toastClearTask?.cancel()
        toastClearTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if !Task.isCancelled {
                self.toast = nil
            }
        }
    }

    // MARK: - Unlock / Lock / Biometrics

    public func unlockWithPassword(_ password: String, enableTouchID: Bool = false) async -> Bool {
        guard !password.isEmpty else {
            unlockError = "请输入主密码"
            return false
        }
        isBusy = true
        unlockError = nil
        defer { isBusy = false }

        do {
            let st = try await core.openVault(path: vaultPath, password: password, keyFilePath: keyFilePath)
            self.status = st
            self.activeMasterPassword = password
            self.syncState = .synced(Date())
            self.autoLock.recordActivity()
            if enableTouchID {
                do {
                    try bioStore.saveMasterPassword(password)
                    showToast("已启用 Touch ID 快速解锁（\(bioStore.activeTier.rawValue)）")
                } catch {
                    showToast("密码已解锁，但 Touch ID 启用失败: \(error.localizedDescription)", isWarning: true)
                }
            }
            await refreshEntries()
            return true
        } catch {
            unlockError = error.localizedDescription
            logger.error("Vault unlock failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    @discardableResult
    public func unlockWithTouchID(reason: String = "解锁 TermVault 终端密码库") async -> Bool {
        guard bioStore.isConfigured else { return false }
        let quickAccessVisible = isQuickAccessVisible
        quickAccessResignGuard.beginBiometric(quickAccessWasVisible: quickAccessVisible)
        TVLog.info("AppModel", "Starting Touch ID unlock quickAccessVisible=\(quickAccessVisible)")
        isBusy = true
        unlockError = nil
        var unlocked = false
        defer {
            isBusy = false
            let shouldReopen = quickAccessResignGuard.finishBiometric()
            if shouldReopen {
                TVLog.info("AppModel", "Restoring Quick Access after Touch ID unlocked=\(unlocked)")
                quickAccessController?.show()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                    Task { @MainActor in
                        guard let self else { return }
                        if self.isQuickAccessVisible {
                            self.focusQuickAccessHUD()
                        }
                        self.quickAccessResignGuard.completePostBiometricRefocus()
                    }
                }
            }
        }

        do {
            let pw = try await bioStore.unlockMasterPassword(reason: reason)
            unlocked = await unlockWithPassword(pw, enableTouchID: false)
            return unlocked
        } catch {
            unlockError = "Touch ID 未通过，可输入主密码解锁"
            logger.info("Touch ID unlock cancelled/failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    public func enableTouchIDForCurrentSession() {
        guard let pw = activeMasterPassword else {
            showToast("请先解锁数据库", isWarning: true)
            return
        }
        do {
            try bioStore.saveMasterPassword(pw)
            objectWillChange.send()
            showToast("已绑定 Touch ID（\(bioStore.activeTier.rawValue)）")
        } catch {
            showToast("绑定失败: \(error.localizedDescription)", isWarning: true)
        }
    }

    public func disableTouchID() {
        bioStore.clear()
        objectWillChange.send()
        showToast("已清除 Touch ID 密钥缓存")
    }

    public func lockVault() async {
        activeMasterPassword = nil
        selectedSecret = nil
        selectedPublicKey = nil
        selectedEntryID = nil
        entries = []
        quickAccessController?.hide()
        if activeCLIAuth != nil || cliAuthContinuation != nil {
            denyActiveCLIAuth()
        }
        if activeSSHAuth != nil || sshAuthContinuation != nil {
            denyActiveSSHAuth()
        }
        do {
            status = try await core.lockVault()
        } catch {
            logger.error("lockVault error: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func reloadVaultFromDisk(password: String) async {
        do {
            let st = try await core.openVault(path: vaultPath, password: password, keyFilePath: keyFilePath)
            status = st
            syncState = .synced(Date())
            await refreshEntries()
            showToast("已同步 iCloud 最新变更")
        } catch {
            syncState = .error(error.localizedDescription)
        }
    }

    // MARK: - Entries CRUD

    public func refreshEntries() async {
        guard isUnlocked else {
            entries = []
            return
        }
        do {
            let list = try await core.listEntries(includeRecycleBin: true)
            self.entries = list
            if let sel = selectedEntryID {
                await loadSelectedDetail(uuid: sel)
            }
        } catch {
            logger.error("refreshEntries failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    public func loadSelectedDetail(uuid: String) async {
        selectedEntryID = uuid
        guard isUnlocked else { return }
        do {
            let sec = try await core.getEntrySecret(uuid: uuid)
            guard isUnlocked, selectedEntryID == uuid else { return }
            self.selectedSecret = sec
            if sec.kind == "ssh_key" {
                let pk = try? await core.getPublicKey(uuid: uuid)
                guard isUnlocked, selectedEntryID == uuid else { return }
                self.selectedPublicKey = pk
            } else {
                self.selectedPublicKey = nil
            }
        } catch {
            logger.error("loadSelectedDetail failed uuid=\(uuid, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    public var filteredEntries: [EntrySummary] {
        let bySection = entries.filter { entry in
            switch selectedSection {
            case .all: return !entry.inRecycleBin
            case .favorites: return !entry.inRecycleBin && entry.favorite
            case .passwords: return !entry.inRecycleBin && !entry.isSSHKey
            case .sshKeys: return !entry.inRecycleBin && entry.isSSHKey
            case .trash: return entry.inRecycleBin
            }
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return bySection }
        return bySection.filter { e in
            e.title.lowercased().contains(q)
                || e.username.lowercased().contains(q)
                || e.url.lowercased().contains(q)
                || e.tagList.contains(where: { $0.lowercased().contains(q) })
        }
    }

    public func savePasswordEntry(_ payload: UpsertPasswordPayload) async throws {
        autoLock.recordActivity()
        let saved = try await coordinator.coordinateWrite {
            try await core.upsertPassword(payload)
        }
        syncState = .synced(Date())
        refreshBackups()
        await refreshEntries()
        await loadSelectedDetail(uuid: saved.uuid)
        showToast("已保存 \(saved.title)")
    }

    public func saveSSHKeyEntry(_ payload: UpsertSSHKeyPayload) async throws {
        autoLock.recordActivity()
        let saved = try await coordinator.coordinateWrite {
            try await core.upsertSSHKey(payload)
        }
        status = try? await core.status()
        syncState = .synced(Date())
        refreshBackups()
        await refreshEntries()
        await loadSelectedDetail(uuid: saved.uuid)
        showToast("已保存 SSH 密钥 \(saved.title)")
    }

    public func generateSSHKey(_ payload: GenerateSSHKeyPayload) async throws -> GenerateSSHKeyResult {
        autoLock.recordActivity()
        let res = try await coordinator.coordinateWrite {
            try await core.generateSSHKey(payload)
        }
        status = try? await core.status()
        syncState = .synced(Date())
        refreshBackups()
        await refreshEntries()
        await loadSelectedDetail(uuid: res.entry.uuid)
        ConcealedPasteboard.shared.copyPublic(res.publicKey)
        showToast("已生成并复制公钥: \(res.entry.title)")
        return res
    }

    public func deleteEntry(uuid: String) async {
        autoLock.recordActivity()
        do {
            try await coordinator.coordinateWrite {
                try await core.deleteEntry(uuid: uuid)
            }
            if selectedEntryID == uuid {
                selectedEntryID = nil
                selectedSecret = nil
                selectedPublicKey = nil
            }
            syncState = .synced(Date())
            refreshBackups()
            await refreshEntries()
            showToast("已移入回收站")
        } catch {
            showToast("删除失败: \(error.localizedDescription)", isWarning: true)
        }
    }

    public func restoreEntry(uuid: String) async {
        autoLock.recordActivity()
        do {
            try await coordinator.coordinateWrite {
                try await core.restoreEntry(uuid: uuid)
            }
            syncState = .synced(Date())
            refreshBackups()
            await refreshEntries()
            showToast("已恢复条目")
        } catch {
            showToast("恢复失败: \(error.localizedDescription)", isWarning: true)
        }
    }

    // MARK: - Backup & Conflict Merge

    public func triggerICloudBackup() async {
        guard isUnlocked else {
            showToast("请先解锁数据库后再备份", isWarning: true)
            return
        }
        let dst = coordinator.nextICloudBackupDestination()
        do {
            try await core.backupSnapshot(destination: dst)
            coordinator.pruneBackups(in: coordinator.iCloudBackupDir, keep: 10)
            refreshBackups()
            showToast("已备份到 iCloud Drive/Vault/Backups")
        } catch {
            showToast("备份失败: \(error.localizedDescription)", isWarning: true)
        }
    }

    public func refreshBackups() {
        backups = coordinator.listBackups()
        conflictURLs = coordinator.unresolvedConflictURLs()
        if !conflictURLs.isEmpty {
            syncState = .conflictDetected(count: conflictURLs.count)
        }
    }

    public func mergeConflict(_ url: URL) async {
        guard isUnlocked else {
            showToast("请先解锁数据库后再合并冲突", isWarning: true)
            return
        }
        do {
            let report = try await coordinator.coordinateWrite {
                try await core.mergeConflictFile(conflictPath: url.path)
            }
            coordinator.markConflictResolved(url)
            refreshBackups()
            await refreshEntries()
            syncState = .synced(Date())
            showToast("已无损合并：新增 \(report.added) / 更新 \(report.updated) / 保留历史 \(report.conflictsPreserved)")
        } catch {
            showToast("合并失败: \(error.localizedDescription)", isWarning: true)
        }
    }

    // MARK: - Quick Access HUD & Injection

    public static func previousExternalAppPID(frontmostPID: pid_t?, selfPID: pid_t) -> pid_t {
        guard let pid = frontmostPID, pid > 0, pid != selfPID else {
            return 0
        }
        return pid
    }

    public func toggleQuickAccessHUD() async {
        if quickAccessController?.isVisible == true {
            closeQuickAccessHUD()
            return
        }
        // Capture frontmost terminal context via pure kernel TTY inspection BEFORE showing HUD.
        if let client = e2eTerminalClient {
            if let simFront = client.frontmostApp() {
                previousExternalAppPID = Self.previousExternalAppPID(
                    frontmostPID: simFront.pid,
                    selfPID: ProcessInfo.processInfo.processIdentifier
                )
                if TTYInspector.isSupportedTerminal(bundleID: simFront.bundleID, name: simFront.name) {
                    let focusedGhostty = (simFront.bundleID == GhosttyBridge.bundleIdentifier)
                        ? client.focusedTerminal()
                        : nil
                    lastCapturedTerminal = TTYInspector.inspectFrontmostTerminalForHUD(
                        frontAppPID: simFront.pid,
                        frontAppBundleID: simFront.bundleID,
                        frontAppName: simFront.name,
                        focusedGhostty: focusedGhostty
                    )
                } else {
                    lastCapturedTerminal = nil
                }
            } else {
                previousExternalAppPID = 0
                lastCapturedTerminal = nil
            }
        } else if let frontApp = NSWorkspace.shared.frontmostApplication {
            previousExternalAppPID = Self.previousExternalAppPID(
                frontmostPID: frontApp.processIdentifier,
                selfPID: ProcessInfo.processInfo.processIdentifier
            )
            if TTYInspector.isSupportedTerminal(bundleID: frontApp.bundleIdentifier, name: frontApp.localizedName) {
                let focusedGhostty = (frontApp.bundleIdentifier == GhosttyBridge.bundleIdentifier)
                    ? GhosttyBridge.focusedTerminalIfAuthorized()
                    : nil
                lastCapturedTerminal = TTYInspector.inspectFrontmostTerminalForHUD(
                    frontAppPID: frontApp.processIdentifier,
                    frontAppBundleID: frontApp.bundleIdentifier ?? "",
                    frontAppName: frontApp.localizedName ?? "Terminal",
                    focusedGhostty: focusedGhostty
                )
            } else {
                lastCapturedTerminal = nil
            }
        } else {
            previousExternalAppPID = 0
            lastCapturedTerminal = nil
        }

        quickAccessController?.show()

        if !isUnlocked && bioStore.isConfigured {
            _ = await unlockWithTouchID(reason: "解锁 TermVault 以使用终端密码")
        }
    }

    public func presentQuickAccessForDetectedPrompt(_ terminal: GhosttyTerminalInfo, promptKey: String) async {
        guard !isQuickAccessVisible else { return }
        activePromptKey = promptKey
        previousExternalAppPID = terminal.appPID
        lastCapturedTerminal = terminal
        quickAccessController?.show()
        if !isUnlocked && bioStore.isConfigured {
            _ = await unlockWithTouchID(reason: "解锁 TermVault 以填入「\(terminal.foregroundCommand)」密码")
        }
    }

    public func handleQuickAccessResignKey() {
        if !quickAccessResignGuard.shouldDismissOnResignKey {
            TVLog.info("AppModel", "Suppressed Quick Access dismiss during Touch ID")
            return
        }
        closeQuickAccessHUD()
    }

    public func closeQuickAccessHUD(restorePreviousApp: Bool = false) {
        let termPID = lastCapturedTerminal?.appPID ?? 0
        let previousPID = termPID > 0 ? termPID : previousExternalAppPID
        previousExternalAppPID = 0
        promptWatcher.markHandled(promptKey: activePromptKey)
        activePromptKey = nil
        quickAccessController?.hide()
        if restorePreviousApp && previousPID > 0 {
            reactivateApp(pid: previousPID)
        }
    }

    public func restoreMainWindowIfParked() {
        quickAccessController?.restoreParkedWindowsFront()
        sshAuthController?.restoreParkedWindowsFront()
        cliAuthController?.restoreParkedWindowsFront()
    }

    public func focusQuickAccessHUD() {
        quickAccessController?.focus()
    }

    public static func rankEntries(
        _ entries: [EntrySummary],
        query: String,
        terminal: GhosttyTerminalInfo?
    ) -> [EntrySummary] {
        let active = entries.filter { !$0.inRecycleBin }
        let contextText = [
            terminal?.name ?? "",
            terminal?.foregroundCommand ?? ""
        ].joined(separator: " ").lowercased()
        let promptHintText = (terminal?.promptHint ?? "").lowercased()

        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [EntrySummary]
        if q.isEmpty {
            filtered = active
        } else {
            filtered = active.filter { e in
                e.title.lowercased().contains(q)
                    || e.username.lowercased().contains(q)
                    || e.url.lowercased().contains(q)
                    || e.tagList.contains(where: { $0.lowercased().contains(q) })
            }
        }

        return filtered.sorted { a, b in
            let sa = contextScore(entry: a, context: contextText, promptHint: promptHintText)
            let sb = contextScore(entry: b, context: contextText, promptHint: promptHintText)
            if sa != sb { return sa > sb }
            if a.favorite != b.favorite { return a.favorite }
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        }
    }

    public func rankedEntriesForQuickAccess(query: String) -> [EntrySummary] {
        Self.rankEntries(entries, query: query, terminal: lastCapturedTerminal)
    }

    private static func contextScore(entry: EntrySummary, context: String, promptHint: String) -> Int {
        guard !context.isEmpty || !promptHint.isEmpty else { return 0 }
        var score = 0
        let tokens = [entry.title, entry.url] + entry.tagList
        for tok in tokens {
            let clean = tok.lowercased()
                .replacingOccurrences(of: "ssh://", with: "")
                .replacingOccurrences(of: "krb5://", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 2 else { continue }
            if !context.isEmpty && context.contains(clean) {
                score += 10
            }
            if !promptHint.isEmpty && promptHint.contains(clean) {
                score += 25
            }
        }
        if !entry.isSSHKey { score += 1 }
        return score
    }

    public func performQuickAccessPrimaryAction(entry: EntrySummary, otpOnly: Bool = false) async {
        guard isQuickAccessVisible else { return }
        autoLock.recordActivity()
        if entry.isSSHKey {
            await copyPublicKey(entry)
            closeQuickAccessHUD(restorePreviousApp: true)
            return
        }

        guard let term = lastCapturedTerminal, term.safety.allowsDirectInjection else {
            // Red state (plain echo) or non-Ghostty: HARD BLOCK injection and concealed-copy instead.
            if otpOnly {
                await copyOTP(entry)
            } else {
                await copyPassword(entry)
            }
            closeQuickAccessHUD(restorePreviousApp: true)
            showToast("已拦截自动输入：请确认在密码框后按 ⌘V（30s 自动清空）", isWarning: true)
            return
        }

        closeQuickAccessHUD()
        let mode = otpOnly ? "otp_only" : "default"
        do {
            let plan = try await core.getInjectionPlan(uuid: entry.uuid, mode: mode)
            guard let steps = plan.steps, !steps.isEmpty else {
                showToast("未生成可注入内容（请检查是否配置了 TOTP）", isWarning: true)
                return
            }

            // Tier 1: Local tmux pane injection (zero AppleScript, zero clipboard, zero ^[[200~).
            if let paneID = term.tmuxPaneID, !paneID.isEmpty {
                try await tmuxExecutor.execute(steps: steps, terminalID: paneID)
                reactivateApp(pid: term.appPID)
                TVLog.info("AppModel", "Injected entry=\(entry.title) via tmux pane=\(paneID)")
                showToast("已安全注入 \(entry.title)")
                return
            }

            // Tier 2: Direct Ghostty AppleScript injection (or simulated terminal socket in E2E).
            if term.appBundleID == GhosttyBridge.bundleIdentifier, !term.tty.isEmpty {
                if let client = e2eTerminalClient {
                    if let ghosttyTermID = client.resolveTerminalID(forTTY: term.tty) {
                        TVLog.info("AppModel", "E2E_SIMULATED_FOCUS_TERMINAL id=\(ghosttyTermID)")
                        try await sequenceExecutor.execute(steps: steps, terminalID: ghosttyTermID)
                        reactivateApp(pid: term.appPID)
                        TVLog.info("AppModel", "Injected entry=\(entry.title) via simulated Ghostty channel tty=\(term.tty)")
                        showToast("已安全注入 \(entry.title)")
                        return
                    }
                } else if let ghosttyTermID = try? GhosttyBridge.resolveTerminalID(forTTY: term.tty) {
                    reactivateApp(pid: term.appPID)
                    if e2eConfig.noActivate {
                        TVLog.info("AppModel", "E2E_SIMULATED_FOCUS_TERMINAL id=\(ghosttyTermID)")
                    } else {
                        GhosttyBridge.focusTerminal(id: ghosttyTermID)
                    }
                    try await sequenceExecutor.execute(steps: steps, terminalID: ghosttyTermID)
                    reactivateApp(pid: term.appPID)
                    if !e2eConfig.noActivate {
                        GhosttyBridge.focusTerminal(id: ghosttyTermID)
                    }
                    TVLog.info("AppModel", "Injected entry=\(entry.title) via Ghostty AppleScript tty=\(term.tty)")
                    showToast("已安全注入 \(entry.title)")
                    return
                }
            }

            // Tier 3: Graceful fallback (Ghostty Quick Terminal / T3 Code / denied Automation) -> concealed clipboard.
            if otpOnly {
                await copyOTP(entry)
            } else {
                await copyPassword(entry)
            }
            reactivateApp(pid: term.appPID)
            TVLog.info("AppModel", "Fallback concealed copy for entry=\(entry.title) tty=\(term.tty) app=\(term.appBundleID)")
            showToast("当前窗口不支持直写，已隐匿复制，请直接 ⌘V（30s 自动清空）", isWarning: true)
        } catch {
            TVLog.error("AppModel", "Injection failed entry=\(entry.title): \(error.localizedDescription)")
            if otpOnly {
                await copyOTP(entry)
            } else {
                await copyPassword(entry)
            }
            reactivateApp(pid: term.appPID)
            showToast("直写失败，已改为隐匿复制，请按 ⌘V 粘贴", isWarning: true)
        }
    }

    private func reactivateApp(pid: pid_t) {
        if e2eConfig.noActivate {
            TVLog.info("AppModel", "E2E_SIMULATED_REACTIVATE pid=\(pid)")
            return
        }
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid) else { return }
        NSApp.yieldActivation(to: app)
        app.activate()
    }

    public func copyPassword(_ entry: EntrySummary) async {
        autoLock.recordActivity()
        do {
            let sec = try await core.getEntrySecret(uuid: entry.uuid)
            ConcealedPasteboard.shared.copySecret(sec.password, clearAfterSeconds: 30)
            showToast("已隐匿复制密码（30s 后清空，Alfred 不记录）")
        } catch {
            showToast("复制失败: \(error.localizedDescription)", isWarning: true)
        }
    }

    public func copyOTP(_ entry: EntrySummary) async {
        autoLock.recordActivity()
        do {
            let sec = try await core.getEntrySecret(uuid: entry.uuid)
            guard let code = sec.totp?.value else {
                showToast("该条目未配置 TOTP", isWarning: true)
                return
            }
            ConcealedPasteboard.shared.copySecret(code, clearAfterSeconds: 30)
            showToast("已隐匿复制验证码 \(code)")
        } catch {
            showToast("复制验证码失败: \(error.localizedDescription)", isWarning: true)
        }
    }

    public func copyPublicKey(_ entry: EntrySummary) async {
        autoLock.recordActivity()
        do {
            let info = try await core.getPublicKey(uuid: entry.uuid)
            ConcealedPasteboard.shared.copyPublic(info.authorized)
            showToast("已复制公钥 \(entry.title)")
        } catch {
            showToast("复制公钥失败: \(error.localizedDescription)", isWarning: true)
        }
    }

    // MARK: - SSH & CLI Authorization Callbacks

    private func handleSSHAuthRequest(_ req: SSHAuthRequest) async -> AuthCallbackResponse {
        // Cancel any stale pending request defensively.
        if let prev = sshAuthContinuation {
            prev.resume(returning: AuthCallbackResponse(approved: false))
            sshAuthContinuation = nil
        }

        return await withCheckedContinuation { cont in
            self.sshAuthPreviousAppPID = Self.previousExternalAppPID(
                frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                selfPID: ProcessInfo.processInfo.processIdentifier
            )
            self.sshAuthContinuation = cont
            self.activeSSHAuth = req
            TVLog.info("AppModel", "SSH authorization sheet requested locked=\(req.vaultLocked)")
            self.sshAuthController?.show()
            if self.bioStore.isConfigured {
                Task { @MainActor in
                    await self.approveActiveSSHAuthWithTouchID()
                }
            }
        }
    }

    public func approveActiveSSHAuthWithTouchID() async {
        guard let req = activeSSHAuth, sshAuthContinuation != nil else { return }
        if !isUnlocked {
            do {
                let pw = try await bioStore.unlockMasterPassword(
                    reason: "允许 \(req.callerCommand.isEmpty ? "ssh" : req.callerCommand) 使用 SSH 密钥「\(req.keyTitle)」"
                )
                let resp = AuthCallbackResponse(
                    approved: true,
                    vaultPath: vaultPath,
                    masterPassword: pw,
                    keyFilePath: keyFilePath
                )
                activeMasterPassword = pw
                finishSSHAuth(resp)
            } catch {
                // Keep sheet open so user can retry or deny or enter master password.
                unlockError = "Touch ID 未通过，可重试或取消"
            }
            return
        }
        // Unlocked but policy requires confirmation: run biometric check directly.
        if bioStore.isBiometryAvailable() {
            do {
                try await bioStore.evaluateBiometricsOnly(
                    reason: "确认允许使用 SSH 密钥「\(req.keyTitle)」"
                )
                finishSSHAuth(AuthCallbackResponse(approved: true))
            } catch {
                unlockError = "Touch ID 未通过，请点击授权或取消"
            }
        } else {
            finishSSHAuth(AuthCallbackResponse(approved: true))
        }
    }

    public func approveActiveSSHAuthManually(masterPassword: String? = nil) {
        if !isUnlocked, let pw = masterPassword, !pw.isEmpty {
            activeMasterPassword = pw
            finishSSHAuth(AuthCallbackResponse(
                approved: true,
                vaultPath: vaultPath,
                masterPassword: pw,
                keyFilePath: keyFilePath
            ))
            return
        }
        finishSSHAuth(AuthCallbackResponse(approved: true))
    }

    public func denyActiveSSHAuth() {
        finishSSHAuth(AuthCallbackResponse(approved: false))
    }

    private func finishSSHAuth(_ resp: AuthCallbackResponse) {
        let prevPID = sshAuthPreviousAppPID
        sshAuthPreviousAppPID = 0
        unlockError = nil
        activeSSHAuth = nil
        sshAuthController?.hide()
        if prevPID > 0 {
            reactivateApp(pid: prevPID)
        }
        if let cont = sshAuthContinuation {
            sshAuthContinuation = nil
            cont.resume(returning: resp)
        }
    }

    private func handleCLIAuthRequest(_ req: CLIAuthRequest) async -> AuthCallbackResponse {
        // Cancel any stale pending request defensively.
        if let prev = cliAuthContinuation {
            cliAuthTimeoutTask?.cancel()
            cliAuthTimeoutTask = nil
            prev.resume(returning: AuthCallbackResponse(approved: false))
            cliAuthContinuation = nil
        }

        return await withCheckedContinuation { cont in
            self.cliAuthPreviousAppPID = Self.previousExternalAppPID(
                frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                selfPID: ProcessInfo.processInfo.processIdentifier
            )
            self.cliAuthContinuation = cont
            self.activeCLIAuth = req
            TVLog.info("AppModel", "CLI authorization sheet requested cmd=\(req.command) locked=\(req.vaultLocked) hasTTY=\(req.hasTTY)")
            self.cliAuthController?.show()
            self.cliAuthTimeoutTask?.cancel()
            self.cliAuthTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 59_000_000_000)
                guard !Task.isCancelled, let self, self.cliAuthContinuation != nil else { return }
                TVLog.info("AppModel", "CLI authorization sheet timed out; auto-dismissing")
                self.denyActiveCLIAuth()
            }
            if self.bioStore.isConfigured {
                Task { @MainActor in
                    await self.approveActiveCLIAuthWithTouchID()
                }
            }
        }
    }

    public func approveActiveCLIAuthWithTouchID() async {
        guard let req = activeCLIAuth, cliAuthContinuation != nil else { return }
        let actionLabel = req.actionSummary.isEmpty ? "tv \(req.command)" : req.actionSummary
        if !isUnlocked {
            do {
                let pw = try await bioStore.unlockMasterPassword(
                    reason: "允许 tv CLI 执行「\(actionLabel)」"
                )
                guard cliAuthContinuation != nil else { return }
                let resp = AuthCallbackResponse(
                    approved: true,
                    vaultPath: vaultPath,
                    masterPassword: pw,
                    keyFilePath: keyFilePath
                )
                activeMasterPassword = pw
                finishCLIAuth(resp)
            } catch {
                if cliAuthContinuation != nil {
                    unlockError = "Touch ID 未通过，可重试或取消"
                }
            }
            return
        }
        if bioStore.isBiometryAvailable() {
            do {
                try await bioStore.evaluateBiometricsOnly(
                    reason: "确认允许 tv CLI 执行「\(actionLabel)」"
                )
                guard cliAuthContinuation != nil else { return }
                finishCLIAuth(AuthCallbackResponse(approved: true))
            } catch {
                if cliAuthContinuation != nil {
                    unlockError = "Touch ID 未通过，请点击授权或取消"
                }
            }
        } else {
            finishCLIAuth(AuthCallbackResponse(approved: true))
        }
    }

    public func approveActiveCLIAuthManually(masterPassword: String? = nil) {
        guard activeCLIAuth != nil, cliAuthContinuation != nil else { return }
        if !isUnlocked {
            guard let pw = masterPassword, !pw.isEmpty else {
                unlockError = "请输入主密码以解锁并授权"
                return
            }
            activeMasterPassword = pw
            finishCLIAuth(AuthCallbackResponse(
                approved: true,
                vaultPath: vaultPath,
                masterPassword: pw,
                keyFilePath: keyFilePath
            ))
            return
        }
        finishCLIAuth(AuthCallbackResponse(approved: true))
    }

    public func denyActiveCLIAuth() {
        finishCLIAuth(AuthCallbackResponse(approved: false))
    }

    private func finishCLIAuth(_ resp: AuthCallbackResponse) {
        cliAuthTimeoutTask?.cancel()
        cliAuthTimeoutTask = nil
        let prevPID = cliAuthPreviousAppPID
        cliAuthPreviousAppPID = 0
        unlockError = nil
        activeCLIAuth = nil
        cliAuthController?.hide()
        if prevPID > 0 {
            reactivateApp(pid: prevPID)
        }
        if let cont = cliAuthContinuation {
            cliAuthContinuation = nil
            cont.resume(returning: resp)
        }
    }

    public func shutdown() {
        promptWatcher.stop()
        hotKey.unregister()
        coordinator.stopMonitoring()
        tickTimer?.invalidate()
        core.stop()
    }
}
