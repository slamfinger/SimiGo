import Foundation
import XCTest
import LOCALBCore
import VeriCarryRuntimeContract

@testable import VeriCarry

final class SocketTransportHTTPTests: XCTestCase {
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
            modelId: "socket-transport-test-model",
            bonjourEnabled: false,
            generateHandler: { _, _, _, _, _, _, _, onChunk, _, _ in
                onChunk("socket reply text")
                return GenerationResult(text: "socket reply text", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, target in
                SessionCacheMetadata(
                    storageKey: "socket/\(target)",
                    modelId: "socket-transport-test-model",
                    savedAt: Date(),
                    history: []
                )
            },
            deleteBranchHandler: { _, _, _, _ in
                BranchDeletionOutcome(
                    deletedBranch: "",
                    hadLiveSession: false,
                    generation: 1,
                    remainingLiveBranches: [],
                )
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true }
        )
        server.listenerBackend = .socket
        server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
        try server.start()
        defer { server.stop() }

        let baseURL = URL(string: "http://127.0.0.1:\(port)")!
        let (modelsData, modelsResponse) = try await URLSession.shared.data(
            from: baseURL.appendingPathComponent("v1/models")
        )
        XCTAssertEqual((modelsResponse as? HTTPURLResponse)?.statusCode, 200)
        // The list publishes the alias the host resolves at load, not this
        // server's `modelId` (owner ruling: only `local` is published).
        let models = try XCTUnwrap(
            JSONSerialization.jsonObject(with: modelsData) as? [String: Any]
        )
        let identifiers = (models["data"] as? [[String: Any]])?.compactMap { $0["id"] as? String }
        XCTAssertEqual(identifiers?.first, "local")

        var request = URLRequest(url: baseURL.appendingPathComponent("v1/chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // The IS answer cache keys on the question, so each run asks its own.
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "socket-transport-test-model",
            "messages": [["role": "user", "content": "hello \(UUID().uuidString)"]],
            "stream": false,
        ])
        let (replyData, replyResponse) = try await URLSession.shared.data(for: request)
        let replyBody = String(decoding: replyData, as: UTF8.self)
        XCTAssertEqual((replyResponse as? HTTPURLResponse)?.statusCode, 200, replyBody)
        XCTAssertTrue(replyBody.contains("socket reply text"), replyBody)
    }
}
