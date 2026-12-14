import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import SimiGoInferenceHost
import SimiGoPlatformSockets
import SimiGoRuntimeContract
@testable import SimiGoHTTPServer

/// One request through the wire layer as a non-Apple host runs it: the socket
/// listener, plaintext on loopback, a model list and a served completion.
final class PortableHostRequestTests: XCTestCase {
    /// Two declared upstreams: both are listed, and a request for the second one
    /// reaches the second one — the route table decides by model id, not by
    /// position.
    func testTwoUpstreamsAreListedAndRouted() async throws {
        let a = try startStub(model: "stub-a", reply: "reply-from-a")
        defer { a.server.stop() }
        let b = try startStub(model: "stub-b", reply: "reply-from-b")
        defer { b.server.stop() }

        let hostPort = try reservePort()
        let built = try PortableHost.make(environment: try isolatedEnvironment([
            "SIMIGO_HTTP_PORT": "\(hostPort)",
            "SIMIGO_UPSTREAMS": """
            [{"base_url":"http://127.0.0.1:\(a.port)/v1","model":"stub-a","api_key":"k-a"},
             {"base_url":"http://127.0.0.1:\(b.port)/v1","model":"stub-b","api_key":"k-b"}]
            """,
        ]))
        try built.server.start()
        defer { built.server.stop() }

        let baseURL = URL(string: "http://127.0.0.1:\(hostPort)")!
        let (modelsData, _) = try await URLSession.shared.data(
            from: baseURL.appendingPathComponent("v1/models"))
        let models = try XCTUnwrap(
            JSONSerialization.jsonObject(with: modelsData) as? [String: Any])
        let identifiers = Set(
            (models["data"] as? [[String: Any]])?
                .compactMap { $0["id"] as? String } ?? [])
        // The listener reports itself as `local` (what actually serves) plus the
        // extra declared models; `local` resolves to this host's own model.
        XCTAssertEqual(identifiers, ["local", "stub-b"], "\(identifiers)")

        var request = URLRequest(url: baseURL.appendingPathComponent("v1/chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // The IS answer cache keys on the question, so each run asks its own.
        let question = "hello \(UUID().uuidString)"
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "local",
            "messages": [["role": "user", "content": question]],
            "stream": false,
        ])
        let (replyData, replyResponse) = try await URLSession.shared.data(for: request)
        let body = String(data: replyData, encoding: .utf8) ?? ""
        XCTAssertEqual((replyResponse as? HTTPURLResponse)?.statusCode, 200, body)
        let reply = try XCTUnwrap(
            JSONSerialization.jsonObject(with: replyData) as? [String: Any])
        let choices = reply["choices"] as? [[String: Any]]
        let message = choices?.first?["message"] as? [String: Any]
        XCTAssertEqual(message?["content"] as? String, "reply-from-a", body + " | " + built.summary)

        // The second upstream is reached by its own name.
        var localRequest = request
        localRequest.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "stub-b",
            "messages": [["role": "user", "content": "hello \(UUID().uuidString)"]],
            "stream": false,
        ])
        let (localData, localResponse) = try await URLSession.shared.data(for: localRequest)
        let localBody = String(data: localData, encoding: .utf8) ?? ""
        XCTAssertEqual((localResponse as? HTTPURLResponse)?.statusCode, 200, localBody)
        let localJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: localData) as? [String: Any])
        let localMessage = (localJSON["choices"] as? [[String: Any]])?
            .first?["message"] as? [String: Any]
        XCTAssertEqual(localMessage?["content"] as? String, "reply-from-b")
    }

    func testSocketListenerServesModelsAndChatCompletion() async throws {
        let reservation = try PlatformSockets.listen(port: 0)
        guard let port = PlatformSockets.port(of: reservation) else {
            PlatformSockets.close(reservation)
            XCTFail("Could not reserve a local port")
            return
        }
        PlatformSockets.close(reservation)

        let server = HTTPServer(
            port: Int(port),
            modelId: "portable-test-model",
            bonjourEnabled: false,
            generateHandler: { _, _, _, _, _, _, _, onChunk, _, _ in
                onChunk("portable reply text")
                return GenerationResult(
                    text: "portable reply text", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage on this host")
            },
            deleteBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage on this host")
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true })
        server.listenerBackend = .socket
        server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
        try server.start()
        defer { server.stop() }

        let baseURL = URL(string: "http://127.0.0.1:\(port)")!
        let (modelsData, modelsResponse) = try await URLSession.shared.data(
            from: baseURL.appendingPathComponent("v1/models"))
        XCTAssertEqual((modelsResponse as? HTTPURLResponse)?.statusCode, 200)
        let models = try XCTUnwrap(
            JSONSerialization.jsonObject(with: modelsData) as? [String: Any])
        let identifiers = (models["data"] as? [[String: Any]])?
            .compactMap { $0["id"] as? String }
        XCTAssertEqual(identifiers?.first, "local")

        var request = URLRequest(url: baseURL.appendingPathComponent("v1/chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "portable-test-model",
            "messages": [["role": "user", "content": "hello \(UUID().uuidString)"]],
            "stream": false,
        ])
        let (replyData, replyResponse) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((replyResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(
            String(decoding: replyData, as: UTF8.self).contains("portable reply text"),
            String(decoding: replyData, as: UTF8.self))
    }

    /// Neither an engine nor an upstream: the host still starts as the
    /// information-space listener. Nothing here touches the database — the
    /// `/v1/simigo/*` routes open it at request time, and their writes belong
    /// to the product, not to a unit test.
    func testNoModelHostStartsAsTheInformationSpaceListener() async throws {
        let port = try reservePort()
        let built = try PortableHost.make(environment: try isolatedEnvironment([
            "SIMIGO_HTTP_PORT": "\(port)",
        ]))
        XCTAssertNil(built.engine)
        XCTAssertTrue(
            built.summary.contains("no model; information space only"),
            built.summary)
        try built.server.start()
        defer { built.server.stop() }

        let baseURL = URL(string: "http://127.0.0.1:\(port)")!
        let (modelsData, _) = try await URLSession.shared.data(
            from: baseURL.appendingPathComponent("v1/models"))
        let models = try XCTUnwrap(
            JSONSerialization.jsonObject(with: modelsData) as? [String: Any])
        let identifiers = (models["data"] as? [[String: Any]])?
            .compactMap { $0["id"] as? String }
        // The same name the app publishes when nothing is loaded: `local`.
        XCTAssertEqual(identifiers, [ModelRouteID.localAlias], "\(identifiers ?? [])")
    }

    /// The local lane: a real llama.cpp child, a real model, one completion.
    /// Opt-in because it needs a GGUF file and an engine binary on the machine.
    func testLocalEngineServesWhenConfigured() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let model = environment["SIMIGO_ENGINE_GGUF_TEST"], !model.isEmpty else {
            throw XCTSkip("set SIMIGO_ENGINE_GGUF_TEST to a .gguf path to run the engine")
        }
        let port = try reservePort()
        let built = try PortableHost.make(environment: try isolatedEnvironment([
            "SIMIGO_HTTP_PORT": "\(port)",
            "SIMIGO_ENGINE_GGUF": model,
            "SIMIGO_ENGINE_CTX": "4096",
            "SIMIGO_ENGINE_NGL": "99",
        ]))
        let engine = try XCTUnwrap(built.engine)
        try await engine.start()
        addTeardownBlock { await engine.stop() }
        try built.server.start()
        defer { built.server.stop() }

        var request = URLRequest(
            url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "local",
            "messages": [["role": "user", "content": "Say OK and nothing else."]],
            "max_tokens": 8,
            "stream": false,
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        let body = String(data: data, encoding: .utf8) ?? ""
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, body)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let content = (json["choices"] as? [[String: Any]])?
            .first?["message"] as? [String: Any]
        let text = content?["content"] as? String ?? ""
        XCTAssertFalse(text.isEmpty, body)
        // A cached answer would prove the route, not the engine.
        let simigo = json["simigo"] as? [String: Any]
        XCTAssertNotEqual(simigo?["answer_reuse"] as? Bool, true, body)
    }

    /// A wire name this host cannot speak is refused at startup: silently
    /// treating a typo as Chat Completions would send an Anthropic body to a
    /// provider that cannot read it.
    func testUnknownUpstreamWireIsRefused() throws {
        XCTAssertThrowsError(
            try PortableHost.make(environment: try isolatedEnvironment([
                "SIMIGO_UPSTREAMS": """
                [{"base_url":"http://127.0.0.1:9/v1","model":"stub",
                  "api_key":"k","wire":"respons"}]
                """,
            ]))
        ) { error in
            XCTAssertTrue("\(error)".contains("unknown upstream wire"), "\(error)")
        }
    }

    /// `local` is the host's alias. With an engine it names the child, so an
    /// upstream with that name would never be reached by its own route.
    func testUpstreamCannotTakeTheLocalAliasWhenAnEngineIsConfigured() throws {
        let model = FileManager.default.temporaryDirectory
            .appendingPathComponent("alias-\(UUID().uuidString).gguf")
        XCTAssertTrue(FileManager.default.createFile(
            atPath: model.path, contents: Data()))
        defer { try? FileManager.default.removeItem(at: model) }

        XCTAssertThrowsError(
            try PortableHost.make(environment: try isolatedEnvironment([
                "SIMIGO_ENGINE_GGUF": model.path,
                // The test runner itself: an executable on every lane.
                "SIMIGO_ENGINE_BIN": CommandLine.arguments[0],
                "SIMIGO_UPSTREAMS": """
                [{"base_url":"http://127.0.0.1:9/v1","model":"local","api_key":"k"}]
                """,
            ]))
        ) { error in
            XCTAssertTrue("\(error)".contains("cannot be named local"), "\(error)")
        }
    }

    private func reservePort() throws -> Int {
        let reservation = try PlatformSockets.listen(port: 0)
        guard let port = PlatformSockets.port(of: reservation) else {
            PlatformSockets.close(reservation)
            throw XCTSkip("could not reserve a local port")
        }
        PlatformSockets.close(reservation)
        return Int(port)
    }

    /// A host built in-process must not read the invoking user's `~/.simigo`.
    /// The config file and the default engine path both hang off the managed
    /// root, so a test that omits `SIMIGO_HOME` would be shaped by whatever the
    /// developer happens to have installed.
    private func isolatedEnvironment(_ entries: [String: String]) throws -> [String: String] {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("portable-host-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        var environment = entries
        environment["SIMIGO_HOME"] = root.path
        return environment
    }

    private func startStub(
        model: String, reply: String
    ) throws -> (server: HTTPServer, port: Int) {
        let port = try reservePort()
        let server = HTTPServer(
            port: port,
            modelId: model,
            bonjourEnabled: false,
            generateHandler: { _, _, _, _, _, _, _, onChunk, _, _ in
                onChunk(reply)
                return GenerationResult(text: reply, usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage on this stub")
            },
            deleteBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage on this stub")
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true })
        server.listenerBackend = .socket
        server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
        try server.start()
        return (server, port)
    }
}
