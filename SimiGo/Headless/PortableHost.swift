#if SIMIGO_CORE_PACKAGE
import Foundation
#if canImport(Darwin) || os(Linux)
import Dispatch
#endif
import SimiGoRuntimeContract
import SimiGoInferenceHost
import SimiGoProcessSupport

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
        // A host killed without the chance to stop its child leaves
        // llama-server holding the weights; the next start would run beside it.
        // Clear those before this host's own engine exists.
        if let engine {
            await EngineOrphanSweep.sweep(
                executables: [engine.binary],
                trace: { RuntimeTraceLogger.shared.trace($0) })
        }
        // The local lane is a child process, not a lazy connect: a host that
        // never starts it answers `local` with a refused socket. Start it
        // first, and stop it if the listener cannot come up.
        try await engine?.start()
        do {
            try server.start()
        } catch {
            await engine?.stop()
            throw error
        }
        print(summary)
        // `engine` stays alive through the closures the server holds.
        _ = engine
        #if canImport(Darwin) || os(Linux)
        // No shell above this host: SIGINT/SIGTERM must take the child with
        // it, or the next start finds a llama-server still holding the RAM.
        let (stop, signalSources) = stopSignals()
        for await _ in stop { break }
        _ = signalSources
        await engine?.stop()
        server.stop()
        #else
        while true {
            try await Task.sleep(for: .seconds(3600))
        }
        #endif
    }

    #if canImport(Darwin) || os(Linux)
    /// SIGINT and SIGTERM end the host. The sources are returned so the caller
    /// keeps them alive; a released signal source stops delivering.
    private static func stopSignals() -> (AsyncStream<Void>, [DispatchSourceSignal]) {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        var sources: [DispatchSourceSignal] = []
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { continuation.yield() }
            source.resume()
            sources.append(source)
        }
        return (stream, sources)
    }
    #endif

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
            listBranchesHandler: { _, _ in [] },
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
                        "the local engine binary is not executable: \(binary) "
                            + "(run `simigo-server --install-engine` for the pinned build, "
                            + "or set SIMIGO_ENGINE_BIN)")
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
                // `local` is this host's own alias. With an engine it names the
                // child; an upstream with that name would be listed once and
                // relayed by a route the alias resolution never reaches.
                if self.engine != nil, upstream.model == PortableLocalEngine.alias {
                    throw ServiceError.backendNotAvailable(
                        "an upstream cannot be named \(PortableLocalEngine.alias): "
                            + "that is the local engine's alias")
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
            let parsedWire: CloudAPIProfile.Wire
            if wire.isEmpty {
                parsedWire = .chat
            } else if let declared = CloudAPIProfile.Wire(rawValue: wire.lowercased()) {
                parsedWire = declared
            } else {
                let known = CloudAPIProfile.Wire.allCases
                    .map(\.rawValue).joined(separator: ", ")
                throw ServiceError.backendNotAvailable(
                    "unknown upstream wire \"\(wire)\"; use one of: \(known)")
            }
            let profile = CloudAPIProfile(
                baseURL: baseURL, model: model,
                wire: parsedWire)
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
