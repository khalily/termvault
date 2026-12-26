import AppKit
import SwiftUI
import UniformTypeIdentifiers

public struct UnlockView: View {
    @ObservedObject var model: AppModel
    @State private var password = ""
    @State private var enableTouchID = true
    @State private var showCreateVaultSheet = false
    @FocusState private var fieldFocused: Bool

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 22) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color.accentColor.opacity(0.28), Color.purple.opacity(0.18)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 78, height: 78)
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }

            VStack(spacing: 6) {
                Text("TermVault")
                    .font(.system(size: 26, weight: .bold))
                Text(URL(fileURLWithPath: model.vaultPath).lastPathComponent + " · 终端密码与 SSH 私钥")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }

            if !FileManager.default.fileExists(atPath: model.vaultPath) {
                VStack(spacing: 10) {
                    Label("未找到密码库文件", systemImage: "icloud.slash")
                        .foregroundStyle(.orange)
                    Text(model.vaultPath)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("新建密码库…") {
                            showCreateVaultSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("unlock-create-vault")

                        Button("选择已有 .kdbx 文件…") {
                            pickVaultFile()
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("unlock-pick-vault")
                    }
                }
                .padding()
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            } else {
                VStack(spacing: 12) {
                    if model.touchIDConfigured {
                        Button {
                            Task { _ = await model.unlockWithTouchID() }
                        } label: {
                            Label("使用 Touch ID 解锁", systemImage: "touchid")
                                .font(.system(size: 14, weight: .semibold))
                                .frame(width: 260, height: 34)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(model.isBusy)

                        Text("或输入主密码")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    SecureField("主密码", text: $password)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 280)
                        .focused($fieldFocused)
                        .onSubmit {
                            Task {
                                if await model.unlockWithPassword(password, enableTouchID: enableTouchID && !model.touchIDConfigured) {
                                    password = ""
                                }
                            }
                        }

                    if !model.touchIDConfigured {
                        Toggle("启用 Touch ID 快速解锁（重启后依然有效）", isOn: $enableTouchID)
                            .font(.system(size: 12))
                            .toggleStyle(.checkbox)
                    }

                    HStack(spacing: 12) {
                        Button("选择密钥文件 (.keyx)") {
                            pickKeyFile()
                        }
                        .buttonStyle(.link)
                        .font(.caption)

                        if !model.keyFilePath.isEmpty {
                            Button("清除") { model.updateKeyFilePath("") }
                                .buttonStyle(.link)
                                .font(.caption)
                        }
                    }

                    if !model.keyFilePath.isEmpty {
                        Text("已附加: \(URL(fileURLWithPath: model.keyFilePath).lastPathComponent)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    if model.touchIDConfigured {
                        Button {
                            Task {
                                if await model.unlockWithPassword(password, enableTouchID: false) {
                                    password = ""
                                }
                            }
                        } label: {
                            if model.isBusy {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("解锁密码库")
                                    .frame(width: 140)
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.isBusy || password.isEmpty)
                    } else {
                        Button {
                            Task {
                                if await model.unlockWithPassword(password, enableTouchID: enableTouchID) {
                                    password = ""
                                }
                            }
                        } label: {
                            if model.isBusy {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("解锁密码库")
                                    .frame(width: 140)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isBusy || password.isEmpty)
                    }

                    if let err = model.unlockError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 320)
                    }

                    HStack(spacing: 16) {
                        Button("切换密码库…") {
                            pickVaultFile()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                        Button("新建密码库…") {
                            showCreateVaultSheet = true
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                    .padding(.top, 4)
                }
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showCreateVaultSheet) {
            CreateVaultSheet(model: model)
        }
        .onAppear {
            fieldFocused = !model.touchIDConfigured
        }
    }

    private func pickVaultFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "kdbx") ?? .data]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            Task { await model.switchVault(to: url.path) }
        }
    }

    private func pickKeyFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [
            UTType(filenameExtension: "keyx") ?? .data,
            UTType(filenameExtension: "key") ?? .data
        ]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            model.updateKeyFilePath(url.path)
        }
    }
}
