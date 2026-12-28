import AppKit
import SwiftUI

private final class SSHAuthPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
public final class SSHAuthPanelController {
    public static let panelTitle = "SSH 签名授权请求"
    public static let panelAccessibilityIdentifier = "termvault.ssh-auth-panel"

    private let model: AppModel
    private let nonActivatingPresentation: Bool
    private let parker: BackgroundWindowParker
    private var panel: SSHAuthPanel?
    private var resignActiveObserver: NSObjectProtocol?

    public init(model: AppModel, nonActivatingPresentation: Bool = false) {
        self.model = model
        self.nonActivatingPresentation = nonActivatingPresentation
        self.parker = BackgroundWindowParker(
            normalWindowLevel: nonActivatingPresentation ? E2ERuntimeConfig.backgroundWindowLevel : .normal
        )
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.parker.handleAppDidResignActive()
            }
        }
    }

    public func show() {
        if panel == nil {
            let hosting = NSHostingView(rootView: SSHAuthSheetView(model: model))
            hosting.frame = NSRect(x: 0, y: 0, width: 440, height: 315)
            let p = SSHAuthPanel(
                contentRect: NSRect(x: 0, y: 0, width: 440, height: 315),
                styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            p.title = Self.panelTitle
            p.setAccessibilityTitle(Self.panelTitle)
            p.setAccessibilityIdentifier(Self.panelAccessibilityIdentifier)
            p.setAccessibilityRole(.window)
            p.setAccessibilitySubrole(.dialog)
            if nonActivatingPresentation {
                p.isFloatingPanel = false
                p.hidesOnDeactivate = false
                p.level = E2ERuntimeConfig.backgroundWindowLevel
                p.collectionBehavior = []
            } else {
                p.level = .modalPanel
                p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            }
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = true
            p.isMovableByWindowBackground = true
            p.contentView = hosting
            panel = p
        }
        if let p = panel, let screen = NSScreen.main ?? NSScreen.screens.first {
            let sf = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: sf.midX - p.frame.width / 2, y: sf.midY - p.frame.height / 2 + 80))
            parker.parkIfNeeded(
                appIsActive: NSApp.isActive,
                candidates: NSApp.windows,
                excluding: p
            )
            if nonActivatingPresentation {
                p.orderBack(nil)
            } else {
                p.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    public func hide() {
        panel?.orderOut(nil)
        parker.releaseAfterPanelHidden(appIsActive: NSApp.isActive)
    }

    public func restoreParkedWindowsFront() {
        if nonActivatingPresentation {
            parker.releaseAfterPanelHidden(appIsActive: false)
            return
        }
        parker.restoreFront()
    }

    deinit {
        if let ob = resignActiveObserver {
            NotificationCenter.default.removeObserver(ob)
        }
    }
}

public struct SSHAuthSheetView: View {
    @ObservedObject var model: AppModel
    @State private var masterPassword = ""

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        ZStack {
            VisualEffectView(material: .popover, blendingMode: .behindWindow)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.2), lineWidth: 1)
                )

            if let req = model.activeSSHAuth {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.purple.opacity(0.2))
                                .frame(width: 40, height: 40)
                            Image(systemName: "key.horizontal.fill")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(.purple)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("SSH 签名授权请求")
                                .font(.system(size: 15, weight: .bold))
                            Text(req.callerApp.isEmpty ? "OpenSSH 客户端" : "来自 \(req.callerApp)")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        detailRow("密钥", req.keyTitle)
                        detailRow("指纹", req.fingerprint, monospaced: true)
                        if let chain = req.callerChain, !chain.isEmpty {
                            detailRow("调用链", chain.joined(separator: " → "), monospaced: true)
                        }
                        if let execPath = req.callerExecPath, !execPath.isEmpty {
                            detailRow("路径", execPath, monospaced: true)
                        }
                        detailRow("命令", req.callerCommand.isEmpty ? "pid \(req.callerPID)" : req.callerCommand, monospaced: true)
                    }
                    .padding(10)
                    .background(Color.black.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))

                    if req.vaultLocked && !model.touchIDConfigured {
                        SecureField("输入 terminal.kdbx 主密码解锁并授权", text: $masterPassword)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                model.approveActiveSSHAuthManually(masterPassword: masterPassword)
                                masterPassword = ""
                            }
                    }

                    if let err = model.unlockError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    HStack {
                        Button("拒绝", role: .cancel) {
                            masterPassword = ""
                            model.denyActiveSSHAuth()
                        }
                        .keyboardShortcut(.escape, modifiers: [])

                        Spacer()

                        if model.touchIDConfigured {
                            Button {
                                Task { await model.approveActiveSSHAuthWithTouchID() }
                            } label: {
                                Label("Touch ID 授权", systemImage: "touchid")
                            }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.return, modifiers: [])
                        } else {
                            Button("允许") {
                                model.approveActiveSSHAuthManually(masterPassword: masterPassword)
                                masterPassword = ""
                            }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.return, modifiers: [])
                        }
                    }
                }
                .padding(18)
            }
        }
        .frame(width: 440, height: 315)
    }

    private func detailRow(_ label: String, _ value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .leading)
            Text(value)
                .font(.system(size: 11, design: monospaced ? .monospaced : .default))
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }
}
