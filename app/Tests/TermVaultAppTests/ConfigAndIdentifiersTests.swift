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
}
