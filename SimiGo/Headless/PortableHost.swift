#if SIMIGO_CORE_PACKAGE
import Foundation
import SimiGoRuntimeContract
import SimiGoInferenceHost

/// The off-Apple host: the wire layer on the socket listener, plaintext on
/// loopback, one optional llama.cpp child and the cloud models the operator
/// declared.
///
/// A model this host cannot serve is refused instead of answered under another
/// model's name: no route and no engine is a refusal, not a degradation.
public enum PortableHost {
    public static func run(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws {
        let (server, engine, summary) = try make(environment: environment)
        try server.start()
        print(summary)
        // `engine` stays alive through the closures the server holds.
        _ = engine
        while true {
            try await Task.sleep(for: .seconds(3600))
        }
    }

    /// Build the host without starting it. `engine` is started by the caller.
    static func make(
        environment: [String: String]
    ) throws -> (server: HTTPServer, engine: PortableLocalEngine?, summary: String) {
        let configuration = try Configuration(environment: environment)
        let engine = try configuration.engine.map { engine in
            try PortableLocalEngine(
                binary: engine.binary,
                modelPath: engine.modelPath,
                contextSize: engine.contextSize,
                gpuLayers: engine.gpuLayers)
        }
        let primary = engine == nil
            ? configuration.upstreams.first?.model ?? PortableLocalEngine.alias
            : PortableLocalEngine.alias
        let extraModels = configuration.upstreams
            .map(\.model)
            .filter { $0 != primary }
        let server = HTTPServer(
            port: configuration.port,
            modelId: primary,
            bonjourEnabled: false,
            generateHandler: { requestId, _, _, _, messages, tools, config,
                              onChunk, onToolCall, onReasoning in
                guard let engine else {
                    throw ServiceError.backendNotAvailable(
                        "\(primary) is not served by a local engine; relayed models are listed "
                            + "by their own upstream")
                }
                return try await engine.client.generate(
                    requestId: requestId, messages: messages, tools: tools,
                    config: config, onChunk: onChunk,
                    onToolCall: onToolCall, onReasoning: onReasoning)
            },
            forkBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("branch forks need a local engine")
            },
            deleteBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("branch deletes need a local engine")
            },
            listBranchesHandler: { _, _ in (live: [], checkpoints: []) },
            checkHealthHandler: { true },
            additionalModelEntriesProvider: { extraModels.map { ["id": $0] } },
            passthroughProfileProvider: { requested in
                configuration.upstreams.first { $0.model == requested }?.route
            })
        server.listenerBackend = .socket
        server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
        let cloud = configuration.upstreams
            .map { "\($0.model) via \($0.route.profile.baseURL)" }
        let local = engine == nil ? [] : ["\(PortableLocalEngine.alias) via llama.cpp"]
        let summary = "simigo-server listening on http://127.0.0.1:\(configuration.port) "
            + "(" + (local + cloud).joined(separator: ", ") + ")"
        return (server, engine, summary)
    }

    struct Configuration: Sendable {
        struct Upstream: Sendable {
            let model: String
            let route: PassthroughRoute
        }
        struct Engine: Sendable {
            let binary: String
            let modelPath: String
            let contextSize: Int
            let gpuLayers: Int
        }

        let port: Int
        let upstreams: [Upstream]
        let engine: Engine?

        init(environment: [String: String]) throws {
            func value(_ name: String) -> String {
                environment[name]?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }

            let engineModel = value("SIMIGO_ENGINE_GGUF")
            if !engineModel.isEmpty {
                let binary = value("SIMIGO_ENGINE_BIN").isEmpty
                    ? Self.defaultEngineBinary
                    : value("SIMIGO_ENGINE_BIN")
                guard FileManager.default.isExecutableFile(atPath: binary) else {
                    throw ServiceError.backendNotAvailable(
                        "the local engine binary is not executable: \(binary)")
                }
                guard FileManager.default.fileExists(atPath: engineModel) else {
                    throw ServiceError.backendNotAvailable(
                        "the local model file does not exist: \(engineModel)")
                }
                let context = Int(value("SIMIGO_ENGINE_CTX")) ?? 8192
                let layers = Int(value("SIMIGO_ENGINE_NGL")) ?? 99
                self.engine = Engine(
                    binary: binary, modelPath: engineModel,
                    contextSize: max(1024, context), gpuLayers: max(0, layers))
            } else {
                self.engine = nil
            }

            var upstreams: [Upstream] = []
            let table = value("SIMIGO_UPSTREAMS")
            if !table.isEmpty {
                upstreams = try Self.parseUpstreams(table)
            } else if !value("SIMIGO_UPSTREAM_BASE_URL").isEmpty
                        || !value("SIMIGO_UPSTREAM_MODEL").isEmpty {
                upstreams = [try Self.upstream(
                    baseURL: value("SIMIGO_UPSTREAM_BASE_URL"),
                    model: value("SIMIGO_UPSTREAM_MODEL"),
                    apiKey: value("SIMIGO_UPSTREAM_API_KEY"),
                    wire: value("SIMIGO_UPSTREAM_WIRE"))]
            }
            guard !upstreams.isEmpty || self.engine != nil else {
                throw ServiceError.backendNotAvailable(
                    "declare SIMIGO_UPSTREAMS (or SIMIGO_UPSTREAM_BASE_URL and "
                        + "SIMIGO_UPSTREAM_MODEL) and/or SIMIGO_ENGINE_GGUF")
            }
            var seen: Set<String> = []
            for upstream in upstreams {
                guard seen.insert(upstream.model).inserted else {
                    throw ServiceError.backendNotAvailable(
                        "two upstreams declare the same model: \(upstream.model)")
                }
            }
            self.upstreams = upstreams

            let rawPort = value("SIMIGO_HTTP_PORT")
            let port = rawPort.isEmpty ? InferenceNodeDefaults.apiPort : Int(rawPort) ?? 0
            guard (1...65535).contains(port) else {
                throw ServiceError.backendNotAvailable("SIMIGO_HTTP_PORT must be in 1...65535")
            }
            self.port = port
        }

        /// `SIMIGO_UPSTREAMS` is a JSON array, or `@/path/to/table.json`. Each
        /// entry: {"base_url", "model", "api_key", "wire"?}.
        private static func parseUpstreams(_ raw: String) throws -> [Upstream] {
            let text: String
            if raw.hasPrefix("@") {
                let path = String(raw.dropFirst())
                guard let file = try? String(contentsOfFile: path, encoding: .utf8) else {
                    throw ServiceError.backendNotAvailable(
                        "cannot read the upstream table: \(path)")
                }
                text = file
            } else {
                text = raw
            }
            guard let list = try? JSONSerialization.jsonObject(with: Data(text.utf8))
                as? [[String: Any]] else {
                throw ServiceError.backendNotAvailable(
                    "SIMIGO_UPSTREAMS must be a JSON array of objects")
            }
            return try list.map { entry in
                try upstream(
                    baseURL: (entry["base_url"] as? String ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    model: (entry["model"] as? String ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    apiKey: (entry["api_key"] as? String ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    wire: (entry["wire"] as? String ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        private static func upstream(
            baseURL: String, model: String, apiKey: String, wire: String
        ) throws -> Upstream {
            guard !baseURL.isEmpty, !model.isEmpty, !apiKey.isEmpty else {
                throw ServiceError.backendNotAvailable(
                    "an upstream needs base_url, model and api_key")
            }
            let profile = CloudAPIProfile(
                baseURL: baseURL, model: model,
                wire: CloudAPIProfile.Wire(rawValue: wire.lowercased()) ?? .chat)
            // The profile owns the upstream trust rule: HTTPS, or plain HTTP on
            // loopback only. The host does not restate it.
            try profile.validate()
            return Upstream(
                model: model,
                route: PassthroughRoute(profile: profile, apiKey: apiKey))
        }

        private static var defaultEngineBinary: String {
            #if os(Windows)
            return ManagedPaths.bin.appendingPathComponent("llama-server.exe").path
            #else
            return ManagedPaths.bin.appendingPathComponent("llama-server").path
            #endif
        }
    }
}
#endif
