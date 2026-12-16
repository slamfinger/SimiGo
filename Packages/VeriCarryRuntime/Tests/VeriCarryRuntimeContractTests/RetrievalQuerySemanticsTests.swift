import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// L65: query-side phrasing + retrievable fact bodies + echo exclusion + explained empty results.
final class RetrievalQuerySemanticsTests: XCTestCase {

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

    private let fact = """
    Item 007: segment alpha-49 beta-2 gamma-21 carries a fixed invariant payload digest
    """
    private let question = "只依据当前上下文中已注入的资料回答：Item 007 的 segment 是什么？"
    private let fullQuestion = "只依据当前上下文中已注入的资料回答：Item 007 的 segment 是什么？末尾附上你依据的 note_id。不要调用任何工具。"
    private let negativeFinding = "Item 007 的 segment code 未在注入资料中给出——已结算片段里没有任何 Item 007 记录，未提供可引用值。"

    private func open() throws -> (URL, ESISDatabase) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-l65-\(UUID().uuidString).sqlite3")
        scratch.append(url)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        return (url, db)
    }

    private func rawExec(_ url: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else {
            throw ESISDatabase.DatabaseError.cannotOpen(url.path)
        }
        defer { sqlite3_close(handle) }
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &message) == SQLITE_OK else {
            let detail = message.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(message)
            throw ESISDatabase.DatabaseError.sql(detail)
        }
    }

    private func scalar(_ url: URL, _ sql: String) throws -> Int {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else {
            throw ESISDatabase.DatabaseError.cannotOpen(url.path)
        }
        defer { sqlite3_close(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK,
              let stmt else {
            throw ESISDatabase.DatabaseError.sql(sql)
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    @discardableResult
    private func seedFact(_ db: ESISDatabase, session: String = "s-fact") throws
        -> (factID: String, payloadID: String)
    {
        let factID = try db.ensureObject(Data(fact.utf8))
        let payload = try JSONSerialization.data(
            withJSONObject: ["content": fact], options: [.sortedKeys])
        let payloadID = try db.ensureObject(payload)
        XCTAssertTrue(try db.registerSettlementFactBody(payloadObjectID: payloadID))

        let userID = try db.appendChatMessage(
            sessionID: session, role: "user", content: "where is Item 007",
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: session, userMessageID: userID, assistantText: fact,
            model: nil, createdAt: Date())
        return (factID, payloadID)
    }

    private func seedRankingFixture(_ db: ESISDatabase) throws -> String {
        let factID = try seedFact(db).factID
        _ = try InformationLoop(database: db).settleTurn(
            generatedText: negativeFinding,
            resolution: nil,
            stateID: "S-l66-negative",
            parentStateID: nil,
            position: 0,
            modelIdentity: "model-a",
            identity: .init(model: "m", tokenizer: "t"),
            sessionID: "s-negative",
            summaryQuery: fullQuestion,
            actions: ["chat.completion"])
        _ = try db.recordTurnDigest(
            sessionID: "s-fact", turnIndex: 1,
            digest: negativeFinding, keywords: "Item 007 segment")
        return factID
    }

    private func resolve(
        _ loop: InformationLoop, _ query: String,
        sessions: [String] = ["s-fact"]
    ) throws -> InformationLoop.Resolution {
        try loop.resolve(.init(
            sessionID: sessions.first, clientIdentityID: nil,
            query: query, rootIDs: [], includeRoots: false,
            includeChat: true, chatSessionIDs: sessions, limit: 20))
    }

    // MARK: - Five probes

    func testFiveProbesHitFactBodyAcrossSpacesAndPunctuation() throws {
        let (url, db) = try open()
        defer { db.close() }
        _ = try seedFact(db)
        let loop = InformationLoop(database: db)

        for query in [
            "alpha-49",
            "007 segment",
            "Item 007 segment code",
            "segment alpha-49",
            question,
        ] {
            let resolution = try resolve(loop, query)
            XCTAssertFalse(resolution.hits.isEmpty, "「\(query)」不得 0 命中")
            XCTAssertTrue(
                resolution.hits.contains {
                    $0.kind == "object"
                        && $0.lineText.contains("alpha-49 beta-2 gamma-21")
                },
                "「\(query)」须命中事实本体，实得: \(resolution.hits.map(\.kind))")
        }
        _ = url
    }

    func testPunctuationBetweenQueryTermsStillHits() throws {
        let (_, db) = try open()
        defer { db.close() }
        let userID = try db.appendChatMessage(
            sessionID: "s-punct", role: "user", content: "分隔符在哪",
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: "s-punct", userMessageID: userID,
            assistantText: "alpha-49: beta-2; gamma-21, segment code",
            model: nil, createdAt: Date())

        let loop = InformationLoop(database: db)
        for query in ["alpha-49 beta-2", "beta-2 gamma-21", "segment code"] {
            let resolution = try resolve(loop, query, sessions: ["s-punct"])
            XCTAssertFalse(resolution.hits.isEmpty, "「\(query)」跨标点仍须命中")
        }
    }

    // MARK: - Echo exclusion

    func testSameQuestionChatEchoIsExcludedFromCandidates() throws {
        let (_, db) = try open()
        defer { db.close() }
        _ = try seedFact(db, session: "s-fact")

        // This turn's question is stored: exclude it; the fact body must still be in the results.
        let echoUserID = try db.appendChatMessage(
            sessionID: "s-echo", role: "user", content: question,
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: "s-echo", userMessageID: echoUserID,
            assistantText: "先前的回答", model: nil, createdAt: Date())

        let loop = InformationLoop(database: db)
        // This turn's retrieval shares the stored question's session: that is "this turn's echo".
        let resolution = try loop.resolve(.init(
            sessionID: "s-echo", clientIdentityID: nil, query: question,
            rootIDs: [], includeRoots: false, includeChat: true,
            chatSessionIDs: ["s-echo"], limit: 20))

        XCTAssertFalse(resolution.hits.contains {
            $0.kind == "chat" && $0.lineText == question
        }, "本轮题面不得作为 chat 候选注入")
        XCTAssertGreaterThanOrEqual(resolution.echoExcluded ?? 0, 1)
        XCTAssertTrue(resolution.hits.contains { $0.kind == "object" })
    }

    /// Retrieving the same question text from another session is material, not this turn's echo.
    func testSameQuestionInAnotherSessionRemainsRetrievable() throws {
        let (_, db) = try open()
        defer { db.close() }
        let userID = try db.appendChatMessage(
            sessionID: "s-old", role: "user", content: question,
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: "s-old", userMessageID: userID,
            assistantText: "旧会话的回答", model: nil, createdAt: Date())

        // This turn's session is s-new; the retrieval range covers all old sessions (empty = all).
        let resolution = try InformationLoop(database: db).resolve(.init(
            sessionID: "s-new", clientIdentityID: nil, query: question,
            rootIDs: [], includeRoots: false, includeChat: true,
            chatSessionIDs: [], limit: 20))
        XCTAssertTrue(resolution.hits.contains {
            $0.kind == "chat" && $0.lineText == question
        }, "跨 session 的同题面旧记录仍可检索")
    }

    func testFactBodyOutranksChatCopy() throws {
        let (_, db) = try open()
        defer { db.close() }
        _ = try seedFact(db)
        let resolution = try resolve(
            InformationLoop(database: db), "segment alpha-49")
        XCTAssertEqual(resolution.hits.first?.kind, "object")
        XCTAssertTrue(resolution.hits.contains { $0.kind == "chat" })
    }

    func testFactBodyLeadsNegativeSettlementItsObjectProjectionAndTurnDigest() throws {
        let (_, db) = try open()
        defer { db.close() }
        let factID = try seedRankingFixture(db)
        let resolution = try InformationLoop(database: db).resolve(.init(
            sessionID: "s-reader",
            clientIdentityID: ESISDatabase.ownerNamespace,
            requestIdentity: "l66-full-question",
            query: fullQuestion,
            rootIDs: [], includeRoots: false, includeChat: true,
            chatSessionIDs: ["s-fact"], limit: 10))

        let factPosition = try XCTUnwrap(resolution.hits.firstIndex {
            $0.itemID == "object:\(factID)"
        })
        XCTAssertLessThan(factPosition, 3)
        XCTAssertEqual(resolution.hits.first?.itemID, "object:\(factID)")
        for (position, hit) in resolution.hits.enumerated()
            where hit.kind == "settlement"
                || (hit.kind == "object" && hit.lineText.contains("未提供")) {
            XCTAssertLessThan(factPosition, position)
        }
        let turnPosition = try XCTUnwrap(resolution.hits.firstIndex {
            $0.kind == "turn"
        })
        XCTAssertLessThan(factPosition, turnPosition)
    }

    func testShortQueriesKeepFactAheadOfNegativeSettlements() throws {
        let (_, db) = try open()
        defer { db.close() }
        let factID = try seedRankingFixture(db)
        let loop = InformationLoop(database: db)

        for (index, query) in [
            "alpha-49", "007 segment", "Item 007 segment code", "segment alpha-49",
        ].enumerated() {
            let resolution = try loop.resolve(.init(
                sessionID: "s-reader",
                clientIdentityID: ESISDatabase.ownerNamespace,
                requestIdentity: "l66-short-\(index)",
                query: query,
                rootIDs: [], includeRoots: false, includeChat: true,
                chatSessionIDs: ["s-fact"], limit: 4))
            let factPosition = try XCTUnwrap(resolution.hits.firstIndex {
                $0.itemID == "object:\(factID)"
            })
            for (position, hit) in resolution.hits.enumerated()
                where hit.kind == "settlement" && hit.lineText.contains("未提供") {
                XCTAssertLessThan(factPosition, position)
            }
        }
    }

    /// 2026-12-01: a judgement goes in but cannot be read back. Two things guarded together:
    /// ① one kind reports only its latest entry; history takes no slot;
    /// ② a multi-word query must not push the judgement out of the results — a judgement is
    ///    "something the project settled", not a candidate that frequent facts displace.
    func testJudgementSurvivesMultiKeywordQueryAndOnlyLatestPerKind() throws {
        let (_, db) = try open()
        defer { db.close() }
        _ = try seedRankingFixture(db)
        let first = try db.recordProjectNote(
            kind: "verdict",
            claim: "裁定：Item 007 的 segment code 以数据库现值 segment-ALPHA49 为准。")
        _ = try db.recordProjectNote(
            kind: "verdict",
            claim: "裁定（改）：Item 007 的 segment code 以数据库现值 segment-BETA07 为准。")
        _ = try db.recordProjectNote(
            kind: "digest",
            claim: "动态交接 · Item 007 segment code 滚动摘录，不得当现值。")

        // Multi-word query: all words added are frequent; the judgement must not be displaced.
        let resolution = try InformationLoop(database: db).resolve(.init(
            sessionID: "s-reader",
            clientIdentityID: ESISDatabase.ownerNamespace,
            requestIdentity: "judgement-multi-keyword",
            query: "Item 007 segment code 现值 未提供 alpha-49",
            rootIDs: [], includeRoots: false, includeChat: true,
            chatSessionIDs: ["s-fact"], limit: 10))

        let judgements = resolution.hits.filter { $0.kind == "note" }
        XCTAssertEqual(judgements.count, 1, "一个 kind 只报最新一条")
        XCTAssertTrue(judgements.first?.lineText.contains("BETA07") ?? false)
        XCTAssertFalse(
            resolution.hits.contains { $0.locator.contains(first.note.noteID) },
            "被取代的那一代不应出现在默认视图")
        XCTAssertFalse(
            resolution.hits.contains { $0.lineText.contains("滚动摘录") },
            "机械摘录不是判断，不得进判断通道")
    }

    func testRankingDoesNotChangeDemandIdentityAcrossSessions() throws {
        let (_, db) = try open()
        defer { db.close() }
        _ = try seedRankingFixture(db)
        let loop = InformationLoop(database: db)
        var demand = InformationLoop.Demand(
            sessionID: "s-reader-a",
            clientIdentityID: ESISDatabase.ownerNamespace,
            requestIdentity: "l66-stable-demand",
            query: fullQuestion,
            rootIDs: [], includeRoots: false, includeChat: true,
            chatSessionIDs: ["s-fact"], limit: 10)
        let first = try loop.resolve(demand)
        demand.sessionID = "s-reader-b"
        let second = try loop.resolve(demand)

        XCTAssertEqual(second.demandID, first.demandID)
        XCTAssertTrue(second.reused)
        XCTAssertEqual(second.hits, first.hits)
    }

    func testCachedRetrievalAcceptsLegacyRankingButRejectsCurrentDrift() {
        let stored = [
            InformationLoop.Item(
                itemID: "object:fact", kind: "object", locator: "object:fact",
                lineNo: 1, lineText: "segment alpha-49", sourceSHA256: "fact"),
            InformationLoop.Item(
                itemID: "settlement:old", kind: "settlement", locator: "settlement:old",
                lineNo: 1, lineText: "未提供", sourceSHA256: "old"),
        ]
        let reordered = Array(stored.reversed())
        XCTAssertTrue(InformationLoop.cachedRankingMatches(
            storedRankingSchema: nil, stored: stored, evaluated: reordered))
        XCTAssertTrue(InformationLoop.cachedRankingMatches(
            storedRankingSchema: "previous-ranking", stored: stored, evaluated: reordered))
        XCTAssertTrue(InformationLoop.cachedRankingMatches(
            storedRankingSchema: InformationLoop.rankingSchema,
            stored: stored, evaluated: stored))
        XCTAssertFalse(InformationLoop.cachedRankingMatches(
            storedRankingSchema: InformationLoop.rankingSchema,
            stored: stored, evaluated: reordered))
        XCTAssertFalse(InformationLoop.cachedRankingMatches(
            storedRankingSchema: InformationLoop.rankingSchema,
            stored: stored, evaluated: Array(stored.dropLast())))
    }

    /// The `{...}` JSON wrapper of settlement payloads/chat index is also an object in
    /// is_search_indexed, but not fact body; injecting it returns the echo under object identity.
    func testJSONEnvelopeObjectsAreNotInjectedAsFacts() throws {
        let (url, db) = try open()
        defer { db.close() }
        _ = try seedFact(db)
        let envelope = try JSONSerialization.data(withJSONObject: [
            "query": "segment alpha-49", "kind": "chat", "lineNo": 1,
        ], options: [.sortedKeys])
        let envelopeID = try db.ensureObject(envelope)
        try rawExec(url, """
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT rowid, object_id FROM is_objects WHERE object_id='\(envelopeID)';
        """)

        let resolution = try resolve(
            InformationLoop(database: db), "segment alpha-49")
        XCTAssertTrue(resolution.hits.contains { $0.kind == "object" })
        XCTAssertFalse(resolution.hits.contains {
            $0.kind == "object" && $0.lineText.hasPrefix("{")
        }, "JSON 包装不得作为事实注入")
    }

    // MARK: - Empty-result reasons

    func testEmptyDatabaseExplainsNoIndex() throws {
        let (_, db) = try open()
        defer { db.close() }
        let resolution = try resolve(
            InformationLoop(database: db), "zzz-999", sessions: [])
        XCTAssertTrue(resolution.hits.isEmpty)
        XCTAssertEqual(resolution.emptyReason, "no_index")
    }

    func testAllEchoCandidatesExplainThemselves() throws {
        let (_, db) = try open()
        defer { db.close() }
        let userID = try db.appendChatMessage(
            sessionID: "s-echo-only", role: "user", content: question,
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: "s-echo-only", userMessageID: userID,
            assistantText: "无关回答", model: nil, createdAt: Date())

        let resolution = try resolve(
            InformationLoop(database: db), question, sessions: ["s-echo-only"])
        XCTAssertTrue(resolution.hits.isEmpty)
        XCTAssertEqual(resolution.emptyReason, "all_candidates_were_echoes")
    }

    func testEmptyReasonBranches() {
        XCTAssertEqual(
            InformationLoop.emptyReason(
                hits: [], keywords: [], candidates: 0, echoExcluded: 0),
            "no_query_terms")
        XCTAssertEqual(
            InformationLoop.emptyReason(
                hits: [], keywords: ["x"], candidates: 0, echoExcluded: 0),
            "no_index")
        XCTAssertEqual(
            InformationLoop.emptyReason(
                hits: [], keywords: ["x"], candidates: 2, echoExcluded: 2),
            "all_candidates_were_echoes")
        XCTAssertEqual(
            InformationLoop.emptyReason(
                hits: [], keywords: ["x"], candidates: 1, echoExcluded: 0),
            "below_score_threshold")
    }

    // MARK: - is_objects fact bodies enter the retrieval projection

    func testBackfillRegistersPlainFactObjectBehindSettlementPayload() throws {
        let (url, db) = try open()
        defer { db.close() }
        let factID = try db.ensureObject(Data(fact.utf8))
        let payload = try JSONSerialization.data(
            withJSONObject: ["content": fact], options: [.sortedKeys])
        let payloadID = try db.ensureObject(payload)

        // Simulate a DB where "only the JSON wrapper is projected, not the fact body".
        try rawExec(url, """
        INSERT INTO settlements(
            settlement_id, state_id, schema_version, payload, payload_digest,
            signature, contract_version, settled_at, validation_status,
            payload_object_id)
        VALUES('l65-settlement', NULL, 'v1', X'', 'digest', NULL, 'v1',
               '2026-11-30T00:00:00Z', 'VALID', '\(payloadID)');
        DELETE FROM is_search_indexed WHERE object_id='\(factID)';
        """)
        XCTAssertEqual(
            try scalar(url,
                "SELECT COUNT(*) FROM is_search_indexed WHERE object_id='\(factID)';"),
            0)

        let registered = try db.backfillSettlementFactBodies()
        XCTAssertGreaterThanOrEqual(registered, 1)
        XCTAssertEqual(
            try scalar(url,
                "SELECT COUNT(*) FROM is_search_indexed WHERE object_id='\(factID)';"),
            1, "事实正文对象必须进入检索投影")
        // Both the wrapper (payload) and the fact body contain this text; hit count is 2; the key
        // reading is that the fact-body row entered FTS itself.
        XCTAssertEqual(
            try scalar(url, """
            SELECT COUNT(*) FROM is_objects o
            WHERE o.object_id='\(factID)'
              AND o.rowid IN (
                SELECT rowid FROM is_objects_fts
                WHERE is_objects_fts MATCH '"alpha-49"');
            """),
            1, "登记后事实正文由 trigram 索引直接命中")
    }

    /// A negative settlement only ranks **after positive facts**, never below session digests:
    /// when the question has no answer, "not provided" is itself the authoritative conclusion,
    /// and pushing it under turn/chat buries the right answer.
    func testNegativeSettlementStillLeadsTurnsAndChatEchoes() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("retrieval-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try ESISDatabase(url: url.appendingPathComponent("vericarry.sqlite3"))
        defer { db.close() }
        try db.runMigrations()

        let missing = "Item 999 的 segment 未在注入资料中给出——已结算片段里没有 Item 999 记录，未提供可引用值。"
        _ = try InformationLoop(database: db).settleTurn(
            generatedText: missing,
            resolution: nil,
            stateID: "S-l66-missing",
            parentStateID: nil,
            position: 0,
            modelIdentity: "model-a",
            identity: .init(model: "m", tokenizer: "t"),
            sessionID: "s-missing",
            summaryQuery: "Item 999 segment code",
            actions: ["chat.completion"])
        try db.recordTurnDigest(
            sessionID: "s-missing", turnIndex: 1,
            digest: "Item 999 segment 讨论记录", keywords: "Item 999 segment")

        let resolution = try InformationLoop(database: db).resolve(.init(
            sessionID: "s-reader",
            clientIdentityID: ESISDatabase.ownerNamespace,
            requestIdentity: "l66-negative-only",
            query: "Item 999 segment code",
            rootIDs: [], includeRoots: false, includeChat: true,
            chatSessionIDs: ["s-missing"], limit: 10))

        let negativePosition = try XCTUnwrap(resolution.hits.firstIndex {
            $0.kind == "settlement" && $0.lineText.contains("未提供")
        }, "否定性结算本身必须留在结果内")
        for (position, hit) in resolution.hits.enumerated()
            where hit.kind == "turn" || hit.kind == "chat" {
            XCTAssertLessThan(
                negativePosition, position,
                "否定性结算不得排在会话摘要之后：\(hit.kind) @\(position)")
        }
    }
}
