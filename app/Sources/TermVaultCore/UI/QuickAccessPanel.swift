import AppKit
import SwiftUI

public struct QuickAccessResignGuard: Sendable {
    public private(set) var isBiometricInProgress: Bool = false
    public private(set) var shouldReopenAfterBiometric: Bool = false
    private var isRefocusingAfterBiometric: Bool = false

    public init() {}

    public var shouldDismissOnResignKey: Bool {
        !isBiometricInProgress && !isRefocusingAfterBiometric
    }

    public mutating func beginBiometric(quickAccessWasVisible: Bool) {
        isBiometricInProgress = true
        isRefocusingAfterBiometric = false
        shouldReopenAfterBiometric = quickAccessWasVisible
    }

    public mutating func finishBiometric() -> Bool {
        isBiometricInProgress = false
        let reopen = shouldReopenAfterBiometric
        shouldReopenAfterBiometric = false
        isRefocusingAfterBiometric = reopen
        return reopen
    }

    public mutating func completePostBiometricRefocus() {
        isRefocusingAfterBiometric = false
    }
}

@MainActor
public protocol WindowControllable: AnyObject {
    var isVisible: Bool { get }
    var isMiniaturized: Bool { get }
    var level: NSWindow.Level { get }
    func parkOrderOut()
    func restoreOrderBack()
    func restoreMakeKeyAndOrderFront()
}

extension NSWindow: WindowControllable {
    public func parkOrderOut() {
        orderOut(nil)
    }

    public func restoreOrderBack() {
        orderBack(nil)
    }

    public func restoreMakeKeyAndOrderFront() {
        makeKeyAndOrderFront(nil)
    }
}

/// Temporarily orders out visible normal windows when activating a floating HUD/sheet from
/// another app (e.g., Ghostty), so macOS does not pull the main window in front of the terminal.
@MainActor
public final class BackgroundWindowParker {
    private let normalWindowLevel: NSWindow.Level
    private var parkedWindows: [WindowControllable] = []
    private var pendingRestoreOnResignActive = false

    public init(normalWindowLevel: NSWindow.Level = .normal) {
        self.normalWindowLevel = normalWindowLevel
    }

    public var hasParkedWindows: Bool {
        !parkedWindows.isEmpty
    }

    public func parkIfNeeded(
        appIsActive: Bool,
        candidates: [WindowControllable],
        excluding panel: WindowControllable?
    ) {
        if !parkedWindows.isEmpty {
            pendingRestoreOnResignActive = false
            return
        }
        guard !appIsActive else { return }
        let targets = candidates.filter { win in
            if let panel, win === panel {
                return false
            }
            return win.isVisible && !win.isMiniaturized && win.level == normalWindowLevel
        }
        guard !targets.isEmpty else { return }
        for win in targets {
            win.parkOrderOut()
        }
        parkedWindows = targets
        pendingRestoreOnResignActive = false
    }

    public func releaseAfterPanelHidden(appIsActive: Bool) {
        guard !parkedWindows.isEmpty else { return }
        if appIsActive {
            pendingRestoreOnResignActive = true
        } else {
            orderBackParkedWindows()
        }
    }

    public func handleAppDidResignActive() {
        guard pendingRestoreOnResignActive else { return }
        orderBackParkedWindows()
    }

    public func restoreFront() {
        let windows = parkedWindows
        parkedWindows.removeAll()
        pendingRestoreOnResignActive = false
        for win in windows {
            win.restoreMakeKeyAndOrderFront()
        }
    }

    private func orderBackParkedWindows() {
        let windows = parkedWindows
        parkedWindows.removeAll()
        pendingRestoreOnResignActive = false
        for win in windows {
            win.restoreOrderBack()
        }
    }
}

private final class FloatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
public final class QuickAccessPanelController {
    public static let panelTitle = "Quick Access"
    public static let panelAccessibilityIdentifier = "termvault.quick-access-hud"

    private let model: AppModel
    private let nonActivatingPresentation: Bool
    private let parker: BackgroundWindowParker
    private var panel: FloatingHUDPanel?
    private var resignObserver: NSObjectProtocol?
    private var resignActiveObserver: NSObjectProtocol?

    public var isVisible: Bool { panel?.isVisible ?? false }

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
            let content = QuickAccessView(model: model, onClose: { [weak self] in
                self?.model.closeQuickAccessHUD(restorePreviousApp: true)
            })
            let hosting = NSHostingView(rootView: content)
            hosting.frame = NSRect(x: 0, y: 0, width: 640, height: 420)

            let p = FloatingHUDPanel(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            p.title = Self.panelTitle
            p.setAccessibilityTitle(Self.panelTitle)
            p.setAccessibilityIdentifier(Self.panelAccessibilityIdentifier)
            p.setAccessibilityRole(.window)
            p.setAccessibilitySubrole(.floatingWindow)
            if nonActivatingPresentation {
                p.isFloatingPanel = false
                p.hidesOnDeactivate = false
                p.level = E2ERuntimeConfig.backgroundWindowLevel
                p.collectionBehavior = [.transient]
            } else {
                p.isFloatingPanel = true
                p.level = .floating
                p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            }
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
                    self?.model.handleQuickAccessResignKey()
                }
            }
            self.panel = p
        }

        if let p = panel, let screen = NSScreen.main ?? NSScreen.screens.first {
            let sf = screen.visibleFrame
            let x = sf.midX - p.frame.width / 2
            let y = sf.midY + sf.height * 0.14 - p.frame.height / 2
            p.setFrameOrigin(NSPoint(x: x, y: y))
            parker.parkIfNeeded(
                appIsActive: NSApp.isActive,
                candidates: NSApp.windows,
                excluding: p
            )
            model.hudSessionID = UUID()
            model.isQuickAccessVisible = true
            if nonActivatingPresentation {
                p.orderBack(nil)
            } else {
                NSApp.activate(ignoringOtherApps: true)
                p.orderFrontRegardless()
                p.makeKeyAndOrderFront(nil)
            }
        }
    }

    public func hide() {
        model.isQuickAccessVisible = false
        panel?.orderOut(nil)
        parker.releaseAfterPanelHidden(appIsActive: NSApp.isActive)
    }

    public func focus() {
        guard let p = panel, p.isVisible else { return }
        parker.parkIfNeeded(
            appIsActive: NSApp.isActive,
            candidates: NSApp.windows,
            excluding: p
        )
        if nonActivatingPresentation {
            p.orderBack(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            p.orderFrontRegardless()
            p.makeKeyAndOrderFront(nil)
        }
    }

    public func restoreParkedWindowsFront() {
        if nonActivatingPresentation {
            parker.releaseAfterPanelHidden(appIsActive: false)
            return
        }
        parker.restoreFront()
    }

    deinit {
        if let ob = resignObserver {
            NotificationCenter.default.removeObserver(ob)
        }
        if let ob = resignActiveObserver {
            NotificationCenter.default.removeObserver(ob)
        }
    }
}
