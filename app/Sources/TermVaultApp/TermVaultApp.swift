import AppKit
import SwiftUI
import TermVaultCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    private var activeModel: AppModel? {
        model ?? AppModel.activeInstance
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let isBackground = CommandLine.arguments.contains("--background")
        let noActivate = E2ERuntimeConfig.resolve().noActivate
        if isBackground {
            NSApp.setActivationPolicy(.accessory)
            DispatchQueue.main.async {
                for window in NSApp.windows where window.identifier?.rawValue == "main" || window.title == "TermVault" {
                    window.close()
                }
            }
        } else if noActivate {
            NSApp.setActivationPolicy(.accessory)
            DispatchQueue.main.async {
                for window in NSApp.windows where window.identifier?.rawValue == "main" || window.title == "TermVault" {
                    window.level = E2ERuntimeConfig.backgroundWindowLevel
                    window.orderBack(nil)
                }
            }
        } else {
            let showDock = UserDefaults.standard.object(forKey: "tv.showDockIcon") as? Bool ?? true
            NSApp.setActivationPolicy(showDock ? .regular : .accessory)
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                for window in NSApp.windows where window.identifier?.rawValue == "main" || window.title == "TermVault" {
                    window.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if activeModel?.isQuickAccessVisible == true {
            activeModel?.focusQuickAccessHUD()
            return false
        }
        activeModel?.restoreMainWindowIfParked()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        activeModel?.shutdown()
    }
}

@main
struct TermVaultApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("TermVault", id: "main") {
            MainVaultView(model: model)
                .onAppear {
                    appDelegate.model = model
                }
        }
        .defaultSize(width: 980, height: 640)
        .commands {
            CommandGroup(after: .newItem) {
                Button("新建终端密码 / TOTP") {
                    NotificationCenter.default.post(name: .termVaultNewPassword, object: nil)
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!model.canRunMainWindowCommands)

                Button("导入 / 生成 SSH 密钥") {
                    NotificationCenter.default.post(name: .termVaultNewSSHKey, object: nil)
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!model.canRunMainWindowCommands)
            }
            CommandGroup(after: .textEditing) {
                Button("搜索条目") {
                    NotificationCenter.default.post(name: .termVaultFocusSearch, object: nil)
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(!model.canRunMainWindowCommands)
            }
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    NotificationCenter.default.post(name: .termVaultOpenSettings, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
                .disabled(!model.canRunMainWindowCommands)
            }
            CommandGroup(after: .appSettings) {
                Button("锁定密码库") {
                    Task { await model.lockVault() }
                }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(!model.canLockFromMenu)
            }
        }

        MenuBarExtra {
            Button("呼出 Quick Access (\(model.quickAccessCombo.displayString))") {
                Task { await model.toggleQuickAccessHUD() }
            }
            Button("打开主窗口") {
                model.restoreMainWindowIfParked()
                openWindow(id: "main")
                if !model.e2eConfig.noActivate {
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
            Divider()
            if model.isUnlocked {
                Button("立即备份到 iCloud") {
                    Task { await model.triggerICloudBackup() }
                }
                Button("锁定密码库 (⌘L)") {
                    Task { await model.lockVault() }
                }
            } else if model.touchIDConfigured {
                Button("Touch ID 解锁") {
                    Task { _ = await model.unlockWithTouchID() }
                }
            }
            Divider()
            Text("SSH Agent: \(model.status?.managedKeys?.count ?? 0) 把密钥")
                .font(.caption)
            Divider()
            Button("退出 TermVault") {
                NSApp.terminate(nil)
            }
        } label: {
            Image(systemName: model.isUnlocked ? "lock.open.fill" : "lock.shield.fill")
        }
    }
}
