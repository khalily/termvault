// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TermVaultApp",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "TermVault", targets: ["TermVaultApp"])
    ],
    targets: [
        .target(
            name: "TermVaultCore",
            path: "Sources/TermVaultCore",
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("Security"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "TermVaultApp",
            dependencies: ["TermVaultCore"],
            path: "Sources/TermVaultApp"
        ),
        .testTarget(
            name: "TermVaultAppTests",
            dependencies: ["TermVaultCore"],
            path: "Tests/TermVaultAppTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
