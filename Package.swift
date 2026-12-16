// swift-tools-version:5.9

import PackageDescription

let package = Package(
    name: "SimiGoCore",
    platforms: [.macOS("15.0")],
    products: [
        .library(name: "SimiGoRuntimeContract", targets: ["SimiGoRuntimeContract"]),
        .library(name: "ExternalBrain", targets: ["ExternalBrain"]),
        .library(name: "SimiGoHTTPServer", targets: ["SimiGoHTTPServer"]),
        .executable(name: "simigo-headless", targets: ["SimiGoHeadlessEntry"]),
        .executable(name: "simigo-server", targets: ["SimiGoServerEntry"]),
        .executable(name: "simigo-tray", targets: ["SimiGoTrayEntry"])
    ],
    dependencies: [
        .package(path: "Packages/LOCALBCore"),
        .package(path: "Packages/CSQLite"),
        .package(path: "Packages/COpenSSL"),
        .package(path: "Packages/CSChannel"),
        // The export adapters (ChatGPT / AI Studio / DeepSeek / Markdown /
        // Codex / flat exports). The portable host imports through the same
        // adapters as the macOS app, so the rules live in one package.
        .package(path: "Packages/SimiGoCollection")
    ],
    targets: [
        .target(
            name: "SimiGoRuntimeContract",
            dependencies: [.product(name: "CSQLite", package: "CSQLite")],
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
            dependencies: [
                "SimiGoPlatformSockets",
                // The OS's TLS, and only where the socket listener is the
                // backend that terminates it: Linux (system OpenSSL) and
                // Windows (system SChannel through a C shim, because Swift's
                // WinSDK module has no sspi.h). Apple keeps Network.framework
                // TLS and links neither.
                .product(
                    name: "COpenSSL", package: "COpenSSL",
                    condition: .when(platforms: [.linux])),
                .product(
                    name: "CSChannel", package: "CSChannel",
                    condition: .when(platforms: [.windows]))
            ],
            path: "SimiGo",
            sources: [
                "Protocol/Transport/WireTransport.swift",
                "Protocol/Transport/SocketTransport.swift",
                "Protocol/Transport/PlatformTLS.swift",
            ]
        ),
        .testTarget(
            name: "SimiGoSocketTransportTests",
            dependencies: [
                "SimiGoSocketTransport", "SimiGoPlatformSockets",
                // The Windows TLS test builds its identity with the same
                // store the host uses (no OpenSSL C API there).
                .product(
                    name: "LOCALBCore", package: "LOCALBCore",
                    condition: .when(platforms: [.windows])),
                .product(
                    name: "CSChannel", package: "CSChannel",
                    condition: .when(platforms: [.windows]))
            ],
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
        // The HTTP/Wire server layer itself: the 13 wire seeds plus the portable
        // closure they name. It depends on the sibling root targets instead of
        // re-listing their files, so the symbols it reaches across modules are
        // `public`. Every Apple-only door inside these files is guarded; off
        // Apple the settlement authority, the Keychain and the TLS listener are
        // absent and their entry points fail closed.
        .target(
            name: "SimiGoHTTPServer",
            dependencies: [
                "SimiGoRuntimeContract",
                "ExternalBrain",
                "SimiGoInferenceHost",
                "SimiGoModelIdentity",
                "SimiGoSocketTransport",
                "SimiGoPlatformSockets",
                "SimiGoProcessSupport",
                .product(name: "SimiGoCollection", package: "SimiGoCollection"),
                .product(name: "LOCALBCore", package: "LOCALBCore"),
                // The Windows LAN listener builds its TLS context here
                // (`PortableHost`, `HTTPServer`), so the module must be
                // visible to this target for `canImport(CSChannel)`.
                .product(
                    name: "CSChannel", package: "CSChannel",
                    condition: .when(platforms: [.windows]))
            ],
            path: "SimiGo",
            sources: [
                "App/BackendSelection.swift",
                "App/Config.swift",
                "App/MultiFormatCollection.swift",
                "App/TopicSemanticCoordinator.swift",
                "App/TurnDigestScheduler.swift",
                "Headless/EngineInstaller.swift",
                "Headless/ModelInstaller.swift",
                "Headless/PortableCollection.swift",
                "Headless/PortableHost.swift",
                "Headless/PortableLocalEngine.swift",
                "Inference/Engine/CloudAPIRuntime.swift",
                "Inference/Engine/GGUFEngineClient.swift",
                "Inference/Memory/SessionCacheMetadata.swift",
                "Inference/Policy/LOCALBHostRuntime.swift",
                "Inference/Policy/LOCALBTransportPolicy.swift",
                "Inference/Policy/LifecycleGates.swift",
                "Inference/Policy/RequestBudget.swift",
                "Lifecycle/RuntimeLifecycle.swift",
                "Lifecycle/RuntimeTuning.swift",
                "Model/CloudAPIKeychainStore.swift",
                "Model/CloudAPIProfile.swift",
                "Model/FileSecretStore.swift",
                "Model/ModelContextWindow.swift",
                "Model/ModelHubCatalog.swift",
                "Model/ProducerIdentity.swift",
                "Observability/RuntimeLog.swift",
                "Observability/RuntimeStateReporter.swift",
                "Protocol/Context/AgentShapeProfile.swift",
                "Protocol/Context/DigestPrefixCompaction.swift",
                "Protocol/Context/IRAdapters.swift",
                "Protocol/Context/IRCanonical.swift",
                "Protocol/Context/IRNormalization.swift",
                "Protocol/Context/TurnLifecycle.swift",
                "Protocol/Context/VolatileElementSessions.swift",
                "Protocol/Continuation/BranchLifecycle.swift",
                "Protocol/Continuation/ContinuationAdmission.swift",
                "Protocol/Continuation/ContinuationSettlement.swift",
                "Protocol/Continuation/ContinuationSettlementAdapter.swift",
                "Protocol/Continuation/InformationTurnProducer.swift",
                "Protocol/Continuation/ManagedContinuationAdapter.swift",
                "Protocol/Continuation/ManagedContinuationEntry.swift",
                "Protocol/Continuation/SettlementEntry.swift",
                "Protocol/Continuation/SettlementEntryAdapter.swift",
                "Protocol/Transport/HTTPServer.swift",
                "Protocol/Transport/HTTPServerWireRelay.swift",
                "Protocol/Transport/NetworkTransport.swift",
                "Protocol/Wire/AnthropicMessagesStream.swift",
                "Protocol/Wire/ExternalResearch.swift",
                "Protocol/Wire/HTTPServerAnthropic.swift",
                "Protocol/Wire/HTTPServerChat.swift",
                "Protocol/Wire/HTTPServerCompletions.swift",
                "Protocol/Wire/HTTPServerManagement.swift",
                "Protocol/Wire/HTTPServerResponses.swift",
                "Protocol/Wire/HTTPServerTools.swift",
                "Protocol/Wire/ResponsesPassthrough.swift",
                "Protocol/Wire/StreamTokenFilter.swift",
                "System/EngineIdentityLedger.swift",
                "System/EnvPathHelpers.swift",
                "System/FileSHA256.swift",
            ],
            swiftSettings: [.define("SIMIGO_CORE_PACKAGE")]
        ),
        // The host entry is only the `main` shell; the wiring lives in
        // `PortableHost` so this target cannot grow a second copy of it.
        .executableTarget(
            name: "SimiGoServerEntry",
            dependencies: ["SimiGoHTTPServer"],
            path: "Packages/SimiGoServerEntry/Sources/SimiGoServerEntry",
            linkerSettings: [
                // The Linux package carries the Swift runtime beside the binary.
                .unsafeFlags(
                    ["-Xlinker", "-rpath", "-Xlinker", "$ORIGIN"],
                    .when(platforms: [.linux]))
            ]
        ),
        // The off-Apple shell: a tray + native settings window, shaped like the
        // macOS menu bar app. It is a launcher, not a second product — it reads
        // the port through `PortableHost` and writes the host's keys back into
        // the one `config.json`, never a second configuration path. The Win32
        // adapter is guarded to Windows; the plan and settings model compile
        // everywhere so a guard break fails on the Linux row too.
        .target(
            name: "SimiGoTray",
            dependencies: [
                "SimiGoHTTPServer", "SimiGoInferenceHost", "SimiGoRuntimeContract",
                // The LAN-mode health probe speaks TLS through the same layer
                // the listener terminates it with.
                "SimiGoSocketTransport",
            ],
            path: "Packages/SimiGoTray/Sources/SimiGoTray"
        ),
        .executableTarget(
            name: "SimiGoTrayEntry",
            dependencies: ["SimiGoTray"],
            path: "Packages/SimiGoTrayEntry/Sources/SimiGoTrayEntry",
            linkerSettings: [
                .linkedLibrary("user32", .when(platforms: [.windows])),
                .linkedLibrary("shell32", .when(platforms: [.windows])),
                // Same layout as simigo-server: runtime libs sit next to the tray.
                .unsafeFlags(
                    ["-Xlinker", "-rpath", "-Xlinker", "$ORIGIN"],
                    .when(platforms: [.linux])),
            ]
        ),
        .testTarget(
            name: "SimiGoTrayTests",
            dependencies: ["SimiGoTray"],
            path: "Packages/SimiGoTray/Tests/SimiGoTrayTests"
        ),
        .testTarget(
            name: "SimiGoHTTPServerTests",
            dependencies: [
                "SimiGoHTTPServer", "SimiGoInferenceHost", "SimiGoPlatformSockets",
                .product(name: "LOCALBCore", package: "LOCALBCore"),
                // The secure-mode test speaks TLS to the listener with the same
                // OpenSSL the listener terminates it with; Linux only.
                .product(
                    name: "COpenSSL", package: "COpenSSL",
                    condition: .when(platforms: [.linux])),
                .product(
                    name: "CSChannel", package: "CSChannel",
                    condition: .when(platforms: [.windows]))
            ],
            path: "Packages/SimiGoHTTPServer/Tests/SimiGoHTTPServerTests"
        ),
        .testTarget(
            name: "SimiGoRuntimeContractTests",
            dependencies: [
                "SimiGoRuntimeContract",
                .product(name: "CSQLite", package: "CSQLite"),
            ],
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
