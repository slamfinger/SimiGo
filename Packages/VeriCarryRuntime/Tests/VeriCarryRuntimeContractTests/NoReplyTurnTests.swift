import Foundation
import XCTest
@testable import VeriCarryRuntimeContract

/// A round the client asked for and got nothing back from: a skipped retry, a
/// cancelled generation, a detached client. Owner decision 2026-12-01 — the
/// cause is not distinguished, the round is recorded NOW rather than whenever a
/// retry arrives, what stands in for it is the empty digest, and it must never
/// be served later as a settled answer.
final class NoReplyTurnTests: XCTestCase {

    private func tempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-no-reply-\(UUID().uuidString)-\(name).sqlite3")
    }

    private func cleanup(_ url: URL) {
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            try? fm.removeItem(at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    private func open(_ name: String) throws -> (URL, ESISDatabase) {
        let url = tempURL(name)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        return (url, db)
    }

    func testNoReplyTurnAdvancesTheLedgerWithAnEmptyDigest() throws {
        let (url, db) = try open("records")
        defer { db.close(); cleanup(url) }
        let sessionID = "s"
        let question = "这次生成被取消，没有回复"
        let requestID = "req-cancelled"
        let userID = try db.appendChatMessage(
            sessionID: sessionID, role: "user", content: question,
            model: nil, createdAt: Date(), requestID: requestID)
        XCTAssertTrue(try db.closePendingChatTurn(
            sessionID: sessionID, userMessageID: userID, terminal: .cancelled))

        let turnIndex = try db.recordNoReplyTurn(
            sessionID: sessionID, userMessageID: userID, requestID: requestID,
            question: question, model: "local:m")

        XCTAssertEqual(turnIndex, 1, "the round is recorded now, not on a later retry")
        XCTAssertEqual(try db.turnLedger(sessionID: sessionID).highest, 1)
        let digest = try XCTUnwrap(try db.turnDigest(sessionID: sessionID, turnIndex: 1))
        XCTAssertEqual(digest.digest, "", "empty is the stand-in for a round with no reply")
        XCTAssertEqual(digest.keywords, [])
        // The empty assistant row is what pairs the question, so the anchor
        // table sees the round instead of a phantom ledger row.
        let hashes = try db.turnSourceHashes(sessionID: sessionID)
        XCTAssertEqual(hashes[1]?.answer, TurnDigestText.sourceSHA256(""))
        // Nothing was settled: a round with no reply answers no demand.
        XCTAssertEqual(try db.scalarCount("SELECT COUNT(*) FROM information_advancements;"), 0)
    }

    func testNoReplyTurnIsIdempotent() throws {
        let (url, db) = try open("idempotent")
        defer { db.close(); cleanup(url) }
        let requestID = "req-detached"
        let userID = try db.appendChatMessage(
            sessionID: "s", role: "user", content: "被中断",
            model: nil, createdAt: Date(), requestID: requestID)
        _ = try db.closePendingChatTurn(
            sessionID: "s", userMessageID: userID, terminal: .detached)

        XCTAssertEqual(try db.recordNoReplyTurn(
            sessionID: "s", userMessageID: userID, requestID: requestID,
            question: "被中断", model: nil), 1)
        XCTAssertNil(try db.recordNoReplyTurn(
            sessionID: "s", userMessageID: userID, requestID: requestID,
            question: "被中断", model: nil), "a second call must not add a second round")
        XCTAssertEqual(try db.turnLedger(sessionID: "s").highest, 1)
    }

    func testRecordTurnDigestStillRejectsAnEmptyDigestByDefault() throws {
        let (url, db) = try open("strict")
        defer { db.close(); cleanup(url) }
        XCTAssertThrowsError(
            try db.recordTurnDigest(sessionID: "s", turnIndex: 1, digest: "", keywords: ""),
            "only the no-reply path may write an empty digest")
    }
}
