import AppKit
import Carbon
import SwiftUI

public struct SettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var accessibilityTrusted: Bool = TerminalAccessibilityReader.isTrusted()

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

                    Picker("自动锁定超时", selection: Binding(
                        get: { model.autoLockMinutes },
                        set: { model.updateAutoLockMinutes($0) }
                    )) {
                        Text("5 分钟").tag(5)
                        Text("15 分钟").tag(15)
                        Text("30 分钟").tag(30)
                        Text("60 分钟").tag(60)
                        Text("永不（仅锁屏/休眠）").tag(0)
                    }
                }

                Section("Quick Access 快捷键") {
                    HStack {
                        Text("当前热键：\(model.quickAccessCombo.displayString)")
                            .font(.system(.body, design: .monospaced))
                        Spacer()
                        Menu("更换预设") {
                            Button("⌥⌘\\（默认）") {
                                model.updateQuickAccessHotKey(.defaultQuickAccess)
                            }
                            Button("⌥⌘Space") {
                                model.updateQuickAccessHotKey(HotKeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey | optionKey)))
                            }
                            Button("⌥⌘K") {
                                model.updateQuickAccessHotKey(HotKeyCombo(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(cmdKey | optionKey)))
                            }
                            Button("⌃⌥P") {
                                model.updateQuickAccessHotKey(HotKeyCombo(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(controlKey | optionKey)))
                            }
                        }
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
                    Picker("签名授权策略", selection: Binding(
                        get: { model.sshPolicy },
                        set: { model.updateSSHPolicy($0) }
                    )) {
                        Text("解锁会话内免重复确认").tag("session")
                        Text("每次签名都弹出 Touch ID 确认").tag("always")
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
        .onAppear {
            accessibilityTrusted = TerminalAccessibilityReader.isTrusted()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessibilityTrusted = TerminalAccessibilityReader.isTrusted()
        }
    }
}
