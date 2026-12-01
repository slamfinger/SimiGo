import Foundation
import SQLite3
import XCTest
@testable import SimiGoRuntimeContract

/// L65：查询侧短语化 + 事实本体可检索 + 回声排除 + 空结果可解释。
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
            .appendingPathComponent("simigo-l65-\(UUID().uuidString).sqlite3")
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

    // MARK: - 五条探针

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

    // MARK: - 回声排除

    func testSameQuestionChatEchoIsExcludedFromCandidates() throws {
        let (_, db) = try open()
        defer { db.close() }
        _ = try seedFact(db, session: "s-fact")

        // 本轮提问自身已落库：它必须被排除；事实本体必须仍然在结果里。
        let echoUserID = try db.appendChatMessage(
            sessionID: "s-echo", role: "user", content: question,
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: "s-echo", userMessageID: echoUserID,
            assistantText: "先前的回答", model: nil, createdAt: Date())

        let loop = InformationLoop(database: db)
        // 本轮检索挂在与提问落库相同的 session 上：这才是“本轮回声”。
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

    /// 换 session 检索旧会话里的同题面记录，是资料而不是本轮回声。
    func testSameQuestionInAnotherSessionRemainsRetrievable() throws {
        let (_, db) = try open()
        defer { db.close() }
        let userID = try db.appendChatMessage(
            sessionID: "s-old", role: "user", content: question,
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: "s-old", userMessageID: userID,
            assistantText: "旧会话的回答", model: nil, createdAt: Date())

        // 本轮 session 是 s-new，检索范围覆盖全部旧会话（空 = 全部）。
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

    /// 2026-12-01：判断写进去、检索读不回来。两件事一起守：
    /// ① 一个 kind 只报最新的那一条，历史不占位；
    /// ② 多词查询不会把判断挤出结果——判断是「项目已经定下的事」，
    ///    不是可以被高频事实挤掉的一条普通候选。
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

        // 多词查询：加进去的每个词都高频，判断不能被挤掉。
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

    /// 结算载荷/chat 索引的 `{...}` JSON 包装也是 is_search_indexed 里的对象，
    /// 但它不是事实正文；注入它会等于把题面回声换成 object 身份再放回来。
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

    // MARK: - 空结果原因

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

    // MARK: - is_objects 事实本体进检索投影

    func testBackfillRegistersPlainFactObjectBehindSettlementPayload() throws {
        let (url, db) = try open()
        defer { db.close() }
        let factID = try db.ensureObject(Data(fact.utf8))
        let payload = try JSONSerialization.data(
            withJSONObject: ["content": fact], options: [.sortedKeys])
        let payloadID = try db.ensureObject(payload)

        // 模拟既有的“只有 JSON 包装在投影里、事实正文不在”的库。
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
        // 包装（payload）与事实正文都含这段文本，命中数是 2；关键读数
        // 是事实正文那一行自己也进了 FTS。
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

    /// 否定性结算只是排在**肯定性事实**之后，不能沉到会话摘要下面：
    /// 问题真的没有答案时，「未提供」本身就是权威结论，压到 turn/chat
    /// 之下等于把正确答案埋掉。
    func testNegativeSettlementStillLeadsTurnsAndChatEchoes() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("retrieval-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try ESISDatabase(url: url.appendingPathComponent("simigo.sqlite3"))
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
