// swift-tools-version:5.9

import Foundation
import PackageDescription

// `winsqlite3.h` ships in the Windows SDK, which Clang does not search by
// default; the MSVC environment exposes the directories in `INCLUDE`.
// The C target and the Swift importer want the flag in different spellings.
let windowsSQLiteCFlags: [String] = {
    #if os(Windows)
    return (ProcessInfo.processInfo.environment["INCLUDE"] ?? "")
        .split(separator: ";")
        .filter { !$0.isEmpty }
        .map { "-I\($0)" }
    #else
    return []
    #endif
}()

let windowsSQLiteImportFlags: [String] =
    windowsSQLiteCFlags.flatMap { ["-Xcc", $0] }

/// Standalone runtime package consumed by the public SimiGo app.
///
/// This package intentionally contains only the Runtime Contract and the
/// Runtime/Backend implementation required to build the public app. Research
/// evidence, experiment executables, and research-only tests remain separate.
let package = Package(
    name: "SimiGoRuntime",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "SimiGo2Experimental", targets: ["SimiGo2Experimental"]),
        .library(name: "SimiGoRuntimeContract", targets: ["SimiGoRuntimeContract"]),
        // The external information source (#389) is a separate, zero-dependency
        // module. The runtime-contract package does not import it; the app
        // shell wires it, and without gateway configuration the tool is not listed.
        .library(name: "ExternalBrain", targets: ["ExternalBrain"]),
    ],
    dependencies: [
        .package(url: "https://github.com/slamfinger/mlx-swift", revision: "7cfb117f4dbda72f5b8c97a9e1393b729657030c"),
        .package(
            url: "https://github.com/slamfinger/mlx-swift-lm.git",
            revision: "86e0c63ce15793531b366ecd86f0691d68fcd7be"
        ),
        .package(url: "https://github.com/huggingface/swift-transformers.git", from: "1.3.3"),
    ],
    targets: [
        .target(
            name: "CSQLite",
            path: "Sources/CSQLite",
            publicHeadersPath: ".",
            cSettings: windowsSQLiteCFlags.isEmpty
                ? [] : [.unsafeFlags(windowsSQLiteCFlags)]
        ),
        .target(
            name: "SimiGoRuntimeContract",
            dependencies: ["CSQLite"],
            // The segmentation word lists are data, not code: replacing them
            // must not require a rebuild of the algorithm.
            resources: [.copy("Resources/segmentation")],
            swiftSettings: windowsSQLiteImportFlags.isEmpty
                ? [] : [.unsafeFlags(windowsSQLiteImportFlags)],
            linkerSettings: [
                .linkedLibrary("sqlite3", .when(platforms: [.macOS, .linux])),
                .linkedLibrary("winsqlite3", .when(platforms: [.windows]))
            ]
        ),
        .target(
            name: "SimiGo2Experimental",
            dependencies: [
                "SimiGoRuntimeContract",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers"),
                .product(name: "MLXNN", package: "mlx-swift")
            ]
        ),
        .target(
            name: "ExternalBrain"
        ),
        .testTarget(
            name: "SimiGoRuntimeContractTests",
            dependencies: ["SimiGoRuntimeContract", "CSQLite"],
            swiftSettings: windowsSQLiteImportFlags.isEmpty
                ? [] : [.unsafeFlags(windowsSQLiteImportFlags)]
        ),
        .testTarget(
            name: "ExternalBrainTests",
            dependencies: ["ExternalBrain"]
        ),
        .testTarget(
            name: "SimiGo2ExperimentalTests",
            dependencies: [
                "SimiGo2Experimental",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            ]
        ),
    ]
)
