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
        // The same sqlite3 module map the runtime contract uses. Apple's
        // `SQLite3` module does not exist off Apple, and a second shim here
        // would be a second header to keep in step.
        .package(path: "../CSQLite"),
        // CryptoKit does not exist off Apple. swift-crypto's `Crypto` module is
        // the same API (and on Apple it is backed by CryptoKit).
        .package(url: "https://github.com/apple/swift-crypto.git", from: "4.0.0"),
    ],
    targets: [
        .target(
            name: "SimiGoCollection",
            dependencies: [
                .product(name: "CSQLite", package: "CSQLite"),
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            // The module map only names the C API; the library is linked here,
            // as the runtime contract does.
            linkerSettings: [
                .linkedLibrary("sqlite3", .when(platforms: [.macOS, .linux])),
                .linkedLibrary("winsqlite3", .when(platforms: [.windows])),
            ]
        ),
        .executableTarget(name: "QoderTurns", dependencies: ["SimiGoCollection"]),
        .testTarget(
            name: "SimiGoCollectionTests",
            dependencies: [
                "SimiGoCollection",
                .product(name: "CSQLite", package: "CSQLite"),
            ]
        ),
    ]
)
