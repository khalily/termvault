import Foundation
import os.log

private struct RPCErrorBody: Decodable {
    let code: Int
    let message: String
}

public enum VaultCoreError: LocalizedError {
    case notRunning
    case rpcFailure(code: Int, message: String)
    case invalidResponse(String)
    case binaryMissing(String)

    public var errorDescription: String? {
        switch self {
        case .notRunning:
            return "TermVault 核心引擎未运行"
        case let .rpcFailure(_, message):
            return message
        case let .invalidResponse(detail):
            return "核心引擎响应格式异常: \(detail)"
        case let .binaryMissing(path):
            return "未找到 vaultcore 核心引擎: \(path)"
        }
    }
}

private func serializeJSONFragment(_ value: Any?) -> Data {
    guard let value = value, !(value is NSNull) else {
        return Data("null".utf8)
    }
    if JSONSerialization.isValidJSONObject(value),
       let data = try? JSONSerialization.data(withJSONObject: value, options: []) {
        return data
    }
    if let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
       var text = String(data: data, encoding: .utf8),
       text.hasPrefix("["), text.hasSuffix("]") {
        text.removeFirst()
        text.removeLast()
        return Data(text.utf8)
    }
    return Data("null".utf8)
}

public final class VaultCoreClient: @unchecked Sendable {
    private let logger = Logger(subsystem: TermVaultIdentifiers.logSubsystem, category: "VaultCoreClient")
    private let queue = DispatchQueue(label: TermVaultIdentifiers.queueLabel("rpc"))
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutBuffer = Data()
    private var nextID: Int64 = 0
    private var pending: [Int64: CheckedContinuation<Data, Error>] = [:]
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public var onSSHAuthRequest: ((SSHAuthRequest) async -> AuthCallbackResponse)?
    public var onCLIAuthRequest: ((CLIAuthRequest) async -> AuthCallbackResponse)?
    public var onVaultChanged: ((VaultStatus) -> Void)?

    public let dataDir: String

    public init(dataDir: String? = nil) {
        self.dataDir = dataDir ?? TermVaultIdentifiers.defaultDataDir
    }

    private func resolveBinaryPath() throws -> String {
        if let override = ProcessInfo.processInfo.environment["TERMVAULT_CORE_BIN"],
           FileManager.default.isExecutableFile(atPath: override) {
            return override
        }
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/vaultcore").path
        if FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
        }
        throw VaultCoreError.binaryMissing(bundled)
    }

    public func start(sshPolicy: String = "always", cliPolicy: String = "always") throws {
        try queue.sync {
            if process?.isRunning == true {
                return
            }
            let binPath = try resolveBinaryPath()
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: binPath)
            proc.arguments = ["--data-dir", dataDir]
            var env = ProcessInfo.processInfo.environment
            env["TERMVAULT_BUNDLE_ID"] = TermVaultIdentifiers.bundleID
            env["TERMVAULT_SSH_POLICY"] = sshPolicy
            env["TERMVAULT_CLI_POLICY"] = cliPolicy
            proc.environment = env

            let inPipe = Pipe()
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else { return }
                self?.queue.async {
                    self?.consumeStdout(data)
                }
            }
            errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
                for line in text.split(separator: "\n") {
                    self?.logger.info("\(String(line), privacy: .public)")
                }
            }
            proc.terminationHandler = { [weak self] terminated in
                self?.queue.async {
                    self?.logger.error("vaultcore exited with status \(terminated.terminationStatus)")
                    self?.failAllPending(VaultCoreError.notRunning)
                    self?.process = nil
                    self?.stdinHandle = nil
                }
            }

            try proc.run()
            self.process = proc
            self.stdinHandle = inPipe.fileHandleForWriting
            self.logger.info("Started vaultcore pid=\(proc.processIdentifier) dataDir=\(self.dataDir, privacy: .public)")
        }
    }

    public func stop() {
        queue.sync {
            process?.terminate()
            process = nil
            stdinHandle = nil
            failAllPending(VaultCoreError.notRunning)
        }
    }

    private func failAllPending(_ error: Error) {
        let copy = pending
        pending.removeAll()
        for (_, cont) in copy {
            cont.resume(throwing: error)
        }
    }

    private func consumeStdout(_ chunk: Data) {
        stdoutBuffer.append(chunk)
        while let newlineIndex = stdoutBuffer.firstIndex(of: 0x0A) {
            let lineData = stdoutBuffer.subdata(in: stdoutBuffer.startIndex..<newlineIndex)
            stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...newlineIndex)
            guard !lineData.isEmpty else { continue }
            handleIncomingLine(lineData)
        }
    }

    private func handleIncomingLine(_ lineData: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: lineData, options: []),
              let dict = obj as? [String: Any] else {
            logger.error("Failed to decode RPC line of length \(lineData.count)")
            return
        }
        let id = (dict["id"] as? NSNumber)?.int64Value
        if let method = dict["method"] as? String, !method.isEmpty {
            let paramsData = dict["params"] != nil ? serializeJSONFragment(dict["params"]) : Data("{}".utf8)
            handleIncomingMethod(id: id, method: method, paramsData: paramsData)
            return
        }
        if let id = id, let cont = pending.removeValue(forKey: id) {
            if let errDict = dict["error"] as? [String: Any],
               let code = (errDict["code"] as? NSNumber)?.intValue,
               let message = errDict["message"] as? String {
                cont.resume(throwing: VaultCoreError.rpcFailure(code: code, message: message))
            } else {
                cont.resume(returning: serializeJSONFragment(dict["result"]))
            }
        }
    }

    private func handleIncomingMethod(id: Int64?, method: String, paramsData: Data) {
        switch method {
        case "event.vault_changed":
            if let status = try? decoder.decode(VaultStatus.self, from: paramsData) {
                let cb = onVaultChanged
                Task { @MainActor in cb?(status) }
            }
        case "auth.ssh_sign":
            guard let id = id, let req = try? decoder.decode(SSHAuthRequest.self, from: paramsData) else {
                sendErrorResponse(id: id, message: "invalid auth.ssh_sign payload")
                return
            }
            let handler = onSSHAuthRequest
            Task {
                let resp = await handler?(req) ?? AuthCallbackResponse(approved: false)
                self.sendResultResponse(id: id, result: resp)
            }
        case "auth.cli_request":
            guard let id = id, let req = try? decoder.decode(CLIAuthRequest.self, from: paramsData) else {
                sendErrorResponse(id: id, message: "invalid auth.cli_request payload")
                return
            }
            let handler = onCLIAuthRequest
            Task {
                let resp = await handler?(req) ?? AuthCallbackResponse(approved: false)
                self.sendResultResponse(id: id, result: resp)
            }
        default:
            if let id = id {
                sendErrorResponse(id: id, message: "unknown client method: \(method)")
            }
        }
    }

    private func sendRawJSON(_ data: Data) {
        guard let handle = stdinHandle else { return }
        var line = data
        line.append(0x0A)
        do {
            try handle.write(contentsOf: line)
        } catch {
            logger.error("Failed writing RPC message: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func sendResultResponse<T: Encodable>(id: Int64, result: T) {
        queue.async {
            guard let resultData = try? self.encoder.encode(result),
                  let resultStr = String(data: resultData, encoding: .utf8) else {
                self.sendErrorResponse(id: id, message: "failed to encode response")
                return
            }
            let json = "{\"id\":\(id),\"result\":\(resultStr)}"
            self.sendRawJSON(Data(json.utf8))
        }
    }

    private func sendErrorResponse(id: Int64?, message: String) {
        guard let id = id else { return }
        let msgJSON = (try? encoder.encode(message)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"error\""
        let json = "{\"id\":\(id),\"error\":{\"code\":-32001,\"message\":\(msgJSON)}}"
        sendRawJSON(Data(json.utf8))
    }

    public func call<Params: Encodable, Result: Decodable>(
        _ method: String,
        params: Params
    ) async throws -> Result {
        let paramData = try encoder.encode(params)
        let paramJSON = String(data: paramData, encoding: .utf8) ?? "{}"
        let methodJSON = String(data: try encoder.encode(method), encoding: .utf8) ?? "\"\""

        let rawResult: Data = try await withCheckedThrowingContinuation { cont in
            queue.async {
                guard self.stdinHandle != nil, self.process?.isRunning == true else {
                    cont.resume(throwing: VaultCoreError.notRunning)
                    return
                }
                self.nextID += 1
                let id = self.nextID
                self.pending[id] = cont
                let line = "{\"id\":\(id),\"method\":\(methodJSON),\"params\":\(paramJSON)}"
                self.sendRawJSON(Data(line.utf8))
            }
        }
        return try decoder.decode(Result.self, from: rawResult)
    }

    public func callEmpty<Result: Decodable>(_ method: String) async throws -> Result {
        try await call(method, params: [String: String]())
    }

    // MARK: - Typed Convenience API

    public func status() async throws -> VaultStatus {
        try await callEmpty("vault.status")
    }

    public func openVault(path: String, password: String, keyFilePath: String = "") async throws -> VaultStatus {
        struct Params: Encodable { let path: String; let password: String; let keyFilePath: String }
        return try await call("vault.open", params: Params(path: path, password: password, keyFilePath: keyFilePath))
    }

    public func createVault(
        path: String,
        password: String,
        keyFilePath: String = "",
        databaseName: String = "TermVault"
    ) async throws -> VaultStatus {
        struct Params: Encodable {
            let path: String
            let password: String
            let keyFilePath: String
            let databaseName: String
        }
        return try await call(
            "vault.create",
            params: Params(path: path, password: password, keyFilePath: keyFilePath, databaseName: databaseName)
        )
    }

    public func lockVault() async throws -> VaultStatus {
        try await callEmpty("vault.lock")
    }

    public func backupSnapshot(destination: String) async throws {
        struct Params: Encodable { let destination: String }
        struct OkResp: Decodable { let ok: Bool }
        let _: OkResp = try await call("vault.backup", params: Params(destination: destination))
    }

    public func mergeConflictFile(conflictPath: String) async throws -> MergeReport {
        struct Params: Encodable { let conflictPath: String }
        return try await call("vault.merge_file", params: Params(conflictPath: conflictPath))
    }

    public func listEntries(includeRecycleBin: Bool = false) async throws -> [EntrySummary] {
        struct Params: Encodable { let includeRecycleBin: Bool }
        return try await call("entries.list", params: Params(includeRecycleBin: includeRecycleBin))
    }

    public func getEntrySecret(uuid: String) async throws -> EntrySecret {
        struct Params: Encodable { let uuid: String }
        return try await call("entry.get_secret", params: Params(uuid: uuid))
    }

    public func getInjectionPlan(uuid: String, mode: String = "default") async throws -> InjectionPlan {
        struct Params: Encodable { let uuid: String; let mode: String }
        return try await call("entry.get_injection_plan", params: Params(uuid: uuid, mode: mode))
    }

    public func upsertPassword(_ payload: UpsertPasswordPayload) async throws -> EntrySummary {
        try await call("entry.upsert_password", params: payload)
    }

    public func upsertSSHKey(_ payload: UpsertSSHKeyPayload) async throws -> EntrySummary {
        try await call("entry.upsert_ssh_key", params: payload)
    }

    public func generateSSHKey(_ payload: GenerateSSHKeyPayload) async throws -> GenerateSSHKeyResult {
        try await call("entry.generate_ssh_key", params: payload)
    }

    public func getPublicKey(uuid: String) async throws -> PublicKeyInfo {
        struct Params: Encodable { let uuid: String }
        return try await call("entry.get_public_key", params: Params(uuid: uuid))
    }

    public func deleteEntry(uuid: String) async throws {
        struct Params: Encodable { let uuid: String }
        struct OkResp: Decodable { let ok: Bool }
        let _: OkResp = try await call("entry.delete", params: Params(uuid: uuid))
    }

    public func restoreEntry(uuid: String) async throws {
        struct Params: Encodable { let uuid: String }
        struct OkResp: Decodable { let ok: Bool }
        let _: OkResp = try await call("entry.restore", params: Params(uuid: uuid))
    }

    public func setSSHPolicy(_ policy: String) async throws {
        struct Params: Encodable { let policy: String }
        struct Resp: Decodable { let policy: String }
        let _: Resp = try await call("ssh.set_policy", params: Params(policy: policy))
    }

    public func setCLIPolicy(_ policy: String) async throws -> VaultStatus {
        struct Params: Encodable { let policy: String }
        return try await call("cli.set_policy", params: Params(policy: policy))
    }

    public func revokeCLISessions() async throws -> VaultStatus {
        try await callEmpty("cli.revoke_sessions")
    }
}
