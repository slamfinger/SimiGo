import Foundation
#if SIMIGO_CORE_PACKAGE
import SimiGoInferenceHost
#endif

/// The off-Apple host: the wire layer on the socket listener, plaintext on
/// loopback, with the configured cloud model relayed verbatim to the upstream
/// that declared its wire.
///
/// There is no local engine here, so a request for any other model fails closed
/// instead of being answered under the cloud model's name.
public enum PortableHost {
    public static func run(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws {
        let configuration = try Configuration(environment: environment)
        let profile = configuration.profile
        let route = PassthroughRoute(profile: profile, apiKey: configuration.apiKey)
        let server = HTTPServer(
            port: configuration.port,
            modelId: profile.model,
            bonjourEnabled: false,
            generateHandler: { _, _, _, _, _, _, _, _, _, _ in
                throw ServiceError.backendNotAvailable(
                    "this host relays cloud models only; \(profile.model) is served by its upstream")
            },
            forkBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("branch forks need a local engine")
            },
            deleteBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("branch deletes need a local engine")
            },
            listBranchesHandler: { _, _ in (live: [], checkpoints: []) },
            checkHealthHandler: { true },
            passthroughProfileProvider: { requested in
                requested == profile.model ? route : nil
            })
        server.listenerBackend = .socket
        server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
        try server.start()
        print("simigo-server listening on http://127.0.0.1:\(configuration.port) "
            + "(model \(profile.model) via \(profile.baseURL))")
        while true {
            try await Task.sleep(for: .seconds(3600))
        }
    }

    private struct Configuration {
        let port: Int
        let profile: CloudAPIProfile
        let apiKey: String

        init(environment: [String: String]) throws {
            func value(_ name: String) -> String {
                environment[name]?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            let baseURL = value("SIMIGO_UPSTREAM_BASE_URL")
            let model = value("SIMIGO_UPSTREAM_MODEL")
            let apiKey = value("SIMIGO_UPSTREAM_API_KEY")
            guard !baseURL.isEmpty, !model.isEmpty else {
                throw ServiceError.backendNotAvailable(
                    "SIMIGO_UPSTREAM_BASE_URL and SIMIGO_UPSTREAM_MODEL are required")
            }
            guard !apiKey.isEmpty else {
                throw ServiceError.backendNotAvailable("SIMIGO_UPSTREAM_API_KEY is required")
            }
            let wire = CloudAPIProfile.Wire(
                rawValue: value("SIMIGO_UPSTREAM_WIRE").lowercased()) ?? .chat
            let profile = CloudAPIProfile(baseURL: baseURL, model: model, wire: wire)
            // The profile owns the upstream trust rule: HTTPS, or plain HTTP on
            // loopback only. The host does not restate it.
            try profile.validate()

            let rawPort = value("SIMIGO_HTTP_PORT")
            let port = rawPort.isEmpty ? InferenceNodeDefaults.apiPort : Int(rawPort) ?? 0
            guard (1...65535).contains(port) else {
                throw ServiceError.backendNotAvailable("SIMIGO_HTTP_PORT must be in 1...65535")
            }
            self.port = port
            self.profile = profile
            self.apiKey = apiKey
        }
    }
}