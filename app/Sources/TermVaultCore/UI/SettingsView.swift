import AppKit
import Carbon
import SwiftUI
import UniformTypeIdentifiers

public struct SettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var accessibilityTrusted: Bool = TerminalAccessibilityReader.isTrusted()
    @State private var showCreateVaultSheet = false

    public static let autoLockOptions: [AXPopUpOption<Int>] = [
        AXPopUpOption(title: "5 分钟", value: 5),
        AXPopUpOption(title: "15 分钟", value: 15),
        AXPopUpOption(title: "30 分钟", value: 30),
        AXPopUpOption(title: "60 分钟", value: 60),
        AXPopUpOption(title: "永不（仅锁屏/休眠）", value: 0)
    ]

    public static let quickAccessPresets: [(label: String, combo: HotKeyCombo)] = [
        ("⌥⌘\\（默认）", .defaultQuickAccess),
        ("⌥⌘Space", HotKeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey | optionKey))),
        ("⌥⌘K", HotKeyCombo(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(cmdKey | optionKey))),
        ("⌃⌥P", HotKeyCombo(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(controlKey | optionKey)))
    ]

    public static let sshPolicyOptions: [AXPopUpOption<String>] = [
        AXPopUpOption(title: "每次签名都弹出 Touch ID 确认", value: "always"),
        AXPopUpOption(title: "解锁会话内免重复确认", value: "session")
    ]

    public static let cliPolicyOptions: [AXPopUpOption<String>] = [
        AXPopUpOption(title: "每次敏感命令都弹出 Touch ID 确认（推荐）", value: "always"),
        AXPopUpOption(title: "同终端会话 5 分钟内免重复确认", value: "tty_session"),
        AXPopUpOption(title: "关闭 CLI 访问（移除 cli.sock）", value: "disabled")
    ]

    private var quickAccessPresetOptions: [AXPopUpOption<HotKeyCombo>] {
        var items = Self.quickAccessPresets.map { AXPopUpOption(title: $0.label, value: $0.combo) }
        if !items.contains(where: { $0.value == model.quickAccessCombo }) {
            items.append(AXPopUpOption(title: "自定义（\(model.quickAccessCombo.displayString)）", value: model.quickAccessCombo))
        }
        return items
    }

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("安全与 Touch ID") {
                    HStack {
                        Text("当前解锁层级")
                        Spacer()
                        Text(model.touchIDTier.rawValue)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        if model.touchIDConfigured {
                            Button("重置并清除 Touch ID 缓存", role: .destructive) {
                                model.disableTouchID()
                            }
                        } else {
                            Button("为当前已解锁库启用 Touch ID") {
                                model.enableTouchIDForCurrentSession()
                            }
                            .disabled(!model.isUnlocked)
                        }
                    }

                    LabeledContent("自动锁定超时") {
                        AXPopUpButton(
                            "自动锁定超时",
                            options: Self.autoLockOptions,
                            selection: Binding(
                                get: { model.autoLockMinutes },
                                set: { model.updateAutoLockMinutes($0) }
                            ),
                            accessibilityIdentifier: "settings-auto-lock"
                        )
                    }
                }

                Section("Quick Access 快捷键") {
                    HStack {
                        Text("当前热键：\(model.quickAccessCombo.displayString)")
                            .font(.system(.body, design: .monospaced))
                        Spacer()
                        AXPopUpButton(
                            "更换预设",
                            options: quickAccessPresetOptions,
                            selection: Binding(
                                get: { model.quickAccessCombo },
                                set: { model.updateQuickAccessHotKey($0) }
                            ),
                            accessibilityIdentifier: "settings-hotkey-preset"
                        )
                        .frame(width: 170)
                    }
                    Toggle("检测到 Ghostty 密码输入（kinit / sudo / 跳板机）时自动弹出", isOn: Binding(
                        get: { model.autoPopOnPasswordPrompt },
                        set: { model.updateAutoPopOnPasswordPrompt($0) }
                    ))
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("远程终端内容识别（辅助功能）")
                            Text("授权后可在非 tmux 的 SSH 会话中自动识别 kinit / sudo / OTP 等远程密码框")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(accessibilityTrusted ? "已授权" : "未授权")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(accessibilityTrusted ? .green : .orange)
                        if !accessibilityTrusted {
                            Button("前往授权") {
                                TerminalAccessibilityReader.requestPermissionPrompt()
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }
                    }
                    Toggle("在 Dock 栏显示图标", isOn: Binding(
                        get: { model.showDockIcon },
                        set: { model.updateShowDockIcon($0) }
                    ))
                }

                Section("SSH Agent") {
                    LabeledContent("签名授权策略") {
                        AXPopUpButton(
                            "签名授权策略",
                            options: Self.sshPolicyOptions,
                            selection: Binding(
                                get: { model.sshPolicy },
                                set: { model.updateSSHPolicy($0) }
                            ),
                            accessibilityIdentifier: "settings-ssh-policy"
                        )
                    }
                    if model.sshPolicy == "session" {
                        Text("风险提示：当前策略在密码库解锁期间允许同用户本地进程直接请求受管 SSH 密钥签名而不再逐次弹 Touch ID（仅单条密钥单独勾选确认时仍弹窗）。建议保持「每次签名都弹出 Touch ID 确认」。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    HStack {
                        Text("Socket")
                        Spacer()
                        Text(model.status?.sshSocketPath ?? "~/Library/Application Support/TermVault/ssh-agent.sock")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                Section("tv CLI 访问控制") {
                    LabeledContent("敏感命令授权策略") {
                        AXPopUpButton(
                            "敏感命令授权策略",
                            options: Self.cliPolicyOptions,
                            selection: Binding(
                                get: { model.cliPolicy },
                                set: { model.updateCLIPolicy($0) }
                            ),
                            accessibilityIdentifier: "settings-cli-policy"
                        )
                    }
                    Text(cliPolicyDescription)
                        .font(.caption)
                        .foregroundStyle(model.cliPolicy == "tty_session" ? .orange : .secondary)
                    if model.cliPolicy == "tty_session" {
                        HStack {
                            Text("活跃临时授权会话：\(model.status?.activeCLISessionCount ?? 0)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("撤销全部临时授权") {
                                model.revokeCLISessions()
                            }
                            .accessibilityIdentifier("settings-cli-revoke")
                        }
                    }
                    HStack {
                        Text("Socket")
                        Spacer()
                        if model.cliPolicy == "disabled" {
                            Text("已关闭（cli.sock 已移除）")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        } else {
                            Text(model.status?.cliSocketPath ?? "~/Library/Application Support/TermVault/cli.sock")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }

                Section("iCloud 同步与快照备份") {
                    HStack {
                        Text(model.vaultPath)
                            .font(.system(size: 10, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("在 Finder 中显示") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: model.vaultPath)])
                        }
                    }
                    HStack {
                        Button("新建密码库…") {
                            showCreateVaultSheet = true
                        }
                        .accessibilityIdentifier("settings-create-vault")
                        Button("切换密码库…") {
                            pickVaultToSwitch()
                        }
                        .accessibilityIdentifier("settings-switch-vault")
                        Spacer()
                    }
                    HStack {
                        Button("立即备份到 iCloud Vault/Backups") {
                            Task { await model.triggerICloudBackup() }
                        }
                        .disabled(!model.isUnlocked)
                        Spacer()
                        Button("打开备份目录") {
                            try? FileManager.default.createDirectory(at: model.coordinator.iCloudBackupDir, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(model.coordinator.iCloudBackupDir)
                        }
                    }
                    if !model.backups.isEmpty {
                        ForEach(model.backups.prefix(5)) { b in
                            HStack {
                                Text(b.url.lastPathComponent)
                                    .font(.system(size: 11, design: .monospaced))
                                Spacer()
                                Text(b.url.path.contains("Mobile Documents") ? "iCloud" : "本地")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text("\(b.sizeBytes) B")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.borderedProminent)
            }
            .padding(12)
        }
        .sheet(isPresented: $showCreateVaultSheet) {
            CreateVaultSheet(model: model) {
                dismiss()
            }
        }
        .onAppear {
            accessibilityTrusted = TerminalAccessibilityReader.isTrusted()
            Task { await model.refreshStatus() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessibilityTrusted = TerminalAccessibilityReader.isTrusted()
        }
    }

    private var cliPolicyDescription: String {
        switch model.cliPolicy {
        case "disabled":
            return "已关闭 cli.sock 监听，任何 CLI 命令（含 tv）均无法连接；仅官方签名 tv 二进制允许在启用后访问敏感命令。"
        case "tty_session":
            return "同一交互终端（TTY + Shell 锚点）授权后 5 分钟内免重复确认（不自动续期，60 秒超过 5 个不同条目强制重验，无 TTY 后台进程始终弹窗；锁库自动清空）。"
        default:
            return "每次执行 list / get / backup 均须弹窗与 Touch ID 确认；非 tv 二进制直连敏感命令一律硬拒绝，且禁止通过 CLI 导出 SSH 私钥口令。"
        }
    }

    private func pickVaultToSwitch() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "kdbx") ?? .data]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                await model.switchVault(to: url.path)
                dismiss()
            }
        }
    }
}
