import AppKit
import SwiftUI
import TermVaultCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let isBackground = CommandLine.arguments.contains("--background")
        if isBackground {
            NSApp.setActivationPolicy(.accessory)
        } else {
            let showDock = UserDefaults.standard.object(forKey: "tv.showDockIcon") as? Bool ?? true
            NSApp.setActivationPolicy(showDock ? .regular : .accessory)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        model?.shutdown()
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

        MenuBarExtra {
            Button("呼出 Quick Access (\(model.quickAccessCombo.displayString))") {
                Task { await model.toggleQuickAccessHUD() }
            }
            Button("打开主窗口") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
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
