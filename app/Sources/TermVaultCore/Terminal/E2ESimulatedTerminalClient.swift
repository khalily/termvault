import Darwin
import Foundation

public struct FrontmostAppSnapshot: Equatable, Sendable {
    public let pid: pid_t
    public let bundleID: String
    public let name: String

    public init(pid: pid_t, bundleID: String, name: String) {
        self.pid = pid
        self.bundleID = bundleID
        self.name = name
    }
}

public enum E2ESimulatedTerminalError: LocalizedError {
    case socketPathTooLong
    case socketCreateFailed(Int32)
    case connectFailed(Int32)
    case writeFailed(Int32)
    case readFailed(Int32)
    case responseTooLarge
    case invalidResponse
    case remoteError(String)

    public var errorDescription: String? {
        switch self {
        case .socketPathTooLong:
            return "E2E simulated terminal socket path exceeds sun_path limit"
        case let .socketCreateFailed(code):
            return "E2E simulated terminal socket create failed (errno=\(code))"
        case let .connectFailed(code):
            return "E2E simulated terminal connect failed (errno=\(code))"
        case let .writeFailed(code):
            return "E2E simulated terminal write failed (errno=\(code))"
        case let .readFailed(code):
            return "E2E simulated terminal read failed (errno=\(code))"
        case .responseTooLarge:
            return "E2E simulated terminal response exceeded 64 KiB cap"
        case .invalidResponse:
            return "E2E simulated terminal returned invalid JSON response"
        case let .remoteError(message):
            return "E2E simulated terminal error: \(message)"
        }
    }
}

/// Dependency-free POSIX AF_UNIX JSON-line client talking to `e2e/harness.py pty-host`.
/// Only instantiated when `E2ERuntimeConfig.resolve()` succeeds under a `.e2e` bundle ID.
public final class E2ESimulatedTerminalClient: Sendable {
    public static let maxResponseBytes = 65_536
    public let socketPath: String

    public init(socketPath: String) {
        self.socketPath = socketPath
    }

    public func sendRequest(_ payload: [String: Any]) throws -> [String: Any] {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        guard !pathBytes.isEmpty, pathBytes.count < sunPathSize else {
            throw E2ESimulatedTerminalError.socketPathTooLong
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw E2ESimulatedTerminalError.socketCreateFailed(errno)
        }
        defer { _ = Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: sunPathSize) { dst in
                for i in 0..<pathBytes.count {
                    dst[i] = pathBytes[i]
                }
                dst[pathBytes.count] = 0
            }
        }

        let connectRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRC == 0 else {
            throw E2ESimulatedTerminalError.connectFailed(errno)
        }

        var reqData = try JSONSerialization.data(withJSONObject: payload)
        reqData.append(0x0A)
        try reqData.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw E2ESimulatedTerminalError.writeFailed(errno)
                }
                offset += written
            }
        }

        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw E2ESimulatedTerminalError.readFailed(errno)
            }
            if n == 0 {
                break
            }
            if let nlIdx = chunk[0..<n].firstIndex(of: 0x0A) {
                response.append(contentsOf: chunk[0..<nlIdx])
                if response.count > Self.maxResponseBytes {
                    throw E2ESimulatedTerminalError.responseTooLarge
                }
                break
            }
            response.append(contentsOf: chunk[0..<n])
            if response.count > Self.maxResponseBytes {
                throw E2ESimulatedTerminalError.responseTooLarge
            }
        }

        guard !response.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: response) as? [String: Any] else {
            throw E2ESimulatedTerminalError.invalidResponse
        }
        if let ok = obj["ok"] as? Bool, !ok {
            let msg = (obj["error"] as? String) ?? "unknown error"
            throw E2ESimulatedTerminalError.remoteError(msg)
        }
        return obj
    }

    public func frontmostApp() -> FrontmostAppSnapshot? {
        guard let obj = try? sendRequest(["cmd": "frontmost"]),
              let pidNum = obj["pid"] as? NSNumber else {
            return nil
        }
        let pid = pid_t(pidNum.int32Value)
        guard pid > 0 else { return nil }
        let bundleID = (obj["bundle_id"] as? String) ?? ""
        let name = (obj["name"] as? String) ?? "Ghostty"
        return FrontmostAppSnapshot(pid: pid, bundleID: bundleID, name: name)
    }

    public func readAXTail(pid: pid_t) -> AXTerminalTextSnapshot? {
        guard let obj = try? sendRequest(["cmd": "ax_tail", "pid": Int(pid)]),
              let text = obj["text"] as? String,
              !text.isEmpty else {
            return nil
        }
        let caret = (obj["cursor_utf16_offset"] as? NSNumber)?.intValue
        return AXTerminalTextSnapshot(text: text, cursorUTF16Offset: caret)
    }

    public func focusedTerminal() -> FocusedGhosttyTerminal? {
        guard let obj = try? sendRequest(["cmd": "focused_terminal"]),
              let id = obj["id"] as? String, !id.isEmpty,
              let tty = obj["tty"] as? String, !tty.isEmpty else {
            return nil
        }
        let pid = (obj["pid"] as? NSNumber)?.int32Value ?? 0
        let title = (obj["title"] as? String) ?? ""
        return FocusedGhosttyTerminal(id: id, tty: tty, pid: pid, title: title)
    }

    public func resolveTerminalID(forTTY ttyPath: String) -> String? {
        guard !ttyPath.isEmpty,
              let obj = try? sendRequest(["cmd": "resolve_terminal_id", "tty": ttyPath]),
              let id = obj["id"] as? String, !id.isEmpty else {
            return nil
        }
        return id
    }

    public func terminalExists(id: String) -> Bool {
        guard !id.isEmpty,
              let obj = try? sendRequest(["cmd": "terminal_exists", "id": id]),
              let exists = obj["exists"] as? Bool else {
            return false
        }
        return exists
    }

    public func sendText(_ text: String, toTerminalID id: String) throws {
        // Security invariant: never log `text` or the raw JSON payload.
        _ = try sendRequest(["cmd": "send_text", "id": id, "text": text])
    }

    public func sendKey(_ keyName: String, toTerminalID id: String) throws {
        _ = try sendRequest(["cmd": "send_key", "id": id, "key": keyName])
    }
}
