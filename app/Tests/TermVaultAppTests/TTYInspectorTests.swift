import Darwin
import XCTest
@testable import TermVaultCore

final class TTYInspectorTests: XCTestCase {
    func testClassifyThreeStatesWithRealPTY() throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        var nameBuf = [CChar](repeating: 0, count: 256)
        guard openpty(&master, &slave, &nameBuf, nil, nil) == 0 else {
            XCTFail("openpty failed: \(errno)")
            return
        }
        defer {
            close(master)
            close(slave)
        }
        let ttyPath = String(cString: nameBuf)

        // 1. Plain shell: ICANON=1, ECHO=1 -> .plainEchoBlocked
        var tio = termios()
        XCTAssertEqual(tcgetattr(slave, &tio), 0)
        tio.c_lflag |= tcflag_t(ICANON | ECHO)
        XCTAssertEqual(tcsetattr(slave, TCSANOW, &tio), 0)
        let plain = TTYInspector.inspect(ttyPath: ttyPath, terminalTitle: "zsh", foregroundCommand: "zsh", secureInputActiveForGhostty: false)
        if case .plainEchoBlocked = plain {
            XCTAssertFalse(plain.allowsDirectInjection)
        } else {
            XCTFail("expected plainEchoBlocked, got \(plain)")
        }

        // 2. Idle zsh (ZLE): ICANON=0, ECHO=0 with local shell -> MUST be .plainEchoBlocked (hard block!)
        tio.c_lflag &= ~tcflag_t(ICANON | ECHO)
        XCTAssertEqual(tcsetattr(slave, TCSANOW, &tio), 0)
        for shellCmd in ["-/bin/zsh", "zsh", "-bash", "fish", "/bin/sh"] {
            let zle = TTYInspector.inspect(ttyPath: ttyPath, terminalTitle: "zsh", foregroundCommand: shellCmd, secureInputActiveForGhostty: false)
            if case .plainEchoBlocked = zle {
                XCTAssertFalse(zle.allowsDirectInjection, "idle shell \(shellCmd) must block injection")
            } else {
                XCTFail("expected plainEchoBlocked for idle shell \(shellCmd), got \(zle)")
            }
        }

        // 3. Local password prompt: ICANON=1, ECHO=0 -> .safePasswordPrompt
        tio.c_lflag |= tcflag_t(ICANON)
        tio.c_lflag &= ~tcflag_t(ECHO)
        XCTAssertEqual(tcsetattr(slave, TCSANOW, &tio), 0)
        let safe = TTYInspector.inspect(ttyPath: ttyPath, terminalTitle: "kinit", foregroundCommand: "kinit", secureInputActiveForGhostty: false)
        if case .safePasswordPrompt = safe {
            XCTAssertTrue(safe.allowsDirectInjection)
        } else {
            XCTFail("expected safePasswordPrompt, got \(safe)")
        }

        // 4. Remote SSH/tmux raw session: ICANON=0, ECHO=0 -> .remoteRawSession (allows direct inject per user choice B)
        tio.c_lflag &= ~tcflag_t(ICANON | ECHO)
        XCTAssertEqual(tcsetattr(slave, TCSANOW, &tio), 0)
        let raw = TTYInspector.inspect(ttyPath: ttyPath, terminalTitle: "jump", foregroundCommand: "ssh jump", secureInputActiveForGhostty: false)
        if case .remoteRawSession = raw {
            XCTAssertTrue(raw.allowsDirectInjection)
        } else {
            XCTFail("expected remoteRawSession, got \(raw)")
        }

        // 5. Ghostty secure input overrides plain echo heuristic -> .safePasswordPrompt
        tio.c_lflag |= tcflag_t(ICANON | ECHO)
        XCTAssertEqual(tcsetattr(slave, TCSANOW, &tio), 0)
        let sec = TTYInspector.inspect(ttyPath: ttyPath, terminalTitle: "ssh", foregroundCommand: "ssh", secureInputActiveForGhostty: true)
        if case .safePasswordPrompt = sec {
            XCTAssertTrue(sec.allowsDirectInjection)
        } else {
            XCTFail("expected safePasswordPrompt when secure input active, got \(sec)")
        }
    }
}
