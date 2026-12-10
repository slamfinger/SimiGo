// swift-tools-version:5.9

import PackageDescription

/// MLX-free package for the Qoder transcript collection bridge.
///
/// Kept out of SimiGoRuntime so `swift test` on the collector never compiles
/// the MLX research targets; that toolchain path has its own compiler issues
/// unrelated to this code.
let package = Package(
    name: "SimiGoCollection",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "SimiGoCollection", targets: ["SimiGoCollection"]),
        // One-shot per-file turn dump, used by the Qoder SessionEnd hook.
        // Not linked into the app: the app tails a root, it never needs this.
        .executable(name: "simigo-qoder-turns", targets: ["QoderTurns"]),
    ],
    dependencies: [
        // CryptoKit does not exist off Apple. swift-crypto's `Crypto` module is
        // the same API (and on Apple it is backed by CryptoKit).
        .package(url: "https://github.com/apple/swift-crypto.git", from: "4.0.0"),
    ],
    targets: [
        .target(
            name: "SimiGoCollection",
            dependencies: [.product(name: "Crypto", package: "swift-crypto")]
        ),
        .executableTarget(name: "QoderTurns", dependencies: ["SimiGoCollection"]),
        .testTarget(
            name: "SimiGoCollectionTests",
            dependencies: ["SimiGoCollection"]
        ),
    ]
)
