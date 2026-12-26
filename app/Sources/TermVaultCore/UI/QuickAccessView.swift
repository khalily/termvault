import AppKit
import SwiftUI

public struct QuickAccessView: View {
    @ObservedObject var model: AppModel
    var onClose: () -> Void

    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var masterPasswordInput: String = ""
    @State private var secretPreviews: [String: TOTPCode] = [:]
    @State private var searchFocusRequestID: Int = 0
    @State private var keyMonitor: Any?

    public init(model: AppModel, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
    }

    private var ranked: [EntrySummary] {
        model.rankedEntriesForQuickAccess(query: query)
    }

    public var body: some View {
        ZStack {
            VisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                )

            VStack(spacing: 0) {
                safetyBanner
                Divider().opacity(0.35)

                if model.isUnlocked {
                    searchBar
                    Divider().opacity(0.25)
                    entryList
                    Divider().opacity(0.25)
                    footerShortcuts
                } else {
                    lockedPrompt
                }
            }
        }
        .frame(width: 640, height: 420)
        .onAppear {
            selectedIndex = 0
            query = ""
            searchFocusRequestID &+= 1
            installKeyMonitor()
            refreshTOTPPreviews()
        }
        .onDisappear {
            removeKeyMonitor()
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onChange(of: model.totpTick) { _, _ in
            if model.isQuickAccessVisible && model.isUnlocked {
                refreshTOTPPreviews()
            }
        }
        .onChange(of: model.hudSessionID) { _, _ in
            query = ""
            selectedIndex = 0
            searchFocusRequestID &+= 1
            if model.isUnlocked {
                refreshTOTPPreviews()
            }
        }
        .onChange(of: model.isUnlocked) { _, unlocked in
            if unlocked && model.isQuickAccessVisible {
                query = ""
                selectedIndex = 0
                searchFocusRequestID &+= 1
                refreshTOTPPreviews()
            }
        }
    }

    public struct BannerContent: Equatable, Sendable {
        public let icon: String
        public let title: String
        public let subtitle: String
    }

    private static func appDisplayName(for term: GhosttyTerminalInfo) -> String {
        if term.appBundleID == GhosttyBridge.bundleIdentifier {
            return "Ghostty"
        }
        if TTYInspector.isOrcaBundleID(term.appBundleID) {
            if let first = term.name.components(separatedBy: " · ").first?.trimmingCharacters(in: .whitespaces),
               first.lowercased().hasPrefix("orca") {
                return first
            }
            return "Orca"
        }
        if term.name.contains(" · "),
           let first = term.name.components(separatedBy: " · ").first?.trimmingCharacters(in: .whitespaces),
           !first.isEmpty,
           first.lowercased() != "tmux" {
            return first
        }
        return "终端"
    }

    private static func formattedBannerTitle(appName: String, terminalTitle: String) -> String {
        if terminalTitle == appName || terminalTitle.hasPrefix("\(appName) · ") {
            return terminalTitle
        }
        return "\(appName) · \(terminalTitle)"
    }

    public static func bannerContent(for term: GhosttyTerminalInfo?) -> BannerContent {
        guard let term else {
            return BannerContent(
                icon: "macwindow",
                title: "未捕获到 Ghostty 前台窗口",
                subtitle: "按 ↩ 将隐匿复制到剪贴板（30s 自动清空）"
            )
        }
        let appName = appDisplayName(for: term)
        let canDirectInject = term.supportsDirectInjectionChannel
        switch term.safety {
        case let .safePasswordPrompt(title):
            let subtitle = canDirectInject
                ? "检测到无回显密码框 — 按 ↩ 安全直写注入"
                : "检测到无回显密码框 — 按 ↩ 隐匿复制并切回 \(appName) ⌘V"
            return BannerContent(
                icon: "lock.shield.fill",
                title: formattedBannerTitle(appName: appName, terminalTitle: title),
                subtitle: subtitle
            )
        case let .remoteRawSession(title, cmd):
            let suffix = cmd.isEmpty ? "" : " (\(cmd))"
            let subtitle = canDirectInject
                ? "远端会话 Raw 模式 — 请确认光标位于密码框，↩ 直接注入 · ⌘C 隐匿复制"
                : "远端会话 Raw 模式 — 请确认光标位于密码框，按 ↩ 隐匿复制并切回 \(appName) ⌘V"
            return BannerContent(
                icon: "network",
                title: formattedBannerTitle(appName: appName, terminalTitle: title) + suffix,
                subtitle: subtitle
            )
        case let .plainEchoBlocked(title, cmd):
            return BannerContent(
                icon: "hand.raised.fill",
                title: "已拦截自动输入 · \(formattedBannerTitle(appName: appName, terminalTitle: title)) (\(cmd))",
                subtitle: "当前处于普通命令行明文回显模式，按 ↩ 仅隐匿复制到剪贴板"
            )
        case let .unknown(reason):
            return BannerContent(
                icon: "questionmark.circle.fill",
                title: "终端状态未知 (\(reason))",
                subtitle: "安全起见，按 ↩ 将隐匿复制到剪贴板"
            )
        }
    }

    @ViewBuilder
    private var safetyBanner: some View {
        let content = Self.bannerContent(for: model.lastCapturedTerminal)
        let color: Color = {
            guard let term = model.lastCapturedTerminal else { return .secondary }
            switch term.safety {
            case .safePasswordPrompt: return .green
            case .remoteRawSession: return .orange
            case .plainEchoBlocked: return .red
            case .unknown: return .secondary
            }
        }()
        bannerRow(icon: content.icon, color: color, title: content.title, subtitle: content.subtitle)
    }

    private func bannerRow(icon: String, color: Color, title: String, subtitle: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭快速面板")
            .help("关闭快速面板")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(color.opacity(0.11))
    }

    private func submitSelectedEntry() {
        guard model.isQuickAccessVisible, model.isUnlocked, ranked.indices.contains(selectedIndex) else { return }
        let target = ranked[selectedIndex]
        Task { await model.performQuickAccessPrimaryAction(entry: target) }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
            AXTextField(
                "搜索跳板机、服务器密码或 SSH 密钥…",
                text: $query,
                font: .systemFont(ofSize: 17),
                accessibilityIdentifier: "quick-access-search",
                accessibilityLabel: "搜索跳板机、服务器密码或 SSH 密钥…",
                isBordered: false,
                drawsBackground: false,
                focusRingType: .none,
                focusRequestID: searchFocusRequestID,
                onSubmit: submitSelectedEntry
            )
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var entryList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 3) {
                    if ranked.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 28))
                                .foregroundStyle(.tertiary)
                            Text("未找到匹配的条目")
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 70)
                    } else {
                        ForEach(Array(ranked.enumerated()), id: \.element.id) { idx, entry in
                            quickRow(entry, selected: idx == selectedIndex)
                                .id(entry.id)
                                .onTapGesture(count: 2) {
                                    Task { await model.performQuickAccessPrimaryAction(entry: entry) }
                                }
                                .onTapGesture {
                                    selectedIndex = idx
                                }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .onChange(of: selectedIndex) { _, newIdx in
                if ranked.indices.contains(newIdx) {
                    withAnimation(.easeOut(duration: 0.1)) {
                        proxy.scrollTo(ranked[newIdx].id, anchor: .center)
                    }
                }
            }
        }
    }

    private func quickRow(_ entry: EntrySummary, selected: Bool) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(entry.isSSHKey ? Color.purple.opacity(0.18) : Color.accentColor.opacity(0.18))
                    .frame(width: 34, height: 34)
                Image(systemName: entry.isSSHKey ? "key.horizontal.fill" : "terminal.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(entry.isSSHKey ? .purple : .accentColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.title)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    if entry.favorite {
                        Image(systemName: "star.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.yellow)
                    }
                }
                Text(entry.isSSHKey ? (entry.sshAttachment ?? entry.url) : (entry.username.isEmpty ? entry.url : entry.username))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if entry.hasTOTP {
                if let code = secretPreviews[entry.uuid] {
                    HStack(spacing: 6) {
                        Text(formatOTP(code.value))
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .foregroundStyle(.primary)
                        TOTPRingView(remainingSeconds: code.remainingSeconds, period: code.period)
                    }
                } else {
                    Text("TOTP")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.16), in: Capsule())
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.24) : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private var footerShortcuts: some View {
        HStack(spacing: 14) {
            shortcutBadge("↩", model.lastCapturedTerminal?.willDirectInjectOnPrimaryAction == true ? "安全注入" : "隐匿复制")
            shortcutBadge("⌘C", "复制密码")
            shortcutBadge("⌥⌘C", "复制 OTP")
            shortcutBadge("⌘T", "仅注入 OTP")
            shortcutBadge("⌘⇧C", "复制公钥")
            Spacer()
            shortcutBadge("Esc", "关闭")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color.black.opacity(0.08))
    }

    private func shortcutBadge(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    private var lockedPrompt: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: model.touchIDConfigured ? "touchid" : "lock.fill")
                .font(.system(size: 40))
                .foregroundStyle(Color.accentColor)
            Text(model.touchIDConfigured ? "等待 Touch ID 解锁 terminal.kdbx" : "请输入主密码解锁 terminal.kdbx")
                .font(.system(size: 15, weight: .semibold))
            if model.touchIDConfigured {
                Button("使用 Touch ID 解锁") {
                    Task { _ = await model.unlockWithTouchID() }
                }
                .buttonStyle(.borderedProminent)
            }
            HStack(spacing: 8) {
                SecureField("主密码", text: $masterPasswordInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                    .onSubmit {
                        Task {
                            if await model.unlockWithPassword(masterPasswordInput, enableTouchID: !model.touchIDConfigured) {
                                masterPasswordInput = ""
                            }
                        }
                    }
                Button("解锁") {
                    Task {
                        if await model.unlockWithPassword(masterPasswordInput, enableTouchID: !model.touchIDConfigured) {
                            masterPasswordInput = ""
                        }
                    }
                }
            }
            if let err = model.unlockError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func formatOTP(_ v: String) -> String {
        guard v.count == 6 else { return v }
        return "\(v.prefix(3)) \(v.suffix(3))"
    }

    private func refreshTOTPPreviews() {
        let totpEntries = model.entries.filter { !$0.inRecycleBin && $0.hasTOTP }
        for e in totpEntries.prefix(12) {
            Task {
                if let sec = try? await model.core.getEntrySecret(uuid: e.uuid), let code = sec.totp {
                    secretPreviews[e.uuid] = code
                }
            }
        }
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard model.isQuickAccessVisible else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            switch event.keyCode {
            case 53: // Esc
                onClose()
                return nil
            case 125: // Down
                if !ranked.isEmpty { selectedIndex = min(ranked.count - 1, selectedIndex + 1) }
                return nil
            case 126: // Up
                if !ranked.isEmpty { selectedIndex = max(0, selectedIndex - 1) }
                return nil
            case 36: // Return
                guard model.isUnlocked, ranked.indices.contains(selectedIndex) else { return event }
                let target = ranked[selectedIndex]
                Task { await model.performQuickAccessPrimaryAction(entry: target) }
                return nil
            default:
                break
            }

            guard model.isUnlocked, ranked.indices.contains(selectedIndex) else { return event }
            let target = ranked[selectedIndex]
            if let ch = event.charactersIgnoringModifiers?.lowercased() {
                if ch == "c" && flags == [.command] {
                    Task {
                        await model.copyPassword(target)
                        onClose()
                    }
                    return nil
                }
                if ch == "c" && flags == [.command, .option] {
                    Task {
                        await model.copyOTP(target)
                        onClose()
                    }
                    return nil
                }
                if ch == "c" && flags == [.command, .shift] {
                    Task {
                        await model.copyPublicKey(target)
                        onClose()
                    }
                    return nil
                }
                if ch == "t" && flags == [.command] {
                    Task { await model.performQuickAccessPrimaryAction(entry: target, otpOnly: true) }
                    return nil
                }
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let m = keyMonitor {
            NSEvent.removeMonitor(m)
            keyMonitor = nil
        }
    }
}
