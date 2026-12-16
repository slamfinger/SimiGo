import Foundation
import XCTest

@testable import VeriCarryRuntimeContract

/// Issue #389: external material lands as a settled object with provenance,
/// adds no chat row, and a later turn can retrieve and cite it.
final class ExternalMaterialStorageTests: XCTestCase {
    private var scratch: [URL] = []

    override func tearDown() {
        for url in scratch {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(
                    at: URL(fileURLWithPath: url.path + suffix))
            }
        }
        scratch = []
        super.tearDown()
    }

    private func open() throws -> ESISDatabase {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-external-\(UUID().uuidString).sqlite3")
        scratch.append(url)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        return db
    }

    func testExternalMaterialIsStoredRetrievableAndAddsNoChatRows() throws {
        let db = try open()
        defer { db.close() }

        let settlementID = try db.recordExternalMaterial(
            question: "量子计算 最新进展",
            answer: "量子计算纠错取得进展，见 https://example.com/q",
            sources: [
                ExternalMaterialSource(
                    url: "https://example.com/q", title: "Quantum",
                    fetchedAt: Date(timeIntervalSince1970: 1_800_000_000)),
            ],
            endpoint: "http://127.0.0.1:8787/v1/research",
            identity: "codex",
            taskID: "thread-1")

        XCTAssertEqual(
            try db.count("chat_messages"), 0,
            "the external call and its answer must not enter chat history")
        let receipt = try XCTUnwrap(db.settlementReceipt(settlementID))
        let payload = String(decoding: receipt.payload, as: UTF8.self)
        XCTAssertTrue(payload.contains("source_kind=external-web"))
        XCTAssertTrue(payload.contains("https://example.com/q"))
        XCTAssertTrue(payload.contains("endpoint=http://127.0.0.1:8787/v1/research"))
        XCTAssertTrue(payload.contains("identity=codex"))
        XCTAssertTrue(payload.contains("received_at="))
        XCTAssertNil(
            try db.settlementSummary(settlementID: settlementID),
            "external material must not be stored as a judgment")

        let loop = InformationLoop(database: db)
        let resolution = try loop.resolve(.init(query: "量子计算 最新进展"))
        XCTAssertTrue(
            resolution.hits.contains {
                $0.kind == "object" && $0.lineText.contains("example.com/q")
            },
            "a later turn must find the material as an unjudged fact body")
        XCTAssertTrue(loop.contextBlock(resolution).contains("example.com/q"))
        XCTAssertFalse(
            resolution.hits.contains { $0.itemID.contains(settlementID) },
            "external material must not be citable as a settlement summary")
    }
}
