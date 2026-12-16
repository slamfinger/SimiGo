import Foundation
import ExternalBrain
import VeriCarryRuntimeContract

/// Product wiring for the external information source (#389).
///
/// The module is opt-in: without a configured gateway URL the tool is not even
/// listed, and nothing in the core imports `ExternalBrain`. The stored material
/// is a settlement whose payload names `source_kind=external-web`; no chat row
/// is written for either the question or the answer.
enum ExternalResearch {
    struct Configuration {
        let baseURL: URL
        let token: String
    }

    static var isConfigured: Bool { configuration() != nil }

    /// Environment first, then `~/.vericarry/external-brain.json`
    /// (`{"base_url": "...", "token": "..."}`).
    static func configuration() -> Configuration? {
        let environment = ProcessInfo.processInfo.environment
        var base = environment["VERICARRY_GATEWAY_URL"]
        var token = environment["VERICARRY_GATEWAY_TOKEN"]
        if base == nil || token == nil {
            let file = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".vericarry/external-brain.json")
            if let data = try? Data(contentsOf: file),
               let object = try? JSONSerialization.jsonObject(with: data)
                    as? [String: Any] {
                base = base ?? object["base_url"] as? String
                token = token ?? object["token"] as? String
            }
        }
        guard let base, let url = URL(string: base),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              ["127.0.0.1", "::1", "localhost"].contains(host),
              let token, !token.trimmingCharacters(in: .whitespaces).isEmpty
        else { return nil }
        return Configuration(baseURL: url, token: token)
    }

    static let toolDefinition: [String: Any] = [
        "name": "vericarry_external_research",
        "description":
            "Ask the web one question through the configured local gateway and "
            + "store the answer with its verified sources in the information "
            + "space as `source_kind=external-web`. Takes up to about 90 "
            + "seconds. The result is candidate external material (L2) with a "
            + "sealed provenance receipt, never local generation evidence; "
            + "later turns cite its fact body. Call it only when the "
            + "information space cannot answer and the question needs current "
            + "public facts.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "query": ["type": "string"],
                "max_sources": ["type": "integer"],
            ],
            "required": ["query"],
        ],
    ]

    static func run(
        arguments: [String: Any], databaseURL: URL, clientIdentityID: String?
    ) throws -> [String: Any] {
        guard let configuration = configuration() else {
            throw HTTPServer.InformationToolError.invalidArguments(
                "vericarry_external_research is not configured")
        }
        guard let query = arguments["query"] as? String,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw HTTPServer.InformationToolError.invalidArguments("query is required")
        }
        var maxSources = 5
        if let value = arguments["max_sources"] {
            guard let number = value as? Int, (1...10).contains(number) else {
                throw HTTPServer.InformationToolError.invalidArguments(
                    "max_sources must be an integer from 1 to 10")
            }
            maxSources = number
        }

        let source = GatewayExternalSource(configuration: .init(
            baseURL: configuration.baseURL,
            token: configuration.token,
            maxSources: maxSources))
        let material = try source.querySynchronously(query)
        let sources = material.citations.map {
            ExternalMaterialSource(
                url: $0.url, title: $0.title, fetchedAt: $0.fetchedAt)
        }
        let db = try HTTPServer.openESISDatabase(databaseURL)
        defer { db.close() }
        let settlementID = try db.recordExternalMaterial(
            question: material.provenance.query,
            answer: material.text,
            sources: sources,
            endpoint: material.provenance.endpoint,
            identity: material.provenance.executionIdentity,
            taskID: material.provenance.taskID,
            settledAt: material.provenance.receivedAt,
            requestedAt: material.provenance.requestedAt)
        return [
            "settlement_id": settlementID,
            "answer": material.text,
            "sources": material.citations.map { citation -> [String: Any] in
                [
                    "url": citation.url,
                    "title": citation.title,
                    "fetched_at": ISO8601DateFormatter().string(from: citation.fetchedAt),
                ]
            },
            "source_kind": "external-web",
            "client_identity_id": clientIdentityID ?? "",
        ]
    }
}
