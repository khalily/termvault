import AppKit
import SwiftUI

public extension Notification.Name {
    static let termVaultNewPassword = Notification.Name("\(TermVaultIdentifiers.defaultBundleID).command.newPassword")
    static let termVaultNewSSHKey = Notification.Name("\(TermVaultIdentifiers.defaultBundleID).command.newSSHKey")
    static let termVaultFocusSearch = Notification.Name("\(TermVaultIdentifiers.defaultBundleID).command.focusSearch")
    static let termVaultOpenSettings = Notification.Name("\(TermVaultIdentifiers.defaultBundleID).command.openSettings")
    static let termVaultLockVault = Notification.Name("\(TermVaultIdentifiers.defaultBundleID).command.lockVault")
}

public struct MainVaultView: View {
    @ObservedObject var model: AppModel
    @State private var showNewPasswordSheet = false
    @State private var showNewSSHSheet = false
    @State private var showSettingsSheet = false
    @State private var isEditing = false
    @State private var searchFocusRequestID = 0
    @State private var shortcutMonitor: Any?

    public static func passwordRevealAccessibilityLabel(revealed: Bool) -> String {
        revealed ? "隐藏密码" : "显示密码"
    }

    public init(model: AppModel) {
        self.model = model
    }

    private var isAnySheetOpen: Bool {
        showNewPasswordSheet || showNewSSHSheet || showSettingsSheet || isEditing
    }

    private var canDispatchMainShortcuts: Bool {
        model.isUnlocked && !isAnySheetOpen && !model.isQuickAccessVisible && model.activeSSHAuth == nil
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            if model.isUnlocked {
                NavigationSplitView {
                    sidebar
                        .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 250)
                } content: {
                    entryListColumn
                        .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 360)
                } detail: {
                    detailColumn
                }
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        AXSearchField(
                            text: $model.searchText,
                            prompt: "搜索标题、用户名、主机…",
                            focusRequestID: searchFocusRequestID
                        )
                        .frame(width: 220)
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            Task { await model.toggleQuickAccessHUD() }
                        } label: {
                            Label("快速面板", systemImage: "bolt.fill")
                        }
                        .help("呼出 Quick Access HUD (\(model.quickAccessCombo.displayString))")

                        Menu {
                            Button {
                                showNewPasswordSheet = true
                            } label: {
                                Label("新建终端密码 / TOTP", systemImage: "terminal.fill")
                            }
                            Button {
                                showNewSSHSheet = true
                            } label: {
                                Label("导入 / 生成 SSH 密钥", systemImage: "key.horizontal.fill")
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "plus")
                                    .accessibilityHidden(true)
                                Text("新建")
                            }
                        }
                        .accessibilityLabel("新建")
                        .accessibilityIdentifier("toolbar-new-menu")
                        .accessibilityAction(named: "新建终端密码 / TOTP") {
                            showNewPasswordSheet = true
                        }
                        .accessibilityAction(named: "导入 / 生成 SSH 密钥") {
                            showNewSSHSheet = true
                        }

                        Button {
                            showSettingsSheet = true
                        } label: {
                            Label("设置", systemImage: "gearshape")
                        }

                        Button {
                            Task { await model.lockVault() }
                        } label: {
                            Label("锁定", systemImage: "lock.fill")
                        }
                    }
                }
            } else {
                UnlockView(model: model)
            }

            if let toast = model.toast {
                HStack(spacing: 8) {
                    Image(systemName: toast.isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(toast.isWarning ? .orange : .green)
                    Text(toast.text)
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThickMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.2), radius: 10, y: 4)
                .padding(.bottom, 18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.toast)
        .sheet(isPresented: $showNewPasswordSheet) {
            PasswordEditorSheet(model: model, existing: nil)
        }
        .sheet(isPresented: $showNewSSHSheet) {
            SSHKeyEditorSheet(model: model, existing: nil)
        }
        .sheet(isPresented: $showSettingsSheet) {
            SettingsView(model: model)
                .frame(width: 560, height: 500)
        }
        .sheet(isPresented: $isEditing) {
            if let sec = model.selectedSecret {
                if sec.kind == "ssh_key" {
                    SSHKeyEditorSheet(model: model, existing: sec)
                } else {
                    PasswordEditorSheet(model: model, existing: sec)
                }
            }
        }
        .frame(minWidth: 880, minHeight: 560)
        .background(WindowBackgroundOrderer(enabled: model.e2eConfig.noActivate))
        .onAppear {
            model.isMainWindowVisible = true
            model.isMainSheetOpen = isAnySheetOpen
            installShortcutMonitor()
        }
        .onDisappear {
            model.isMainWindowVisible = false
            model.isMainSheetOpen = false
            removeShortcutMonitor()
        }
        .onChange(of: isAnySheetOpen) { _, open in
            model.isMainSheetOpen = open
        }
        .onReceive(NotificationCenter.default.publisher(for: .termVaultNewPassword)) { _ in
            guard canDispatchMainShortcuts else { return }
            showNewPasswordSheet = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .termVaultNewSSHKey)) { _ in
            guard canDispatchMainShortcuts else { return }
            showNewSSHSheet = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .termVaultFocusSearch)) { _ in
            guard canDispatchMainShortcuts else { return }
            searchFocusRequestID &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .termVaultOpenSettings)) { _ in
            guard canDispatchMainShortcuts else { return }
            showSettingsSheet = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .termVaultLockVault)) { _ in
            guard canDispatchMainShortcuts else { return }
            Task { await model.lockVault() }
        }
    }

    private func installShortcutMonitor() {
        removeShortcutMonitor()
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard canDispatchMainShortcuts else { return event }
            if let win = event.window, (win.sheetParent != nil || win.level != .normal) {
                return event
            }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            guard let ch = event.charactersIgnoringModifiers?.lowercased() else { return event }
            if ch == "n" && flags == [.command] {
                showNewPasswordSheet = true
                return nil
            }
            if ch == "n" && flags == [.command, .shift] {
                showNewSSHSheet = true
                return nil
            }
            if ch == "f" && flags == [.command] {
                searchFocusRequestID &+= 1
                return nil
            }
            if ch == "," && flags == [.command] {
                showSettingsSheet = true
                return nil
            }
            if ch == "l" && flags == [.command] {
                Task { await model.lockVault() }
                return nil
            }
            return event
        }
    }

    private func removeShortcutMonitor() {
        if let m = shortcutMonitor {
            NSEvent.removeMonitor(m)
            shortcutMonitor = nil
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: $model.selectedSection) {
                Section("密码库") {
                    ForEach(SidebarSection.allCases) { section in
                        Label(section.rawValue, systemImage: section.systemImage)
                            .tag(section)
                    }
                }
            }
            .listStyle(.sidebar)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                syncStatusRow
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.purple)
                        .frame(width: 7, height: 7)
                    Text("SSH Agent · \(model.status?.managedKeys?.count ?? 0) 把密钥")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let rem = model.lockRemainingSeconds {
                    Text("自动锁定: \(rem / 60)m \(rem % 60)s")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }

    @ViewBuilder
    private var syncStatusRow: some View {
        switch model.syncState {
        case .idle:
            Label("iCloud 就绪", systemImage: "icloud")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .synced:
            Label("iCloud 已同步", systemImage: "icloud.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .missingVault:
            Label("未找到 Vault 文件", systemImage: "icloud.slash")
                .font(.caption)
                .foregroundStyle(.orange)
        case let .conflictDetected(count):
            Label("检测到 \(count) 个冲突副本", systemImage: "exclamationmark.icloud.fill")
                .font(.caption)
                .foregroundStyle(.red)
        case let .error(msg):
            Label("同步异常: \(msg)", systemImage: "icloud.slash")
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(1)
        }
    }

    private var entryListColumn: some View {
        VStack(spacing: 0) {
            if !model.conflictURLs.isEmpty {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("发现 iCloud 冲突版本")
                        .font(.caption)
                    Spacer()
                    if let first = model.conflictURLs.first {
                        Button("无损合并") {
                            Task { await model.mergeConflict(first) }
                        }
                        .controlSize(.small)
                    }
                }
                .padding(8)
                .background(Color.orange.opacity(0.12))
            }

            List(selection: Binding(
                get: { model.selectedEntryID },
                set: { newID in
                    if let id = newID {
                        Task { await model.loadSelectedDetail(uuid: id) }
                    }
                }
            )) {
                ForEach(model.filteredEntries) { entry in
                    entryRow(entry)
                        .tag(entry.uuid)
                }
            }
        }
    }

    private func entryRow(_ entry: EntrySummary) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(entry.isSSHKey ? Color.purple.opacity(0.16) : Color.accentColor.opacity(0.16))
                    .frame(width: 28, height: 28)
                Image(systemName: entry.isSSHKey ? "key.horizontal.fill" : "terminal.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(entry.isSSHKey ? .purple : .accentColor)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(entry.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    if entry.favorite {
                        Image(systemName: "star.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.yellow)
                    }
                }
                Text(entry.isSSHKey ? (entry.sshAttachment ?? "SSH 密钥") : (entry.username.isEmpty ? entry.url : entry.username))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if entry.hasTOTP {
                Text("TOTP")
                    .font(.system(size: 9, weight: .bold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var detailColumn: some View {
        if let sec = model.selectedSecret {
            EntryDetailView(
                model: model,
                secret: sec,
                publicKey: model.selectedPublicKey,
                onEdit: { isEditing = true }
            )
            .id(sec.uuid)
        } else {
            ContentUnavailableView(
                "选择一个条目",
                systemImage: "key.viewfinder",
                description: Text("或按 \(model.quickAccessCombo.displayString) 呼出 Ghostty 悬浮快速面板")
            )
        }
    }
}

private struct EntryDetailView: View {
    @ObservedObject var model: AppModel
    let secret: EntrySecret
    let publicKey: PublicKeyInfo?
    let onEdit: () -> Void
    @State private var revealPassword = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header

                if secret.kind == "ssh_key" {
                    sshSection
                } else {
                    passwordSection
                }

                if !secret.notes.isEmpty {
                    groupCard("备注") {
                        Text(secret.notes)
                            .font(.system(size: 13))
                            .textSelection(.enabled)
                    }
                }

                if secret.historyCount > 0 {
                    Text("KDBX 历史版本数：\(secret.historyCount)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(24)
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(secret.kind == "ssh_key" ? Color.purple.opacity(0.18) : Color.accentColor.opacity(0.18))
                    .frame(width: 48, height: 48)
                Image(systemName: secret.kind == "ssh_key" ? "key.horizontal.fill" : "terminal.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(secret.kind == "ssh_key" ? .purple : .accentColor)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(secret.title)
                    .font(.system(size: 20, weight: .bold))
                if !secret.url.isEmpty {
                    Text(secret.url)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            Spacer()
            if secret.inRecycleBin {
                Button("恢复") {
                    Task { await model.restoreEntry(uuid: secret.uuid) }
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button("编辑", action: onEdit)
                    .buttonStyle(.bordered)
                Button(role: .destructive) {
                    Task { await model.deleteEntry(uuid: secret.uuid) }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("删除条目")
                .help("移入回收站")
            }
        }
    }

    private var passwordSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            groupCard("登录凭据") {
                if !secret.username.isEmpty {
                    copyRow("用户名", secret.username, concealed: false)
                }
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("密码")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(revealPassword ? secret.password : String(repeating: "•", count: max(8, min(20, secret.password.count))))
                            .font(.system(size: 14, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button {
                        revealPassword.toggle()
                    } label: {
                        Image(systemName: revealPassword ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(MainVaultView.passwordRevealAccessibilityLabel(revealed: revealPassword))
                    .help(MainVaultView.passwordRevealAccessibilityLabel(revealed: revealPassword))
                    Button("隐匿复制") {
                        ConcealedPasteboard.shared.copySecret(secret.password, clearAfterSeconds: 30)
                        model.showToast("已隐匿复制密码（30s 自动清空）")
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let totp = secret.totp {
                groupCard("动态验证码 (TOTP)") {
                    HStack {
                        Text(formatOTP(totp.value))
                            .font(.system(size: 24, weight: .bold, design: .monospaced))
                        TOTPRingView(remainingSeconds: totp.remainingSeconds, period: totp.period)
                        Spacer()
                        Button("复制 OTP") {
                            ConcealedPasteboard.shared.copySecret(totp.value, clearAfterSeconds: 30)
                            model.showToast("已隐匿复制 OTP \(totp.value)")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }

            groupCard("终端注入序列 (Auto-Type)") {
                Text(secret.autoTypeSequence.isEmpty ? "{PASSWORD}{ENTER}" : secret.autoTypeSequence)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var sshSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            groupCard("SSH 公钥与指纹") {
                if let pk = publicKey {
                    copyRow("SHA256 指纹", pk.fingerprint, concealed: false)
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("公钥 (\(pk.format))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("复制公钥") {
                                ConcealedPasteboard.shared.copyPublic(pk.authorized)
                                model.showToast("已复制 SSH 公钥")
                            }
                            .buttonStyle(.bordered)
                        }
                        Text(pk.authorized)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(3)
                            .textSelection(.enabled)
                    }
                } else {
                    Text("未能解析公钥（请检查附件私钥与口令）")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            groupCard("KeeAgent / SSH Agent 策略") {
                HStack(spacing: 16) {
                    statusChip("附件名", secret.sshAttachment ?? "未知")
                    statusChip("解锁加载", secret.sshAddAtOpen ? "开启" : "关闭")
                    statusChip("锁库移除", secret.sshRemoveAtClose ? "开启" : "关闭")
                    statusChip("每次确认", secret.sshConfirm ? "开启" : "关闭")
                }
            }
        }
    }

    private func groupCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func copyRow(_ label: String, _ value: String, concealed: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.system(size: 13, design: .monospaced))
                    .textSelection(.enabled)
            }
            Spacer()
            Button("复制") {
                if concealed {
                    ConcealedPasteboard.shared.copySecret(value)
                } else {
                    ConcealedPasteboard.shared.copyPublic(value)
                }
                model.showToast("已复制\(label)")
            }
            .buttonStyle(.bordered)
        }
    }

    private func statusChip(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k).font(.caption2).foregroundStyle(.secondary)
            Text(v).font(.caption.weight(.semibold))
        }
    }

    private func formatOTP(_ v: String) -> String {
        guard v.count == 6 else { return v }
        return "\(v.prefix(3)) \(v.suffix(3))"
    }
}
