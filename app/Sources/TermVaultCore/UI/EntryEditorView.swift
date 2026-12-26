import AppKit
import SwiftUI

public struct PasswordEditorSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let existing: EntrySecret?

    @State private var title = ""
    @State private var username = ""
    @State private var password = ""
    @State private var url = ""
    @State private var tagsText = ""
    @State private var totpURI = ""
    @State private var autoTypeSeq = "{PASSWORD}{ENTER}"
    @State private var notes = ""
    @State private var favorite = false
    @State private var errorMessage: String?

    public static let autoTypePresets: [(label: String, sequence: String)] = [
        ("仅密码 + 回车", "{PASSWORD}{ENTER}"),
        ("密码 + 6位 OTP + 回车", "{PASSWORD}{TOTP}{ENTER}"),
        ("密码回车 → 等1.5s → OTP回车", "{PASSWORD}{ENTER}{DELAY 1500}{TOTP}{ENTER}")
    ]

    public static func shouldShowCustomAutoTypeOption(for sequence: String) -> Bool {
        !autoTypePresets.contains(where: { $0.sequence == sequence })
    }

    private var autoTypeOptions: [AXPopUpOption<String>] {
        var items = Self.autoTypePresets.map { AXPopUpOption(title: $0.label, value: $0.sequence) }
        if Self.shouldShowCustomAutoTypeOption(for: autoTypeSeq) {
            items.append(AXPopUpOption(title: "自定义", value: autoTypeSeq))
        }
        return items
    }

    public init(model: AppModel, existing: EntrySecret?) {
        self.model = model
        self.existing = existing
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? "新建终端密码 / TOTP" : "编辑终端密码")
                .font(.headline)

            Form {
                AXFormTextField("标题（如 跳板机 jump）", text: $title, accessibilityIdentifier: "password-editor-title")
                AXFormTextField("用户名", text: $username, accessibilityIdentifier: "password-editor-username")
                LabeledContent("密码") {
                    HStack {
                        AXTextField(
                            "密码",
                            text: $password,
                            font: .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
                            accessibilityIdentifier: "password-editor-password",
                            accessibilityLabel: "密码"
                        )
                        Button("随机生成") {
                            password = PasswordGenerator.generate(length: 24, includeSymbols: true)
                        }
                    }
                }
                let st = PasswordGenerator.strengthScore(password)
                HStack {
                    ProgressView(value: st.score)
                        .tint(st.color)
                    Text(st.label)
                        .font(.caption)
                        .foregroundStyle(st.color)
                }

                AXFormTextField("TOTP (otpauth:// 或 Base32 Secret)", text: $totpURI, accessibilityIdentifier: "password-editor-totp")
                LabeledContent("注入序列预设") {
                    AXPopUpButton(
                        "注入序列预设",
                        options: autoTypeOptions,
                        selection: $autoTypeSeq,
                        accessibilityIdentifier: "password-editor-autotype-preset"
                    )
                }
                AXFormTextField(
                    "自定义序列",
                    text: $autoTypeSeq,
                    font: .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
                    accessibilityIdentifier: "password-editor-autotype-custom"
                )
                AXFormTextField("主机 URL / 匹配关键词", text: $url, accessibilityIdentifier: "password-editor-url")
                AXFormTextField("标签（逗号或分号分隔）", text: $tagsText, accessibilityIdentifier: "password-editor-tags")
                Toggle("收藏", isOn: $favorite)
                AXTextEditor(text: $notes, accessibilityLabel: "备注", accessibilityIdentifier: "password-editor-notes")
                    .frame(height: 60)
            }
            .formStyle(.grouped)

            if let err = errorMessage {
                Text(err).font(.caption).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    Task { await save() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 520, height: 540)
        .onAppear {
            guard let e = existing else { return }
            title = e.title
            username = e.username
            password = e.password
            url = e.url
            tagsText = (e.tags ?? []).filter { $0.lowercased() != "favorite" }.joined(separator: ";")
            totpURI = e.totpURI ?? ""
            autoTypeSeq = e.autoTypeSequence.isEmpty ? "{PASSWORD}{ENTER}" : e.autoTypeSequence
            notes = e.notes
            favorite = e.favorite
        }
    }

    private func save() async {
        let tags = tagsText
            .replacingOccurrences(of: ",", with: ";")
            .split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        do {
            try await model.savePasswordEntry(UpsertPasswordPayload(
                uuid: existing?.uuid ?? "",
                title: title.trimmingCharacters(in: .whitespaces),
                username: username,
                password: password,
                url: url,
                notes: notes,
                tags: tags,
                totpURI: totpURI.trimmingCharacters(in: .whitespaces),
                autoTypeSequence: autoTypeSeq,
                favorite: favorite
            ))
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

public struct SSHKeyEditorSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let existing: EntrySecret?

    @State private var mode: Int = 0 // 0 = import, 1 = generate
    @State private var title = ""
    @State private var username = "root"
    @State private var url = ""
    @State private var notes = ""
    @State private var passphrase = ""
    @State private var attachmentName = ""
    @State private var privateKeyPEM = ""
    @State private var keyType = "ed25519"
    @State private var addAtOpen = true
    @State private var removeAtClose = true
    @State private var confirmBeforeUse = false
    @State private var favorite = false
    @State private var errorMessage: String?

    public static let keyTypeOptions: [AXPopUpOption<String>] = [
        AXPopUpOption(title: "Ed25519（推荐）", value: "ed25519"),
        AXPopUpOption(title: "RSA 4096", value: "rsa-4096"),
        AXPopUpOption(title: "RSA 2048", value: "rsa-2048")
    ]

    public init(model: AppModel, existing: EntrySecret?) {
        self.model = model
        self.existing = existing
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? "添加 SSH 密钥" : "编辑 SSH 密钥")
                .font(.headline)

            if existing == nil {
                Picker("方式", selection: $mode) {
                    Text("导入已有私钥").tag(0)
                    Text("一键生成新密钥对").tag(1)
                }
                .pickerStyle(.segmented)
            }

            Form {
                AXFormTextField("标题（如 ecs-prod）", text: $title, accessibilityIdentifier: "ssh-editor-title")
                AXFormTextField("用户名", text: $username, accessibilityIdentifier: "ssh-editor-username")
                AXFormTextField("主机 URL（如 ssh://ecs）", text: $url, accessibilityIdentifier: "ssh-editor-url")
                SecureField("私钥口令（可留空）", text: $passphrase)

                if existing == nil && mode == 1 {
                    LabeledContent("算法") {
                        AXPopUpButton(
                            "算法",
                            options: Self.keyTypeOptions,
                            selection: $keyType,
                            accessibilityIdentifier: "ssh-editor-key-type"
                        )
                    }
                } else {
                    LabeledContent("附件名（留空自动生成）") {
                        HStack {
                            AXTextField(
                                "附件名（留空自动生成）",
                                text: $attachmentName,
                                accessibilityIdentifier: "ssh-editor-attachment",
                                accessibilityLabel: "附件名（留空自动生成）"
                            )
                            Button("从文件导入…") { pickPEMFile() }
                        }
                    }
                    AXTextEditor(
                        text: $privateKeyPEM,
                        font: .monospacedSystemFont(ofSize: 11, weight: .regular),
                        accessibilityLabel: "私钥 PEM 内容",
                        accessibilityIdentifier: "ssh-editor-pem"
                    )
                    .frame(height: 84)
                }

                Toggle("解锁数据库时自动加载到 SSH Agent", isOn: $addAtOpen)
                Toggle("锁定数据库时自动从内存移除", isOn: $removeAtClose)
                Toggle("每次签名都弹出 Touch ID 确认", isOn: $confirmBeforeUse)
                Toggle("收藏", isOn: $favorite)
            }
            .formStyle(.grouped)

            if let err = errorMessage {
                Text(err).font(.caption).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button(existing == nil && mode == 1 ? "生成并保存" : "保存") {
                    Task { await save() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 540, height: 560)
        .onAppear {
            guard let e = existing else { return }
            title = e.title
            username = e.username
            url = e.url
            notes = e.notes
            passphrase = e.password
            attachmentName = e.sshAttachment ?? ""
            addAtOpen = e.sshAddAtOpen
            removeAtClose = e.sshRemoveAtClose
            confirmBeforeUse = e.sshConfirm
            favorite = e.favorite
        }
    }

    private func pickPEMFile() {
        let panel = NSOpenPanel()
        panel.showsHiddenFiles = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url,
           let content = try? String(contentsOf: url, encoding: .utf8) {
            privateKeyPEM = content
            if attachmentName.isEmpty {
                attachmentName = url.lastPathComponent
            }
        }
    }

    private func save() async {
        do {
            if existing == nil && mode == 1 {
                _ = try await model.generateSSHKey(GenerateSSHKeyPayload(
                    title: title.trimmingCharacters(in: .whitespaces),
                    username: username,
                    url: url,
                    notes: notes,
                    tags: ["ssh"],
                    keyType: keyType,
                    comment: title.trimmingCharacters(in: .whitespaces),
                    passphrase: passphrase,
                    favorite: favorite,
                    addAtOpen: addAtOpen,
                    removeAtClose: removeAtClose,
                    confirmBeforeUse: confirmBeforeUse
                ))
            } else {
                try await model.saveSSHKeyEntry(UpsertSSHKeyPayload(
                    uuid: existing?.uuid ?? "",
                    title: title.trimmingCharacters(in: .whitespaces),
                    username: username,
                    url: url,
                    notes: notes,
                    tags: ["ssh"],
                    attachmentName: attachmentName,
                    privateKeyPEM: privateKeyPEM,
                    passphrase: passphrase,
                    favorite: favorite,
                    addAtOpen: addAtOpen,
                    removeAtClose: removeAtClose,
                    confirmBeforeUse: confirmBeforeUse
                ))
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
