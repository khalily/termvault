import AppKit
import Foundation
import os.log

@MainActor
public final class AutoLockManager {
    private let logger = Logger(subsystem: TermVaultIdentifiers.logSubsystem, category: "AutoLockManager")
    private var timer: Timer?
    private var timeoutMinutes: Int
    private var lastActivity = Date()
    private var onLock: () -> Void
    private var observers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []

    public init(timeoutMinutes: Int = 15, onLock: @escaping () -> Void) {
        self.timeoutMinutes = timeoutMinutes
        self.onLock = onLock
        installObservers()
        restartTimer()
    }

    public func updateTimeout(minutes: Int) {
        self.timeoutMinutes = minutes
        recordActivity()
    }

    public func recordActivity() {
        lastActivity = Date()
    }

    public var remainingSeconds: Int? {
        guard timeoutMinutes > 0 else { return nil }
        let elapsed = Date().timeIntervalSince(lastActivity)
        let remain = max(0, Int(Double(timeoutMinutes * 60) - elapsed))
        return remain
    }

    private func restartTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkIdleTimeout()
            }
        }
    }

    private func checkIdleTimeout() {
        guard timeoutMinutes > 0 else { return }
        if Date().timeIntervalSince(lastActivity) >= Double(timeoutMinutes * 60) {
            logger.info("Auto-locking after \(self.timeoutMinutes) min idle")
            lastActivity = Date()
            onLock()
        }
    }

    private func installObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            let ob = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.logger.info("Auto-locking on system sleep/screen sleep")
                    self?.onLock()
                }
            }
            observers.append(ob)
        }

        let distCenter = DistributedNotificationCenter.default()
        let lockOb = distCenter.addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.logger.info("Auto-locking on screen lock")
                self?.onLock()
            }
        }
        distributedObservers.append(lockOb)
    }

    deinit {
        timer?.invalidate()
        for ob in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(ob)
        }
        for ob in distributedObservers {
            DistributedNotificationCenter.default().removeObserver(ob)
        }
    }
}
