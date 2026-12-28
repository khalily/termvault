import Foundation

public struct ManagedSSHKey: Codable, Identifiable, Sendable, Equatable {
    public let uuid: String
    public let title: String
    public let comment: String
    public let format: String
    public let fingerprint: String
    public let blobBase64: String

    public var id: String { uuid }
}

public struct VaultStatus: Codable, Sendable, Equatable {
    public let unlocked: Bool
    public let vaultPath: String
    public let databaseName: String
    public let totalCount: Int
    public let passwordCount: Int
    public let sshKeyCount: Int
    public let managedKeys: [ManagedSSHKey]?
    public let sshPolicy: String
    public let sshSocketPath: String
    public let cliPolicy: String?
    public let cliActiveSessions: Int?
    public let cliSocketPath: String
    public let publicKeyCache: String

    public var effectiveCLIPolicy: String { cliPolicy ?? "always" }
    public var activeCLISessionCount: Int { cliActiveSessions ?? 0 }
}

public struct EntrySummary: Codable, Identifiable, Sendable, Equatable, Hashable {
    public let uuid: String
    public let kind: String // "terminal_password" | "ssh_key"
    public let title: String
    public let username: String
    public let url: String
    public let tags: [String]?
    public let groupName: String
    public let favorite: Bool
    public let inRecycleBin: Bool
    public let hasTOTP: Bool
    public let autoTypeSequence: String
    public let sshAttachment: String?
    public let sshAddAtOpen: Bool
    public let sshRemoveAtClose: Bool
    public let sshConfirm: Bool
    public let lastModified: String?
    public let historyCount: Int

    public var id: String { uuid }
    public var isSSHKey: Bool { kind == "ssh_key" }
    public var tagList: [String] { tags ?? [] }
}

public struct TOTPCode: Codable, Sendable, Equatable {
    public let value: String
    public let remainingSeconds: Int
    public let period: Int
}

public struct EntrySecret: Codable, Sendable, Equatable {
    public let uuid: String
    public let kind: String
    public let title: String
    public let username: String
    public let url: String
    public let tags: [String]?
    public let groupName: String
    public let favorite: Bool
    public let inRecycleBin: Bool
    public let hasTOTP: Bool
    public let autoTypeSequence: String
    public let sshAttachment: String?
    public let sshAddAtOpen: Bool
    public let sshRemoveAtClose: Bool
    public let sshConfirm: Bool
    public let historyCount: Int
    public let password: String
    public let notes: String
    public let totpURI: String?
    public let totp: TOTPCode?
    public let customFields: [String: String]?
}

public struct InjectionStep: Codable, Sendable, Equatable {
    public let type: String // "text" | "enter" | "tab" | "delay"
    public let value: String?
    public let delayMS: Int?
}

public struct InjectionPlan: Codable, Sendable, Equatable {
    public let steps: [InjectionStep]?
    public let title: String
}

public struct SSHAuthRequest: Codable, Identifiable, Sendable, Equatable {
    public let keyUUID: String
    public let keyTitle: String
    public let fingerprint: String
    public let callerPID: Int
    public let callerExecPath: String?
    public let callerCommand: String
    public let callerChain: [String]?
    public let callerApp: String
    public let vaultLocked: Bool

    public var id: String { "\(keyUUID)-\(callerPID)-\(fingerprint)" }
}

public struct CLIAuthRequest: Codable, Identifiable, Sendable, Equatable {
    public let command: String
    public let actionSummary: String
    public let targetTitle: String?
    public let targetRef: String?
    public let field: String?
    public let callerPID: Int
    public let callerExecPath: String
    public let callerCommand: String
    public let callerChain: [String]?
    public let callerApp: String?
    public let hasTTY: Bool
    public let vaultLocked: Bool
    public let policy: String

    public var id: String { "\(command)-\(callerPID)-\(targetRef ?? "")-\(field ?? "")" }
}

public struct AuthCallbackResponse: Codable, Sendable {
    public let approved: Bool
    public let vaultPath: String?
    public let masterPassword: String?
    public let keyFilePath: String?
    public let rememberPolicy: String?

    public init(
        approved: Bool,
        vaultPath: String? = nil,
        masterPassword: String? = nil,
        keyFilePath: String? = nil,
        rememberPolicy: String? = nil
    ) {
        self.approved = approved
        self.vaultPath = vaultPath
        self.masterPassword = masterPassword
        self.keyFilePath = keyFilePath
        self.rememberPolicy = rememberPolicy
    }
}

public struct PublicKeyInfo: Codable, Sendable {
    public let authorized: String
    public let fingerprint: String
    public let format: String
}

public struct GenerateSSHKeyResult: Codable, Sendable {
    public let entry: EntrySummary
    public let publicKey: String
    public let fingerprint: String
    public let algorithm: String
}

public struct MergeReport: Codable, Sendable {
    public let added: Int
    public let updated: Int
    public let conflictsPreserved: Int
    public let unchanged: Int
}

public struct UpsertPasswordPayload: Encodable, Sendable {
    public let uuid: String
    public let title: String
    public let username: String
    public let password: String
    public let url: String
    public let notes: String
    public let tags: [String]
    public let totpURI: String
    public let autoTypeSequence: String
    public let favorite: Bool
}

public struct UpsertSSHKeyPayload: Encodable, Sendable {
    public let uuid: String
    public let title: String
    public let username: String
    public let url: String
    public let notes: String
    public let tags: [String]
    public let attachmentName: String
    public let privateKeyPEM: String
    public let passphrase: String
    public let favorite: Bool
    public let addAtOpen: Bool
    public let removeAtClose: Bool
    public let confirmBeforeUse: Bool
}

public struct GenerateSSHKeyPayload: Encodable, Sendable {
    public let title: String
    public let username: String
    public let url: String
    public let notes: String
    public let tags: [String]
    public let keyType: String
    public let comment: String
    public let passphrase: String
    public let favorite: Bool
    public let addAtOpen: Bool
    public let removeAtClose: Bool
    public let confirmBeforeUse: Bool
}

public enum TerminalSafetyState: Equatable, Sendable {
    case safePasswordPrompt(terminalTitle: String)
    case remoteRawSession(terminalTitle: String, command: String)
    case plainEchoBlocked(terminalTitle: String, command: String)
    case unknown(reason: String)

    public var allowsDirectInjection: Bool {
        switch self {
        case .safePasswordPrompt, .remoteRawSession:
            return true
        case .plainEchoBlocked, .unknown:
            return false
        }
    }
}

public struct GhosttyTerminalInfo: Equatable, Sendable {
    public let id: String
    public let name: String
    public let tty: String
    public let pid: Int32
    public let safety: TerminalSafetyState
    public let foregroundCommand: String
    public let tmuxPaneID: String?
    public let appBundleID: String
    public let appPID: pid_t
    public let promptHint: String?

    public init(
        id: String,
        name: String,
        tty: String,
        pid: Int32,
        safety: TerminalSafetyState,
        foregroundCommand: String,
        tmuxPaneID: String? = nil,
        appBundleID: String = "com.mitchellh.ghostty",
        appPID: pid_t = 0,
        promptHint: String? = nil
    ) {
        self.id = id
        self.name = name
        self.tty = tty
        self.pid = pid
        self.safety = safety
        self.foregroundCommand = foregroundCommand
        self.tmuxPaneID = tmuxPaneID
        self.appBundleID = appBundleID
        self.appPID = appPID
        self.promptHint = promptHint
    }
}
