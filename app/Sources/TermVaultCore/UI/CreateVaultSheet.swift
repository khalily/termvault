import AppKit
import SwiftUI
import UniformTypeIdentifiers

public enum CreateVaultValidator {
    public static func validate(
        path: String,
        password: String,
        confirmPassword: String,
        fileExists: Bool
    ) -> String? {
        let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPath.isEmpty else {
            return "请选择密码库保存位置"
        }
        guard URL(fileURLWithPath: cleanPath).pathExtension.lowercased() == "kdbx" else {
            return "文件名必须以 .kdbx 结尾"
        }
        guard !fileExists else {
            return "目标文件已存在，请选择其他位置以免覆盖已有密码库"
        }
        guard !password.isEmpty else {
            return "请输入主密码"
        }
        guard password == confirmPassword else {
            return "两次输入的主密码不一致"
        }
        return nil
    }
}

public struct CreateVaultSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var savePath: String = ICloudVaultCoordinator.resolveCreateDefaultVaultPath()
    @State private var databaseName: String = "TermVault"
    @State private var password: String = ""
    @State private var confirmPassword: String = ""
    @State private var keyFilePath: String = ""
    @State private var enableTouchID: Bool = true
    @State private var errorMessage: String?

    private let onCreated: (() -> Void)?

    public init(model: AppModel, onCreated: (() -> Void)? = nil) {
        self.model = model
        self.onCreated = onCreated
    }

    private var fileAlreadyExists: Bool {
        let clean = savePath.trimmingCharacters(in: .whitespacesAndNewlines)
        return !clean.isEmpty && FileManager.default.fileExists(atPath: clean)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("新建 KeePassXC 密码库 (.kdbx)")
                    .font(.headline)
                Text("将创建与 KeePassXC 100% 兼容的 KDBX 4.0 文件，包含标准 Root 分组与回收站。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Form {
                Section("保存位置") {
                    HStack(alignment: .center) {
                        Text(savePath)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer()
                        Button("选择保存位置…") {
                            pickSavePath()
                        }
                        .accessibilityIdentifier("create-vault-choose-path")
                    }
                    if fileAlreadyExists {
                        Text("该路径已存在文件，请更换保存位置或返回选择打开已有密码库。")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    AXFormTextField(
                        "数据库名称",
                        text: $databaseName,
                        accessibilityIdentifier: "create-vault-db-name"
                    )
                }

                Section("主密码与密钥文件") {
                    SecureField("主密码", text: $password)
                        .accessibilityIdentifier("create-vault-password")
                    SecureField("确认主密码", text: $confirmPassword)
                        .accessibilityIdentifier("create-vault-confirm-password")

                    HStack {
                        if keyFilePath.isEmpty {
                            Text("未附加密钥文件（可选）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("密钥文件：\(URL(fileURLWithPath: keyFilePath).lastPathComponent)")
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Button("选择 .keyx…") {
                            pickKeyFile()
                        }
                        if !keyFilePath.isEmpty {
                            Button("清除") {
                                keyFilePath = ""
                            }
                            .buttonStyle(.link)
                        }
                    }

                    Toggle("启用 Touch ID 快速解锁（仅限本机）", isOn: $enableTouchID)
                        .accessibilityIdentifier("create-vault-enable-touchid")
                }
            }
            .formStyle(.grouped)

            if let err = errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("create-vault-error")
            }

            HStack {
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button {
                    submit()
                } label: {
                    if model.isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("创建并解锁")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(model.isBusy)
                .accessibilityIdentifier("create-vault-submit")
            }
        }
        .padding(18)
        .frame(width: 520)
        .accessibilityIdentifier("create-vault-sheet")
    }

    private func pickSavePath() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "kdbx") ?? .data]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let currentURL = URL(fileURLWithPath: savePath)
        panel.directoryURL = currentURL.deletingLastPathComponent()
        panel.nameFieldStringValue = currentURL.lastPathComponent.isEmpty ? "terminal.kdbx" : currentURL.lastPathComponent
        if panel.runModal() == .OK, let url = panel.url {
            let finalURL = url.pathExtension.lowercased() == "kdbx" ? url : url.appendingPathExtension("kdbx")
            savePath = finalURL.path
            errorMessage = nil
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
            keyFilePath = url.path
        }
    }

    private func submit() {
        guard !model.isBusy else { return }
        if let validationError = CreateVaultValidator.validate(
            path: savePath,
            password: password,
            confirmPassword: confirmPassword,
            fileExists: fileAlreadyExists
        ) {
            errorMessage = validationError
            return
        }
        errorMessage = nil
        let targetPath = savePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let dbName = databaseName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalDBName = dbName.isEmpty ? "TermVault" : dbName
        let chosenKeyFile = keyFilePath
        let chosenPassword = password
        let chosenTouchID = enableTouchID
        Task {
            let ok = await model.createVault(
                at: targetPath,
                password: chosenPassword,
                keyFilePath: chosenKeyFile,
                databaseName: finalDBName,
                enableTouchID: chosenTouchID
            )
            if ok {
                password = ""
                confirmPassword = ""
                dismiss()
                if let onCreated {
                    DispatchQueue.main.async {
                        onCreated()
                    }
                }
            } else {
                errorMessage = model.unlockError ?? "创建密码库失败"
            }
        }
    }
}
