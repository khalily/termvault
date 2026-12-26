import Foundation

public enum SequenceExecutorError: LocalizedError {
    case terminalGone(String)

    public var errorDescription: String? {
        switch self {
        case let .terminalGone(id):
            return "目标终端会话已关闭或不可用 (\(id))，已中止注入"
        }
    }
}

public final class SequenceExecutor: Sendable {
    private let terminalExists: @Sendable (String) async -> Bool
    private let sendText: @Sendable (String, String) async throws -> Void
    private let sendKey: @Sendable (String, String) async throws -> Void

    public init(
        terminalExists: @escaping @Sendable (String) async -> Bool,
        sendText: @escaping @Sendable (String, String) async throws -> Void,
        sendKey: @escaping @Sendable (String, String) async throws -> Void
    ) {
        self.terminalExists = terminalExists
        self.sendText = sendText
        self.sendKey = sendKey
    }

    public static func liveGhostty() -> SequenceExecutor {
        SequenceExecutor(
            terminalExists: { id in
                await MainActor.run { GhosttyBridge.terminalExists(id: id) }
            },
            sendText: { text, id in
                try await MainActor.run { try GhosttyBridge.sendText(text, toTerminalID: id) }
            },
            sendKey: { key, id in
                try await MainActor.run { try GhosttyBridge.sendKey(key, toTerminalID: id) }
            }
        )
    }

    public static func liveTmux() -> SequenceExecutor {
        SequenceExecutor(
            terminalExists: { paneID in
                TmuxInjector.paneExists(id: paneID)
            },
            sendText: { text, paneID in
                try TmuxInjector.sendText(text, toPaneID: paneID)
            },
            sendKey: { key, paneID in
                try TmuxInjector.sendKey(key, toPaneID: paneID)
            }
        )
    }

    public static func e2eSimulated(client: E2ESimulatedTerminalClient) -> SequenceExecutor {
        SequenceExecutor(
            terminalExists: { id in
                client.terminalExists(id: id)
            },
            sendText: { text, id in
                try client.sendText(text, toTerminalID: id)
            },
            sendKey: { key, id in
                try client.sendKey(key, toTerminalID: id)
            }
        )
    }

    public func execute(steps: [InjectionStep], terminalID: String) async throws {
        for step in steps {
            guard await terminalExists(terminalID) else {
                throw SequenceExecutorError.terminalGone(terminalID)
            }
            switch step.type {
            case "text":
                if let val = step.value, !val.isEmpty {
                    try await sendText(val, terminalID)
                }
            case "enter":
                try await sendKey("enter", terminalID)
            case "tab":
                try await sendKey("tab", terminalID)
            case "delay":
                let ms = max(0, step.delayMS ?? 0)
                if ms > 0 {
                    try await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                }
            default:
                continue
            }
        }
    }
}
