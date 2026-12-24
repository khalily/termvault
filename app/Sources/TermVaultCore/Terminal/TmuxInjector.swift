import Foundation

public struct TmuxCommandResult: Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
}

public enum TmuxInjectorError: LocalizedError {
    case tmuxMissing
    case commandFailed(status: Int32, stderr: String)

    public var errorDescription: String? {
        switch self {
        case .tmuxMissing:
            return "未找到 tmux 可执行文件"
        case let .commandFailed(status, stderr):
            return "tmux 注入失败 (status=\(status)): \(stderr)"
        }
    }
}

/// Injects text into a tmux pane via `load-buffer -` (stdin pipe, never argv!) and `paste-buffer -d`
/// without `-p` (so no Bracketed Paste `^[[200~` sequences are sent).
public enum TmuxInjector {
    @discardableResult
    public static func runTmux(
        _ arguments: [String],
        stdinData: Data? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> TmuxCommandResult {
        let env = TTYInspector.tmuxEnvironment(base: environment)
        guard let tmux = TTYInspector.findTmuxExecutable(pathEnv: env["PATH"]) else {
            throw TmuxInjectorError.tmuxMissing
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: tmux)
        proc.arguments = arguments.first == "-u" ? arguments : ["-u"] + arguments
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        var inPipe: Pipe?
        if stdinData != nil {
            let p = Pipe()
            proc.standardInput = p
            inPipe = p
        }

        try proc.run()
        if let data = stdinData, let p = inPipe {
            try p.fileHandleForWriting.write(contentsOf: data)
            try p.fileHandleForWriting.close()
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        return TmuxCommandResult(
            status: proc.terminationStatus,
            stdout: TTYInspector.decodeCommandOutput(outData),
            stderr: TTYInspector.decodeCommandOutput(errData).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private static func socketArgs(_ socketName: String?) -> [String] {
        guard let name = socketName, !name.isEmpty else { return [] }
        return ["-L", name]
    }

    public static func paneExists(id: String, socketName: String? = nil) -> Bool {
        guard !id.isEmpty else { return false }
        guard let res = try? runTmux(socketArgs(socketName) + ["list-panes", "-a", "-F", "#{pane_id}"]),
              res.status == 0 else {
            return false
        }
        return res.stdout.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == id }
    }

    public static func sendText(_ text: String, toPaneID paneID: String, socketName: String? = nil) throws {
        let bufName = "tv_inj_\(UUID().uuidString.prefix(8))"
        let base = socketArgs(socketName)
        let data = Data(text.utf8)

        let loadRes = try runTmux(base + ["load-buffer", "-b", bufName, "-"], stdinData: data)
        guard loadRes.status == 0 else {
            TVLog.error("TmuxInjector", "load-buffer failed status=\(loadRes.status) pane=\(paneID)")
            throw TmuxInjectorError.commandFailed(status: loadRes.status, stderr: loadRes.stderr)
        }

        // Deliberately omit `-p` to avoid Bracketed Paste escape sequences on password prompts.
        let pasteRes = try runTmux(base + ["paste-buffer", "-d", "-b", bufName, "-t", paneID])
        if pasteRes.status != 0 {
            _ = try? runTmux(base + ["delete-buffer", "-b", bufName])
            TVLog.error("TmuxInjector", "paste-buffer failed status=\(pasteRes.status) pane=\(paneID)")
            throw TmuxInjectorError.commandFailed(status: pasteRes.status, stderr: pasteRes.stderr)
        }
    }

    public static func sendKey(_ keyName: String, toPaneID paneID: String, socketName: String? = nil) throws {
        let tmuxKey: String
        switch keyName.lowercased() {
        case "enter", "return": tmuxKey = "Enter"
        case "tab": tmuxKey = "Tab"
        default: tmuxKey = keyName
        }
        let res = try runTmux(socketArgs(socketName) + ["send-keys", "-t", paneID, tmuxKey])
        guard res.status == 0 else {
            TVLog.error("TmuxInjector", "send-keys failed status=\(res.status) pane=\(paneID) key=\(tmuxKey)")
            throw TmuxInjectorError.commandFailed(status: res.status, stderr: res.stderr)
        }
    }
}
