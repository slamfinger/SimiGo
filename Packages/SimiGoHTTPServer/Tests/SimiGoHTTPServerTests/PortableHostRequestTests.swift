import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import SimiGoInferenceHost
import SimiGoPlatformSockets
@testable import SimiGoHTTPServer

/// One request through the wire layer as a non-Apple host runs it: the socket
/// listener, plaintext on loopback, a model list and a served completion.
final class PortableHostRequestTests: XCTestCase {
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
            listBranchesHandler: { _, _ in (live: [], checkpoints: []) },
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
            "messages": [["role": "user", "content": "hello"]],
            "stream": false,
        ])
        let (replyData, replyResponse) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((replyResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: replyData, as: UTF8.self).contains("portable reply text"))
    }
}