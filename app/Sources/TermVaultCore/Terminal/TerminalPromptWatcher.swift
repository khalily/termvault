import AppKit
import Foundation

/// Edge-triggered gate so a password prompt pops Quick Access once, never loops after dismiss,
/// re-arms automatically when the terminal exits echo-off mode, and fires again on a new prompt phase.
public struct PromptTriggerGate: Sendable {
    private var activePromptKey: String?
    private var handledPromptKey: String?

    public init() {}

    public mutating func evaluate(promptKey: String?) -> Bool {
        guard let key = promptKey, !key.isEmpty else {
            activePromptKey = nil
            handledPromptKey = nil
            return false
        }
        if key == activePromptKey || key == handledPromptKey {
            return false
        }
        activePromptKey = key
        return true
    }

    public mutating func markHandled(promptKey: String?) {
        if let key = promptKey, !key.isEmpty {
            handledPromptKey = key
            activePromptKey = key
        } else if let active = activePromptKey {
            handledPromptKey = active
        }
    }
}

/// Pure kernel-level watcher (zero AppleScript, zero TCC prompts):
/// Polls foreground TTYs of the frontmost supported terminal app every 350ms (including Ghostty
/// Quick Terminal and attached local tmux panes).
@MainActor
public final class TerminalPromptWatcher {
    private let queue = DispatchQueue(label: TermVaultIdentifiers.queueLabel("promptwatcher"), qos: .utility)
    private var timer: Timer?
    private var inFlight = false
    private var gate = PromptTriggerGate()

    public var isEnabled: Bool = true
    public var shouldSuppressPolling: () -> Bool = { false }
    public var onPromptDetected: ((GhosttyTerminalInfo, String) -> Void)?

    public init() {}

    public func start() {
        stop()
        TVLog.info("PromptWatcher", "Started kernel TTY prompt watcher (interval=350ms)")
        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    public func markHandled(promptKey: String?) {
        gate.markHandled(promptKey: promptKey)
    }

    private func tick() {
        guard isEnabled, !inFlight else { return }
        guard !shouldSuppressPolling() else { return }
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return }
        let bid = frontApp.bundleIdentifier ?? ""
        let name = frontApp.localizedName ?? "Terminal"
        guard TTYInspector.isSupportedTerminal(bundleID: bid, name: name) else {
            return
        }
        let pid = frontApp.processIdentifier
        inFlight = true

        queue.async { [weak self] in
            let outcome = TTYInspector.scanActivePromptInFrontmostApp(
                frontAppPID: pid,
                frontAppBundleID: bid,
                frontAppName: name,
                checkRemotePrompt: true
            )
            Task { @MainActor in
                guard let self else { return }
                self.inFlight = false
                let snap: DetectedTerminalSnapshot?
                switch outcome {
                case let .detected(detected):
                    snap = detected
                case let .detectedAXNeedsFocusResolution(candidates, matchedLine):
                    let focused = (bid == GhosttyBridge.bundleIdentifier)
                        ? GhosttyBridge.focusedTerminalIfAuthorized()
                        : nil
                    snap = TTYInspector.resolveDetectedAXRemotePrompt(
                        candidates: candidates,
                        matchedLine: matchedLine,
                        focusedGhostty: focused,
                        frontAppPID: pid,
                        frontAppBundleID: bid,
                        frontAppName: name
                    )
                case let .needsFocusedTerminalFallback(candidates):
                    let focused = (bid == GhosttyBridge.bundleIdentifier)
                        ? GhosttyBridge.focusedTerminalIfAuthorized()
                        : nil
                    snap = TTYInspector.evaluateDirectRemoteFallback(
                        candidates: candidates,
                        focusedGhostty: focused,
                        frontAppPID: pid,
                        frontAppBundleID: bid,
                        frontAppName: name
                    )
                case .none:
                    snap = nil
                }
                guard let snap else {
                    _ = self.gate.evaluate(promptKey: nil)
                    return
                }
                if self.gate.evaluate(promptKey: snap.autoPromptKey), let key = snap.autoPromptKey {
                    TVLog.info(
                        "PromptWatcher",
                        "Detected prompt app=\(name) cmd=\(snap.terminal.foregroundCommand) tty=\(snap.terminal.tty) tmuxPane=\(snap.terminal.tmuxPaneID ?? "none") key=\(key)"
                    )
                    self.onPromptDetected?(snap.terminal, key)
                }
            }
        }
    }

    deinit {
        timer?.invalidate()
    }
}
