import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// E3: one idempotency key identifies "the same submission", not "this slot may take any body".
///
/// Incident archetype (2026-11-14, in real use): t54's assistant body was first written as the
/// literal `$(cat /tmp/reply54.txt)`; resubmitting the real body, the old code returned the
/// existing row with no conflict or new content. That incident is pinned as a regression here.
final class ExternalTurnCorrectionTests: XCTestCase {

    private func tempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-correction-\(UUID().uuidString)-\(name).sqlite3")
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

    private func sha(_ text: String) -> String {
        NativeSHA256.hexDigest(Data(text.utf8))
    }

    private let wrongText = "$(cat /tmp/reply54.txt)"
    private let rightText = "这一轮验到了两条此前只有合成测试的正例：重开恢复会触发，协议升版只重投自己那份。"

    private func record(
        _ db: ESISDatabase, request: String = "t54",
        question: String = "我关闭 Codex 重新打开后进入，查看是否触发了 SessionStart",
        answer: String
    ) throws {
        try db.recordExternalTurn(
            sessionID: "s-t54", provider: "openai", requestID: request,
            userText: question, model: "gpt-5-codex", createdAt: Date())
        try db.recordExternalResponse(
            sessionID: "s-t54", provider: "openai", requestID: request,
            assistantText: answer, model: "gpt-5-codex", createdAt: Date())
    }

    /// Insert legacy derived state to verify correction replay still cleans rows
    /// left behind by older writers that predate the source-fingerprint contract.
    private func runRawSQL(_ url: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let handle else {
            throw NSError(domain: "ExternalTurnCorrectionTests", code: Int(openRC))
        }
        defer { sqlite3_close_v2(handle) }
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &error)
        guard rc == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "sqlite rc=\(rc)"
            sqlite3_free(error)
            throw NSError(
                domain: "ExternalTurnCorrectionTests", code: Int(rc),
                userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private func assistantRow(_ db: ESISDatabase) throws -> ESISDatabase.ChatMessageRow? {
        try db.listChatMessages(sessionID: "s-t54").first { $0.role == "assistant" }
    }

    private func assistantMessageID(_ db: ESISDatabase) throws -> Int64 {
        try XCTUnwrap(
            try db.chatTurnProvenance(sessionID: "s-t54", requestID: "t54")
                .first { $0.role == "assistant" }?.messageID)
    }

    /// Test one + two: record the wrong body, then resubmit the key with a different body. It must
    /// conflict explicitly; the old row must not change a byte and no correction row may appear.
    func testDifferentTextOnSameRequestIsRefusedNotSwallowed() throws {
        let (url, db) = try open("conflict")
        defer { db.close(); cleanup(url) }

        try record(db, answer: wrongText)
        let before = try assistantRow(db)
        let beforeID = try assistantMessageID(db)

        XCTAssertThrowsError(
            try db.recordExternalResponse(
                sessionID: "s-t54", provider: "openai", requestID: "t54",
                assistantText: rightText, model: "gpt-5-codex", createdAt: Date())
        ) { error in
            guard let conflict = error as? ESISDatabase.ExternalTurnConflict else {
                return XCTFail("expected ExternalTurnConflict, got \(error)")
            }
            XCTAssertEqual(conflict.role, "assistant")
            XCTAssertEqual(conflict.messageID, beforeID)
            XCTAssertEqual(conflict.storedDigest, self.sha(self.wrongText))
            XCTAssertEqual(conflict.incomingDigest, self.sha(self.rightText))
            XCTAssertTrue(
                conflict.description.contains("content-conflict"),
                "冲突信息要能被机器与人同时读出：\(conflict.description)")
        }

        let after = try assistantRow(db)
        XCTAssertEqual(after?.content, wrongText, "冲突不得改写已存正文")
        XCTAssertEqual(after?.contentSHA256, before?.contentSHA256)
        XCTAssertEqual(
            try db.listChatMessages(sessionID: "s-t54").count, 2, "冲突不得追加新行")
        XCTAssertTrue(
            try db.chatCorrections(sessionID: "s-t54", requestID: "t54", role: "assistant")
                .isEmpty,
            "被拒的提交不是更正，不能留下更正记录")
    }

    /// Retrying the same body stays idempotent: returns the same row, creates no correction.
    func testSameTextRetryStaysIdempotent() throws {
        let (url, db) = try open("idempotent")
        defer { db.close(); cleanup(url) }

        try record(db, answer: wrongText)
        let firstID = try assistantMessageID(db)
        let second = try db.recordExternalResponse(
            sessionID: "s-t54", provider: "openai", requestID: "t54",
            assistantText: wrongText, model: "gpt-5-codex", createdAt: Date())

        XCTAssertEqual(firstID, second)
        XCTAssertEqual(try db.listChatMessages(sessionID: "s-t54").count, 2)
    }

    /// Test three: after correction — original findable, corrected body readable, relation logged.
    func testCorrectionKeepsOriginalAndServesCorrectedText() throws {
        let (url, db) = try open("correct")
        defer { db.close(); cleanup(url) }

        try record(db, answer: wrongText)
        let messageID = try assistantMessageID(db)

        let correction = try db.correctChatMessage(
            sessionID: "s-t54", requestID: "t54", role: "assistant",
            correctedText: rightText, reason: "工具入参传成了 shell 替换字面量",
            actor: "codex")

        XCTAssertEqual(correction.messageID, messageID)
        XCTAssertEqual(correction.previousSHA256, sha(wrongText))
        XCTAssertEqual(correction.correctedSHA256, sha(rightText))

        // What reads back is the corrected body and digest.
        let row = try assistantRow(db)
        XCTAssertEqual(row?.content, rightText)
        XCTAssertEqual(row?.contentSHA256, sha(rightText))

        let provenance = try db.chatTurnProvenance(sessionID: "s-t54", requestID: "t54")
        XCTAssertEqual(provenance.first { $0.role == "assistant" }?.contentSHA256, sha(rightText))

        // The original did not vanish: the correction row keeps its digest; objects are immutable.
        let records = try db.chatCorrections(
            sessionID: "s-t54", requestID: "t54", role: "assistant")
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].previousSHA256, sha(wrongText))
        XCTAssertEqual(records[0].reason, "工具入参传成了 shell 替换字面量")
        XCTAssertEqual(records[0].actor, "codex")
        XCTAssertEqual(records[0].correctionID, correction.correctionID)
    }

    /// Test four: retrying a correction is idempotent; a different body is another correction.
    func testCorrectionRetryIsIdempotentAndNewTextIsAnotherCorrection() throws {
        let (url, db) = try open("retry")
        defer { db.close(); cleanup(url) }

        try record(db, answer: wrongText)
        let first = try db.correctChatMessage(
            sessionID: "s-t54", requestID: "t54", role: "assistant",
            correctedText: rightText, reason: "事故更正", actor: "codex")
        let retry = try db.correctChatMessage(
            sessionID: "s-t54", requestID: "t54", role: "assistant",
            correctedText: rightText, reason: "事故更正", actor: "codex")

        XCTAssertEqual(first.correctionID, retry.correctionID)
        XCTAssertEqual(
            try db.chatCorrections(sessionID: "s-t54", requestID: "t54", role: "assistant").count,
            1, "同一次更正重试不能留下第二条")

        let other = try db.correctChatMessage(
            sessionID: "s-t54", requestID: "t54", role: "assistant",
            correctedText: rightText + "（再说一遍）", reason: "事故更正", actor: "codex")
        XCTAssertNotEqual(other.correctionID, first.correctionID)
        XCTAssertEqual(
            try db.chatCorrections(sessionID: "s-t54", requestID: "t54", role: "assistant").count,
            2)
        XCTAssertEqual(try assistantRow(db)?.content, rightText + "（再说一遍）")
    }

    /// Corrected body invalidates this turn's derived digest.
    ///
    /// The t54 scene: the body was corrected to 8,878 B, yet `turn:…#t54` still serves the old
    /// 604 B placeholder digest, still on discovery. Derived rows are not history; the body moved.
    func testCorrectionInvalidatesStaleTurnDigest() throws {
        let (url, db) = try open("digest")
        defer { db.close(); cleanup(url) }

        try record(db, answer: wrongText)
        _ = try db.recordTurnIndex(
            sessionID: "s-t54", turnIndex: 54, requestID: "t54", at: Date())
        _ = try db.recordTurnDigest(
            sessionID: "s-t54", turnIndex: 54, digest: "旧摘要：占位符时代的结论",
            keywords: "占位符 摘要",
            expectedQuestionSHA256: TurnDigestText.sourceSHA256(
                "我关闭 Codex 重新打开后进入，查看是否触发了 SessionStart"),
            expectedAnswerSHA256: sha(wrongText))
        XCTAssertNotNil(try db.turnDigest(sessionID: "s-t54", turnIndex: 54))

        let correction = try db.correctChatMessage(
            sessionID: "s-t54", requestID: "t54", role: "assistant",
            correctedText: rightText, reason: "事故更正", actor: "codex")

        XCTAssertEqual(correction.invalidatedTurnIndex, 54)
        XCTAssertNil(
            try db.turnDigest(sessionID: "s-t54", turnIndex: 54),
            "正文换了，旧摘要必须失效，不能继续代表这一轮")
        XCTAssertEqual(try assistantRow(db)?.content, rightText, "正文仍在，被删的只是派生行")
        XCTAssertEqual(
            try db.chatTurnProvenance(sessionID: "s-t54", requestID: "t54")
                .first { $0.role == "assistant" }?.contentSHA256,
            sha(rightText))
    }

    /// A correction must have a reason and an actor: a rewrite with no owner is an overwrite.
    func testCorrectionRequiresReasonAndActor() throws {
        let (url, db) = try open("reason")
        defer { db.close(); cleanup(url) }

        try record(db, answer: wrongText)
        XCTAssertThrowsError(
            try db.correctChatMessage(
                sessionID: "s-t54", requestID: "t54", role: "assistant",
                correctedText: rightText, reason: "   ", actor: "codex")
        ) { XCTAssertEqual($0 as? ESISDatabase.ChatCorrectionError, .emptyReason) }
        XCTAssertThrowsError(
            try db.correctChatMessage(
                sessionID: "s-t54", requestID: "t54", role: "assistant",
                correctedText: rightText, reason: "事故", actor: "")
        ) { XCTAssertEqual($0 as? ESISDatabase.ChatCorrectionError, .emptyActor) }
        XCTAssertThrowsError(
            try db.correctChatMessage(
                sessionID: "s-t54", requestID: "t99", role: "assistant",
                correctedText: rightText, reason: "事故", actor: "codex")
        ) { error in
            guard case .unknownMessage = (error as? ESISDatabase.ChatCorrectionError) else {
                return XCTFail("expected unknownMessage, got \(error)")
            }
        }
        XCTAssertEqual(try assistantRow(db)?.content, wrongText)
    }

    /// Replaying a correction is not a no-op: if recompute did not happen then (no local model),
    /// digest stops on the old body; replay is the only entry to align it again.
    func testReplayingCorrectionReinvalidatesDerivedDigest() throws {
        let (url, db) = try open("replay-digest")
        defer { db.close(); cleanup(url) }

        try record(db, answer: wrongText)
        _ = try db.recordTurnIndex(
            sessionID: "s-t54", turnIndex: 54, requestID: "t54", at: Date())
        _ = try db.correctChatMessage(
            sessionID: "s-t54", requestID: "t54", role: "assistant",
            correctedText: rightText, reason: "事故更正", actor: "codex")
        // The public write path must reject an old-source result after correction.
        XCTAssertThrowsError(try db.recordTurnDigest(
            sessionID: "s-t54", turnIndex: 54, digest: "旧摘要", keywords: "旧",
            expectedQuestionSHA256: TurnDigestText.sourceSHA256(
                "我关闭 Codex 重新打开后进入，查看是否触发了 SessionStart"),
            expectedAnswerSHA256: sha(wrongText))) { error in
                guard case ESISDatabase.DatabaseError.staleTurnDigestSource = error else {
                    return XCTFail("expected stale-source rejection, got \(error)")
                }
            }

        // Simulate a legacy writer that already persisted a stale derived row:
        // correction replay must still remove it even though current writers cannot.
        try runRawSQL(url, """
        INSERT INTO turn_digests(
            session_id, turn_index, digest, keywords, created_at)
        VALUES('s-t54', 54, '旧摘要', '旧', '2026-11-18T00:00:00Z');
        """)

        let replay = try db.correctChatMessage(
            sessionID: "s-t54", requestID: "t54", role: "assistant",
            correctedText: rightText, reason: "事故更正", actor: "codex")

        XCTAssertEqual(replay.invalidatedTurnIndex, 54)
        XCTAssertNil(try db.turnDigest(sessionID: "s-t54", turnIndex: 54))
        XCTAssertEqual(try db.chatCorrections(
            sessionID: "s-t54", requestID: "t54", role: "assistant").count, 1,
            "重放不制造第二条更正记录")
    }

    /// A replay after regeneration must preserve a digest whose source receipt
    /// matches the currently stored question/answer. Only legacy or stale rows
    /// are invalidated by an idempotent correction retry.
    func testReplayingCorrectionPreservesDigestGeneratedFromCorrectedSource() throws {
        let (url, db) = try open("replay-preserves-current-digest")
        defer { db.close(); cleanup(url) }

        let question = "我关闭 Codex 重新打开后进入，查看是否触发了 SessionStart"
        try record(db, answer: wrongText)
        _ = try db.recordTurnIndex(
            sessionID: "s-t54", turnIndex: 54, requestID: "t54", at: Date())

        let first = try db.correctChatMessage(
            sessionID: "s-t54", requestID: "t54", role: "assistant",
            correctedText: rightText, reason: "事故更正", actor: "codex",
            at: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(first.invalidatedTurnIndex, 54)
        XCTAssertNil(try db.turnDigest(sessionID: "s-t54", turnIndex: 54))

        _ = try db.recordTurnDigest(
            sessionID: "s-t54", turnIndex: 54,
            digest: "更正后正文生成的有效摘要", keywords: "更正 有效",
            expectedQuestionSHA256: sha(question),
            expectedAnswerSHA256: sha(rightText))
        XCTAssertNotNil(try db.turnDigest(sessionID: "s-t54", turnIndex: 54))

        let replay = try db.correctChatMessage(
            sessionID: "s-t54", requestID: "t54", role: "assistant",
            correctedText: rightText, reason: "事故更正", actor: "qoder",
            at: Date(timeIntervalSince1970: 1_900_000_000))

        XCTAssertEqual(replay.correctionID, first.correctionID)
        XCTAssertEqual(replay.actor, "codex")
        XCTAssertEqual(replay.correctedAt, first.correctedAt)
        XCTAssertEqual(replay.invalidatedTurnIndex, first.invalidatedTurnIndex,
                       "idempotent replay returns the original correction receipt")
        XCTAssertEqual(
            try db.turnDigest(sessionID: "s-t54", turnIndex: 54)?.digest,
            "更正后正文生成的有效摘要")
    }

    /// On a never-corrected row, submit the stored body: nothing happens, the digest is untouched.
    func testUnchangedTextOnNeverCorrectedRowLeavesDigestAlone() throws {
        let (url, db) = try open("noop")
        defer { db.close(); cleanup(url) }

        try record(db, answer: rightText)
        _ = try db.recordTurnIndex(
            sessionID: "s-t54", turnIndex: 54, requestID: "t54", at: Date())
        _ = try db.recordTurnDigest(
            sessionID: "s-t54", turnIndex: 54, digest: "现有摘要", keywords: "现有",
            expectedQuestionSHA256: TurnDigestText.sourceSHA256(
                "我关闭 Codex 重新打开后进入，查看是否触发了 SessionStart"),
            expectedAnswerSHA256: sha(rightText))

        let noop = try db.correctChatMessage(
            sessionID: "s-t54", requestID: "t54", role: "assistant",
            correctedText: rightText, reason: "例行核对", actor: "codex")

        XCTAssertNil(noop.invalidatedTurnIndex)
        XCTAssertNotNil(try db.turnDigest(sessionID: "s-t54", turnIndex: 54))
        XCTAssertTrue(try db.chatCorrections(
            sessionID: "s-t54", requestID: "t54", role: "assistant").isEmpty)
    }
}
