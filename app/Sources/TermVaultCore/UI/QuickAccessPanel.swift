import AppKit
import SwiftUI

private final class FloatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
public final class QuickAccessPanelController {
    private let model: AppModel
    private var panel: FloatingHUDPanel?
    private var resignObserver: NSObjectProtocol?

    public var isVisible: Bool { panel?.isVisible ?? false }

    public init(model: AppModel) {
        self.model = model
    }

    public func show() {
        if panel == nil {
            let content = QuickAccessView(model: model, onClose: { [weak self] in
                self?.model.closeQuickAccessHUD()
            })
            let hosting = NSHostingView(rootView: content)
            hosting.frame = NSRect(x: 0, y: 0, width: 640, height: 420)

            let p = FloatingHUDPanel(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            p.isFloatingPanel = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = true
            p.isMovableByWindowBackground = true
            p.contentView = hosting
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: p,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.model.closeQuickAccessHUD()
                }
            }
            self.panel = p
        }

        if let p = panel, let screen = NSScreen.main {
            let sf = screen.visibleFrame
            let x = sf.midX - p.frame.width / 2
            let y = sf.midY + sf.height * 0.14 - p.frame.height / 2
            p.setFrameOrigin(NSPoint(x: x, y: y))
            model.hudSessionID = UUID()
            model.isQuickAccessVisible = true
            p.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    public func hide() {
        model.isQuickAccessVisible = false
        panel?.orderOut(nil)
    }

    public func focus() {
        guard let p = panel, p.isVisible else { return }
        p.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    deinit {
        if let ob = resignObserver {
            NotificationCenter.default.removeObserver(ob)
        }
    }
}
