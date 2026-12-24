import XCTest
@testable import TermVaultCore

private actor EventRecorder {
    private(set) var events: [String] = []
    func record(_ event: String) {
        events.append(event)
    }
}

final class SequenceExecutorTests: XCTestCase {
    func testExecutesTextEnterTabAndDelayInOrder() async throws {
        let recorder = EventRecorder()
        let executor = SequenceExecutor(
            terminalExists: { $0 == "term-1" },
            sendText: { text, id in
                await recorder.record("text:\(id):\(text)")
            },
            sendKey: { key, id in
                await recorder.record("key:\(id):\(key)")
            }
        )

        let steps = [
            InjectionStep(type: "text", value: "pw!1", delayMS: nil),
            InjectionStep(type: "enter", value: nil, delayMS: nil),
            InjectionStep(type: "delay", value: nil, delayMS: 20),
            InjectionStep(type: "text", value: "123456", delayMS: nil),
            InjectionStep(type: "tab", value: nil, delayMS: nil)
        ]

        try await executor.execute(steps: steps, terminalID: "term-1")
        let captured = await recorder.events
        XCTAssertEqual(captured, [
            "text:term-1:pw!1",
            "key:term-1:enter",
            "text:term-1:123456",
            "key:term-1:tab"
        ])
    }

    func testAbortsIfTerminalDisappears() async {
        let executor = SequenceExecutor(
            terminalExists: { _ in false },
            sendText: { _, _ in XCTFail("should not send text") },
            sendKey: { _, _ in XCTFail("should not send key") }
        )
        do {
            try await executor.execute(
                steps: [InjectionStep(type: "text", value: "secret", delayMS: nil)],
                terminalID: "gone-term"
            )
            XCTFail("expected error when terminal no longer exists")
        } catch {
            // expected
        }
    }
}
