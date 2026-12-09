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

#if os(Windows)
if ProcessInfo.processInfo.environment["SIMIGO_DIAG_WINSQLITE"] == "1" {
    print("WINSQLITE-INCLUDE=\(ProcessInfo.processInfo.environment["INCLUDE"] ?? "<nil>")"
        + " flags=\(windowsSQLiteCFlags.count)")
}
#endif

let package = Package(
    name: "SimiGoCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SimiGoRuntimeContract", targets: ["SimiGoRuntimeContract"]),
        .library(name: "ExternalBrain", targets: ["ExternalBrain"]),
        .executable(name: "simigo-headless", targets: ["SimiGoHeadless"])
    ],
    targets: [
        .target(
            name: "CSQLite",
            path: "Packages/SimiGoRuntime/Sources/CSQLite",
            publicHeadersPath: ".",
            cSettings: windowsSQLiteCFlags.isEmpty
                ? [] : [.unsafeFlags(windowsSQLiteCFlags)]
        ),
        .target(
            name: "SimiGoRuntimeContract",
            dependencies: ["CSQLite"],
            path: "Packages/SimiGoRuntime/Sources/SimiGoRuntimeContract",
            resources: [.copy("Resources/segmentation")],
            swiftSettings: windowsSQLiteImportFlags.isEmpty
                ? [] : [.unsafeFlags(windowsSQLiteImportFlags)],
            linkerSettings: [
                .linkedLibrary("sqlite3", .when(platforms: [.macOS, .linux])),
                .linkedLibrary("winsqlite3", .when(platforms: [.windows]))
            ]
        ),
        .target(
            name: "ExternalBrain",
            path: "Packages/SimiGoRuntime/Sources/ExternalBrain"
        ),
        .target(
            name: "SimiGoPlatformSockets",
            path: "SimiGo/System",
            exclude: [
                "Detector.swift", "EngineIdentityLedger.swift", "EngineOrphanSweep.swift",
                "EnvManager.swift", "ProcessInspection.swift", "ProcessRunner.swift", "ProcessTermination.swift",
                "Service.swift",
            ],
            sources: ["PlatformSockets.swift"],
            linkerSettings: [
                .linkedLibrary("ws2_32", .when(platforms: [.windows]))
            ]
        ),
        .testTarget(
            name: "SimiGoPlatformSocketsTests",
            dependencies: ["SimiGoPlatformSockets"],
            path: "Packages/SimiGoPlatformSockets/Tests/SimiGoPlatformSocketsTests"
        ),
        .target(
            name: "SimiGoProcessSupport",
            path: "SimiGo/System",
            exclude: [
                "Detector.swift", "EngineIdentityLedger.swift",
                "EnvManager.swift", "PlatformSockets.swift", "Service.swift",
            ],
            sources: [
                "EngineOrphanSweep.swift", "ProcessInspection.swift",
                "ProcessRunner.swift", "ProcessTermination.swift",
            ]
        ),
        .testTarget(
            name: "SimiGoProcessSupportTests",
            dependencies: ["SimiGoPlatformSockets", "SimiGoProcessSupport"],
            path: "Packages/SimiGoProcessSupport/Tests/SimiGoProcessSupportTests"
        ),
        .target(
            name: "SimiGoInferenceHost",
            dependencies: ["SimiGoRuntimeContract", "SimiGoProcessSupport"],
            path: "SimiGo",
            sources: [
                "Inference/Policy/RuntimeHost.swift",
                "Model/InferenceNodeCore.swift",
                "Model/ModelTypes.swift",
                "Observability/TraceLogger.swift",
                "System/BackendConfig.swift",
            ],
            // This target is the host without the macOS wire layer: no
            // `HTTPServer`, so `Runtime.gatewayBackend` has no type to name,
            // and the process helpers are a module rather than same-target files.
            swiftSettings: [.define("SIMIGO_CORE_PACKAGE")]
        ),
        .testTarget(
            name: "SimiGoInferenceHostTests",
            dependencies: ["SimiGoInferenceHost"],
            path: "Packages/SimiGoInferenceHost/Tests/SimiGoInferenceHostTests"
        ),
        .testTarget(
            name: "SimiGoRuntimeContractTests",
            dependencies: ["SimiGoRuntimeContract", "CSQLite"],
            path: "Packages/SimiGoRuntime/Tests/SimiGoRuntimeContractTests",
            swiftSettings: windowsSQLiteImportFlags.isEmpty
                ? [] : [.unsafeFlags(windowsSQLiteImportFlags)]
        ),
        .testTarget(
            name: "ExternalBrainTests",
            dependencies: ["ExternalBrain"],
            path: "Packages/SimiGoRuntime/Tests/ExternalBrainTests"
        ),
        .executableTarget(
            name: "SimiGoHeadless",
            dependencies: ["SimiGoPlatformSockets"],
            path: "Packages/SimiGoHeadless/Sources/SimiGoHeadless"
        ),
        .testTarget(
            name: "SimiGoHeadlessTests",
            dependencies: ["SimiGoHeadless"],
            path: "Packages/SimiGoHeadless/Tests/SimiGoHeadlessTests"
        )
    ]
)
