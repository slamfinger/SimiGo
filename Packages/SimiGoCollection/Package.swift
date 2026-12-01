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
        // Session hooks for the Codex client. Same reason: one-shot, not linked
        // into the app. Written in Swift so no hook depends on an external
        // interpreter or on files outside the product.
        .executable(name: "simigo-hook", targets: ["SimigoHook"]),
    ],
    targets: [
        .target(name: "SimiGoCollection"),
        .executableTarget(name: "QoderTurns", dependencies: ["SimiGoCollection"]),
        .executableTarget(name: "SimigoHook", dependencies: ["SimiGoCollection"]),
        .testTarget(
            name: "SimiGoCollectionTests",
            dependencies: ["SimiGoCollection"]
        ),
    ]
)
