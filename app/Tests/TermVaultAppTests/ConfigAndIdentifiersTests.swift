import Foundation
import XCTest
@testable import TermVaultCore

final class ConfigAndIdentifiersTests: XCTestCase {
    func testDefaultAndResolvedBundleIdentifiers() {
        XCTAssertEqual(TermVaultIdentifiers.defaultBundleID, "io.termvault.app")
        XCTAssertEqual(TermVaultIdentifiers.resolveBundleID(bundleIdentifier: nil), "io.termvault.app")
        XCTAssertEqual(TermVaultIdentifiers.resolveBundleID(bundleIdentifier: ""), "io.termvault.app")
        XCTAssertEqual(TermVaultIdentifiers.resolveBundleID(bundleIdentifier: "com.apple.dt.xctest.tool"), "io.termvault.app")
        XCTAssertEqual(TermVaultIdentifiers.resolveBundleID(bundleIdentifier: "org.custom.termvault"), "org.custom.termvault")
        XCTAssertEqual(TermVaultIdentifiers.keychainService, "io.termvault.app.masterkey")
        XCTAssertEqual(TermVaultIdentifiers.queueLabel("rpc"), "io.termvault.app.rpc")
    }

    func testResolveDefaultVaultPathHonorsEnvOverrideAndFallback() {
        let home = URL(fileURLWithPath: "/tmp/test-home", isDirectory: true)

        let overridden = ICloudVaultCoordinator.resolveDefaultVaultPath(
            env: ["TERMVAULT_VAULT_PATH": "  /tmp/custom/vault.kdbx  "],
            homeDir: home
        )
        XCTAssertEqual(overridden, "/tmp/custom/vault.kdbx")

        let blankFallback = ICloudVaultCoordinator.resolveDefaultVaultPath(
            env: ["TERMVAULT_VAULT_PATH": "   "],
            homeDir: home
        )
        XCTAssertEqual(
            blankFallback,
            "/tmp/test-home/Library/Mobile Documents/com~apple~CloudDocs/Vault/terminal.kdbx"
        )

        let unsetFallback = ICloudVaultCoordinator.resolveDefaultVaultPath(
            env: [:],
            homeDir: home
        )
        XCTAssertEqual(
            unsetFallback,
            "/tmp/test-home/Library/Mobile Documents/com~apple~CloudDocs/Vault/terminal.kdbx"
        )
    }

    func testTmuxCandidatePathsPrioritizesPathEnvAndDeduplicates() {
        let paths = TTYInspector.tmuxCandidatePaths(
            pathEnv: "/custom/bin::/opt/homebrew/bin:/custom/bin",
            homeDir: "/tmp/test-home"
        )
        XCTAssertEqual(paths, [
            "/custom/bin/tmux",
            "/opt/homebrew/bin/tmux",
            "/usr/local/bin/tmux",
            "/tmp/test-home/.tmux/bin/tmux"
        ])
    }

    func testResolveDataDirHonorsEnvOverrideAndFallback() {
        let home = URL(fileURLWithPath: "/tmp/test-home", isDirectory: true)

        let overridden = TermVaultIdentifiers.resolveDataDir(
            env: ["TERMVAULT_DATA_DIR": "  /tmp/custom/termvault-data  "],
            homeDir: home
        )
        XCTAssertEqual(overridden, "/tmp/custom/termvault-data")

        let blankFallback = TermVaultIdentifiers.resolveDataDir(
            env: ["TERMVAULT_DATA_DIR": "   "],
            homeDir: home
        )
        XCTAssertEqual(blankFallback, "/tmp/test-home/Library/Application Support/TermVault")

        let unsetFallback = TermVaultIdentifiers.resolveDataDir(
            env: [:],
            homeDir: home
        )
        XCTAssertEqual(unsetFallback, "/tmp/test-home/Library/Application Support/TermVault")
    }

    func testResolveInitialVaultPathPrioritizesEnvOverSavedDefaults() {
        let home = URL(fileURLWithPath: "/tmp/test-home", isDirectory: true)

        let envWins = ICloudVaultCoordinator.resolveInitialVaultPath(
            env: ["TERMVAULT_VAULT_PATH": "  /tmp/e2e/fixture.kdbx  "],
            savedVaultPath: "/tmp/saved/terminal.kdbx",
            homeDir: home
        )
        XCTAssertEqual(envWins, "/tmp/e2e/fixture.kdbx")

        let savedUsedWhenEnvUnset = ICloudVaultCoordinator.resolveInitialVaultPath(
            env: [:],
            savedVaultPath: "/tmp/saved/terminal.kdbx",
            homeDir: home
        )
        XCTAssertEqual(savedUsedWhenEnvUnset, "/tmp/saved/terminal.kdbx")

        let savedUsedWhenEnvBlank = ICloudVaultCoordinator.resolveInitialVaultPath(
            env: ["TERMVAULT_VAULT_PATH": "   "],
            savedVaultPath: "  /tmp/saved/terminal.kdbx  ",
            homeDir: home
        )
        XCTAssertEqual(savedUsedWhenEnvBlank, "/tmp/saved/terminal.kdbx")

        let fallback = ICloudVaultCoordinator.resolveInitialVaultPath(
            env: [:],
            savedVaultPath: "   ",
            homeDir: home
        )
        XCTAssertEqual(
            fallback,
            "/tmp/test-home/Library/Mobile Documents/com~apple~CloudDocs/Vault/terminal.kdbx"
        )
    }

    func testHotKeyDisabledEnvFlag() {
        for truthy in ["1", "true", "TRUE", "yes", "  Yes  "] {
            XCTAssertTrue(AppModel.isHotKeyDisabled(env: ["TERMVAULT_DISABLE_HOTKEY": truthy]), "expected true for \(truthy)")
        }
        for falsy in ["", "0", "false", "no", "random"] {
            XCTAssertFalse(AppModel.isHotKeyDisabled(env: ["TERMVAULT_DISABLE_HOTKEY": falsy]), "expected false for \(falsy)")
        }
        XCTAssertFalse(AppModel.isHotKeyDisabled(env: [:]))
    }

    func testResolveCreateDefaultVaultPathHandlesEnvICloudAndLocalFallback() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tv-create-default-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        // Env override always wins
        XCTAssertEqual(
            ICloudVaultCoordinator.resolveCreateDefaultVaultPath(
                env: ["TERMVAULT_VAULT_PATH": "  /tmp/override/new.kdbx  "],
                homeDir: tempRoot
            ),
            "/tmp/override/new.kdbx"
        )

        // Without iCloud directory -> Documents/TermVault/terminal.kdbx
        XCTAssertEqual(
            ICloudVaultCoordinator.resolveCreateDefaultVaultPath(env: [:], homeDir: tempRoot),
            tempRoot.appendingPathComponent("Documents/TermVault/terminal.kdbx").path
        )

        // With iCloud directory -> Vault/terminal.kdbx inside CloudDocs
        let iCloudDir = tempRoot.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        try fm.createDirectory(at: iCloudDir, withIntermediateDirectories: true)
        XCTAssertEqual(
            ICloudVaultCoordinator.resolveCreateDefaultVaultPath(env: [:], homeDir: tempRoot),
            iCloudDir.appendingPathComponent("Vault/terminal.kdbx").path
        )
    }

    func testCreateVaultValidatorCases() {
        XCTAssertNotNil(CreateVaultValidator.validate(path: "   ", password: "pw", confirmPassword: "pw", fileExists: false))
        XCTAssertNotNil(CreateVaultValidator.validate(path: "/tmp/vault.txt", password: "pw", confirmPassword: "pw", fileExists: false))
        XCTAssertNotNil(CreateVaultValidator.validate(path: "/tmp/vault.kdbx", password: "pw", confirmPassword: "pw", fileExists: true))
        XCTAssertNotNil(CreateVaultValidator.validate(path: "/tmp/vault.kdbx", password: "", confirmPassword: "", fileExists: false))
        XCTAssertNotNil(CreateVaultValidator.validate(path: "/tmp/vault.kdbx", password: "pw1", confirmPassword: "pw2", fileExists: false))
        XCTAssertNil(CreateVaultValidator.validate(path: "/tmp/vault.KDBX", password: "pw", confirmPassword: "pw", fileExists: false))
    }

    func testInitialSSHAndCLIPolicyDefaultsAndPreservation() {
        // Fresh installs default to "always" for both SSH Agent (A2) and tv CLI (A1).
        XCTAssertEqual(AppModel.resolveInitialSSHPolicy(saved: nil), "always")
        XCTAssertEqual(AppModel.resolveInitialSSHPolicy(saved: ""), "always")
        XCTAssertEqual(AppModel.resolveInitialSSHPolicy(saved: "invalid"), "always")
        XCTAssertEqual(AppModel.resolveInitialCLIPolicy(saved: nil), "always")
        XCTAssertEqual(AppModel.resolveInitialCLIPolicy(saved: ""), "always")
        XCTAssertEqual(AppModel.resolveInitialCLIPolicy(saved: "unknown"), "always")

        // Existing saved user preferences are preserved.
        XCTAssertEqual(AppModel.resolveInitialSSHPolicy(saved: "session"), "session")
        XCTAssertEqual(AppModel.resolveInitialSSHPolicy(saved: "always"), "always")
        XCTAssertEqual(AppModel.resolveInitialCLIPolicy(saved: "disabled"), "disabled")
        XCTAssertEqual(AppModel.resolveInitialCLIPolicy(saved: "tty_session"), "tty_session")
        XCTAssertEqual(AppModel.resolveInitialCLIPolicy(saved: "always"), "always")
    }
}
