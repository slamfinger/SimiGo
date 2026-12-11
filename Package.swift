// swift-tools-version:5.9

import PackageDescription

let package = Package(
    name: "SimiGoCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SimiGoRuntimeContract", targets: ["SimiGoRuntimeContract"]),
        .library(name: "ExternalBrain", targets: ["ExternalBrain"]),
        .executable(name: "simigo-headless", targets: ["SimiGoHeadlessEntry"])
    ],
    targets: [
        .target(
            name: "CSQLite",
            path: "Packages/SimiGoRuntime/Sources/CSQLite",
            publicHeadersPath: "."
        ),
        .target(
            name: "SimiGoRuntimeContract",
            dependencies: ["CSQLite"],
            path: "Packages/SimiGoRuntime/Sources/SimiGoRuntimeContract",
            resources: [.copy("Resources/segmentation")],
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
        .target(
            // The second transport: no Network, no AppKit. The app target only
            // reaches it on Apple platforms, so this slice is what makes the
            // Windows and Linux lanes compile it.
            name: "SimiGoSocketTransport",
            dependencies: ["SimiGoPlatformSockets"],
            path: "SimiGo",
            sources: [
                "Protocol/Transport/WireTransport.swift",
                "Protocol/Transport/SocketTransport.swift",
            ]
        ),
        .testTarget(
            name: "SimiGoSocketTransportTests",
            dependencies: ["SimiGoSocketTransport", "SimiGoPlatformSockets"],
            path: "Packages/SimiGoSocketTransport/Tests/SimiGoSocketTransportTests"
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
                "Inference/Policy/ToolGovernance.swift",
                "Inference/Policy/RuntimeHost.swift",
                "Model/InferenceNodeCore.swift",
                "Model/ModelTypes.swift",
                // The request's value types (`JSONValue`, `ParsedToolCall`).
                // Off Apple their JSON bridge is unproven: `JSONValue.any`
                // tells a boolean from 0 / 1 by a CoreFoundation type id.
                "Model/TypesBridge.swift",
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
        // Model content identity: pure Foundation + Crypto + the libc gate, so
        // the Windows and Linux lanes compile and hash through the same code
        // the app runs. No shell, no AppKit, no wire layer.
        .target(
            name: "SimiGoModelIdentity",
            dependencies: ["SimiGoRuntimeContract"],
            path: "SimiGo",
            sources: ["Model/GGUFModelIdentity.swift"],
            swiftSettings: [.define("SIMIGO_CORE_PACKAGE")]
        ),
        .testTarget(
            name: "SimiGoModelIdentityTests",
            dependencies: ["SimiGoModelIdentity", "SimiGoRuntimeContract"],
            path: "Packages/SimiGoModelIdentity/Tests/SimiGoModelIdentityTests"
        ),
        .testTarget(
            name: "SimiGoRuntimeContractTests",
            dependencies: ["SimiGoRuntimeContract", "CSQLite"],
            path: "Packages/SimiGoRuntime/Tests/SimiGoRuntimeContractTests"
        ),
        .testTarget(
            name: "ExternalBrainTests",
            dependencies: ["ExternalBrain"],
            path: "Packages/SimiGoRuntime/Tests/ExternalBrainTests"
        ),
        // The relay lives in a library so the tests link it without pulling in
        // an entry point; the executable is only the `main` shell. On Windows a
        // test bundle that links an executable target fails with `duplicate
        // symbol: main`.
        .target(
            name: "SimiGoHeadless",
            dependencies: ["SimiGoPlatformSockets"],
            path: "Packages/SimiGoHeadless/Sources/SimiGoHeadless"
        ),
        .executableTarget(
            name: "SimiGoHeadlessEntry",
            dependencies: ["SimiGoHeadless"],
            path: "Packages/SimiGoHeadless/Sources/SimiGoHeadlessEntry"
        ),
        .testTarget(
            name: "SimiGoHeadlessTests",
            dependencies: ["SimiGoHeadless"],
            path: "Packages/SimiGoHeadless/Tests/SimiGoHeadlessTests"
        )
    ]
)
