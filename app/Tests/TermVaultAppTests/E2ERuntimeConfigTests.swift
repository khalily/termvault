import Darwin
import Foundation
import XCTest
@testable import TermVaultCore

final class E2ERuntimeConfigTests: XCTestCase {
    func testResolveHardDisablesForProductionAndNonE2EBundleIDs() {
        let args = ["TermVault", "--no-activate"]
        let env = [
            "TERMVAULT_E2E_NO_ACTIVATE": "1",
            "TERMVAULT_E2E_TERMINAL_SOCK": "/tmp/tv-e2e.sock"
        ]

        XCTAssertEqual(
            E2ERuntimeConfig.resolve(arguments: args, environment: env, bundleID: "io.termvault.app"),
            .disabled
        )
        XCTAssertEqual(
            E2ERuntimeConfig.resolve(arguments: args, environment: env, bundleID: nil),
            .disabled
        )
        XCTAssertEqual(
            E2ERuntimeConfig.resolve(arguments: args, environment: env, bundleID: "com.example.other"),
            .disabled
        )
        XCTAssertEqual(
            E2ERuntimeConfig.resolve(arguments: args, environment: env, bundleID: "com.example.other.e2e"),
            .disabled
        )
        XCTAssertEqual(
            E2ERuntimeConfig.resolve(arguments: args, environment: env, bundleID: "io.termvault.app.fake.e2e"),
            .disabled
        )
    }

    func testResolveEnablesFlagsStrictlyForE2EBundleID() {
        let e2eBundle = "io.termvault.app.e2e"

        XCTAssertEqual(
            E2ERuntimeConfig.resolve(arguments: ["TermVault"], environment: [:], bundleID: e2eBundle),
            .disabled
        )

        let byArg = E2ERuntimeConfig.resolve(arguments: ["TermVault", "--no-activate"], environment: [:], bundleID: e2eBundle)
        XCTAssertTrue(byArg.noActivate)
        XCTAssertNil(byArg.terminalSocketPath)
        XCTAssertTrue(byArg.isEnabled)

        let byEnv = E2ERuntimeConfig.resolve(
            arguments: ["TermVault"],
            environment: ["TERMVAULT_E2E_NO_ACTIVATE": "true"],
            bundleID: e2eBundle
        )
        XCTAssertTrue(byEnv.noActivate)
        XCTAssertNil(byEnv.terminalSocketPath)

        let byBlankSock = E2ERuntimeConfig.resolve(
            arguments: ["TermVault"],
            environment: ["TERMVAULT_E2E_TERMINAL_SOCK": "   "],
            bundleID: e2eBundle
        )
        XCTAssertEqual(byBlankSock, .disabled)

        let byRelativeSock = E2ERuntimeConfig.resolve(
            arguments: ["TermVault"],
            environment: ["TERMVAULT_E2E_TERMINAL_SOCK": "relative.sock"],
            bundleID: e2eBundle
        )
        XCTAssertEqual(byRelativeSock, .disabled)

        let bySock = E2ERuntimeConfig.resolve(
            arguments: ["TermVault"],
            environment: ["TERMVAULT_E2E_TERMINAL_SOCK": "  /tmp/sim-term.sock  "],
            bundleID: e2eBundle
        )
        XCTAssertTrue(bySock.noActivate)
        XCTAssertEqual(bySock.terminalSocketPath, "/tmp/sim-term.sock")
        XCTAssertTrue(bySock.isEnabled)
    }

    func testSimulatedTerminalClientRoundtripAndMissingSocket() throws {
        let missing = E2ESimulatedTerminalClient(socketPath: "/tmp/nonexistent-tv-e2e-\(UUID().uuidString).sock")
        XCTAssertNil(missing.frontmostApp())
        XCTAssertNil(missing.readAXTail(pid: 123))
        XCTAssertNil(missing.focusedTerminal())
        XCTAssertNil(missing.resolveTerminalID(forTTY: "/dev/ttys001"))
        XCTAssertFalse(missing.terminalExists(id: "term-1"))
        XCTAssertThrowsError(try missing.sendText("synthetic", toTerminalID: "term-1")) { error in
            XCTAssertFalse(error.localizedDescription.contains("synthetic"))
        }
        XCTAssertThrowsError(try missing.sendKey("enter", toTerminalID: "term-1"))

        let sockPath = "/tmp/tv-sim-test-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(sockPath) }

        let serverFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        defer { _ = Darwin.close(serverFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(sockPath.utf8)
        let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: sunPathSize) { dst in
                for i in 0..<pathBytes.count {
                    dst[i] = pathBytes[i]
                }
                dst[pathBytes.count] = 0
            }
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(Darwin.listen(serverFD, 8), 0)

        let receivedLock = NSLock()
        var receivedCmds: [[String: Any]] = []
        let done = expectation(description: "unix socket server handled 7 commands")

        DispatchQueue.global(qos: .userInitiated).async {
            for _ in 0..<7 {
                let conn = Darwin.accept(serverFD, nil, nil)
                guard conn >= 0 else { break }
                var buf = [UInt8](repeating: 0, count: 4096)
                let n = Darwin.read(conn, &buf, buf.count)
                let raw = Data(buf[0..<max(0, n)]).split(separator: 0x0A).first ?? Data()
                let req = (try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any]) ?? [:]
                receivedLock.lock()
                receivedCmds.append(req)
                receivedLock.unlock()

                let cmd = (req["cmd"] as? String) ?? ""
                let resp: [String: Any]
                switch cmd {
                case "frontmost":
                    resp = ["ok": true, "pid": 4242, "bundle_id": "com.mitchellh.ghostty", "name": "Ghostty"]
                case "ax_tail":
                    resp = ["ok": true, "text": "Password for alice@EXAMPLE.COM: ", "cursor_utf16_offset": 32]
                case "focused_terminal":
                    resp = ["ok": true, "id": "sim-1", "tty": "/dev/ttys010", "pid": 5555, "title": "remote-kinit"]
                case "resolve_terminal_id":
                    resp = ["ok": true, "id": "sim-1"]
                case "terminal_exists":
                    resp = ["ok": true, "exists": true]
                case "send_text", "send_key":
                    resp = ["ok": true]
                default:
                    resp = ["ok": false, "error": "unknown"]
                }
                if var data = try? JSONSerialization.data(withJSONObject: resp) {
                    data.append(0x0A)
                    data.withUnsafeBytes { ptr in
                        if let base = ptr.baseAddress {
                            _ = Darwin.write(conn, base, ptr.count)
                        }
                    }
                }
                _ = Darwin.close(conn)
            }
            done.fulfill()
        }

        let client = E2ESimulatedTerminalClient(socketPath: sockPath)
        XCTAssertEqual(
            client.frontmostApp(),
            FrontmostAppSnapshot(pid: 4242, bundleID: "com.mitchellh.ghostty", name: "Ghostty")
        )
        XCTAssertEqual(
            client.readAXTail(pid: 4242),
            AXTerminalTextSnapshot(text: "Password for alice@EXAMPLE.COM: ", cursorUTF16Offset: 32)
        )
        XCTAssertEqual(
            client.focusedTerminal(),
            FocusedGhosttyTerminal(id: "sim-1", tty: "/dev/ttys010", pid: 5555, title: "remote-kinit")
        )
        XCTAssertEqual(client.resolveTerminalID(forTTY: "/dev/ttys010"), "sim-1")
        XCTAssertTrue(client.terminalExists(id: "sim-1"))
        try client.sendText("synthetic-pw", toTerminalID: "sim-1")
        try client.sendKey("enter", toTerminalID: "sim-1")

        wait(for: [done], timeout: 5.0)
        receivedLock.lock()
        defer { receivedLock.unlock() }
        XCTAssertEqual(receivedCmds.count, 7)
        XCTAssertEqual(receivedCmds[5]["text"] as? String, "synthetic-pw")
        XCTAssertEqual(receivedCmds[6]["key"] as? String, "enter")
    }
}
