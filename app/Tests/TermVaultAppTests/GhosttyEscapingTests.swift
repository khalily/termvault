import XCTest
@testable import TermVaultCore

final class GhosttyEscapingTests: XCTestCase {
    func testEncodeGhosttyTextActionEscapesEveryByte() {
        let complex = "p@ss\"w'ord\\$()\n中文!"
        let encoded = GhosttyBridge.encodeGhosttyTextAction(complex)
        XCTAssertTrue(encoded.hasPrefix("text:"))
        XCTAssertFalse(encoded.contains("\""))
        XCTAssertFalse(encoded.contains("'"))
        XCTAssertFalse(encoded.contains("\n"))
        XCTAssertFalse(encoded.contains("$"))

        // Decode \xHH back and confirm byte-for-byte identity
        let payload = String(encoded.dropFirst("text:".count))
        var bytes: [UInt8] = []
        var idx = payload.startIndex
        while idx < payload.endIndex {
            XCTAssertEqual(payload[idx], "\\")
            let xIdx = payload.index(after: idx)
            XCTAssertEqual(payload[xIdx], "x")
            let h1 = payload.index(after: xIdx)
            let h2 = payload.index(after: h1)
            let end = payload.index(after: h2)
            let hex = String(payload[h1..<end])
            bytes.append(UInt8(hex, radix: 16)!)
            idx = end
        }
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), complex)
    }

    func testEscapeAppleScriptStringLiteral() {
        let s = "a\"b\\c\nd"
        XCTAssertEqual(GhosttyBridge.escapeAppleScriptLiteral(s), "a\\\"b\\\\c\\nd")
    }

    func testFocusTerminalScriptFocusesAndActivatesGhostty() {
        let script = GhosttyBridge.focusTerminalScript(id: "term-1\"a")
        XCTAssertTrue(script.contains(#"first terminal whose id is "term-1\"a""#))
        XCTAssertTrue(script.contains("focus targetTerm"))
        XCTAssertTrue(script.contains("activate"))
    }

    func testGhosttyFocusedTerminalOutputParsing() {
        let raw = "TERM-UUID-1\u{001F}/dev/ttys024\u{001F}57260\u{001F}dev: kinit\tEXAMPLE.COM"
        let parsed = GhosttyBridge.parseFocusedTerminalOutput(raw)
        XCTAssertEqual(
            parsed,
            FocusedGhosttyTerminal(
                id: "TERM-UUID-1",
                tty: "/dev/ttys024",
                pid: 57260,
                title: "dev: kinit\tEXAMPLE.COM"
            )
        )

        XCTAssertNil(GhosttyBridge.parseFocusedTerminalOutput(""))
        XCTAssertNil(GhosttyBridge.parseFocusedTerminalOutput("only-two\u{001F}fields"))
        XCTAssertNil(GhosttyBridge.parseFocusedTerminalOutput("\u{001F}/dev/ttys024\u{001F}100\u{001F}kinit"))
        XCTAssertNil(GhosttyBridge.parseFocusedTerminalOutput("id-1\u{001F}\u{001F}100\u{001F}kinit"))
    }
}
