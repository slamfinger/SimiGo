import Foundation
import XCTest
import SimiGoRuntimeContract

@testable import SimiGo

/// Fork rebuild criteria (owner 2026-12-06): the client's compaction summary is
/// replaced by an IS rebuild, frozen, and carried on every later request.
///
/// Measured on session 01a24438 (2026-12-06 23:10 CST): the client appends its
/// summary AFTER the in-flight question, so at the fork it is the LAST user
/// message (index == needIndex) and its text opens with a fixed preamble. The
/// ledger is the wrong oracle — the summary is settled (answer of the compaction
/// call, question of the resumed turn), while a 1,000-character AGENTS.md block
/// never is. These tests pin the signature-and-position rule and the freeze.
final class ForkRebuildReplacementTests: XCTestCase {
    private var previousHome: String?
    private var homeURL: URL!

    /// The client's own opening sentence; all nine compactions on 2026-12-05
    /// carried it byte-for-byte.
    private static let preamble =
        "Another language model started to solve this problem and produced a summary "
        + "of its thinking process. You also have access to the state of the tools "
        + "that were used by that language model. Use this to build on the work that "
        + "has already been done and avoid duplicating work. Here is the summary: "

    override func setUpWithError() throws {
        previousHome = ProcessInfo.processInfo.environment["SIMIGO_HOME"]
        homeURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(
                "simigo-fork-rebuild-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: homeURL, withIntermediateDirectories: true)
        setenv("SIMIGO_HOME", homeURL.path, 1)
        // These cases exercise the replacement itself; the 200K rhythm has its
        // own two cases below.
        setenv("SIMIGO_REBUILD_TRIGGER_TOKENS", "0", 1)
        VolatileElementSessions.reset()
    }

    override func tearDownWithError() throws {
        unsetenv("SIMIGO_REBUILD_TRIGGER_TOKENS")
        if let previousHome {
            setenv("SIMIGO_HOME", previousHome, 1)
        } else {
            unsetenv("SIMIGO_HOME")
        }
    }

    private func openDatabase() throws -> ESISDatabase {
        let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
        try db.runMigrations()
        return db
    }

    private func makeServer() -> HTTPServer {
        HTTPServer(
            port: 0,
            modelId: "test-model",
            generateHandler: { _, _, _, _, _, _, _, _, _, _ in
                GenerationResult(text: "", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                SessionCacheMetadata(
                    storageKey: "test/main", modelId: "test-model",
                    savedAt: Date(), history: [])
            },
            deleteBranchHandler: { _, _, _, _ in
                BranchDeletionOutcome(
                    deletedBranch: "", hadLiveSession: false,
                    hadCheckpointFile: false, generation: 1,
                    remainingLiveBranches: [], remainingCheckpointBranches: [])
            },
            listBranchesHandler: { _, _ in (live: [], checkpoints: []) },
            checkHealthHandler: { true }
        )
    }

    private func user(_ text: String) -> JSONValue {
        .object(["role": .string("user"), "content": .string(text)])
    }

    private static let instructions = String(
        repeating: "# AGENTS.md instructions\n不碰 owner WIP 的测试文件。\n", count: 20)
    private static let summary = preamble + String(
        repeating: "## 结论\n前缀重建按 IS 已结算信息重组。\n", count: 40)

    /// The real fork shape: [first question, instructions, in-flight question,
    /// summary]. The summary is at needIndex and must be replaced; the
    /// instructions block just before it must survive untouched.
    func testSummaryAtNeedIndexIsReplacedAndInstructionsSurvive() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "fork-\(UUID().uuidString)"
        try db.recordTurnDigest(
            sessionID: session, turnIndex: 1,
            digest: "问题：问一。回答要点：答一。", keywords: "")
        try db.recordTurnDigest(
            sessionID: session, turnIndex: 2,
            digest: "问题：问二。回答要点：答二。", keywords: "")

        // Seeding request: full history with a tool leg. The observation only
        // records a request that carries an assistant/tool element; a fork whose
        // whole array is user messages (the real shape) compares against it.
        let before: [JSONValue] = [
            user("问一"),
            .object([
                "role": .string("assistant"),
                "content": .string(""),
                "tool_calls": .array([
                    .object([
                        "id": .string("call_1"),
                        "function": .object([
                            "name": .string("read_file"),
                            "arguments": .string("{}"),
                        ]),
                    ]),
                ]),
            ]),
            .object([
                "role": .string("tool"),
                "tool_call_id": .string("call_1"),
                "content": .string(String(repeating: "工具读数。\n", count: 400)),
            ]),
            user(String(repeating: "中间过程读数。\n", count: 200)),
            user(String(repeating: "工具日志行。\n", count: 200)),
            user("问二"),
        ]
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session, original: before, messages: before,
            needIndex: 5)

        let question = "客户端有压缩指令，监控压缩发生了什么。"
        var compacted: [JSONValue] = [
            user("问一"),
            user(Self.instructions),
            user(question),
            user(Self.summary),
        ]
        let forked = try XCTUnwrap(try server.digestSubstitutedMessages(
            db: db, sessionID: session, original: compacted, messages: compacted,
            needIndex: 3))
        XCTAssertEqual(forked.count, compacted.count, "shape is preserved")
        XCTAssertEqual(forked[0], compacted[0], "first question untouched")
        XCTAssertEqual(forked[1], compacted[1], "instructions must not be overwritten")
        XCTAssertEqual(forked[2], compacted[2], "in-flight question untouched")
        let rebuilt = try XCTUnwrap(forked[3].object?["content"]?.string)
        XCTAssertTrue(rebuilt.hasPrefix("[IS rebuild"), "summary is replaced by the rebuild")
        XCTAssertFalse(rebuilt.contains("Another language model"), "client prose is gone")
        XCTAssertTrue(rebuilt.contains("问一") || rebuilt.contains("t1"),
                      "the rebuild carries settled turns")

        let sha = TurnDigestText.sourceSHA256(Self.summary)
        let frozen = try db.loadRenderSnapshot(
            scope: "is-rebuild:" + session, index: 3, userTextSHA256: sha)
        XCTAssertEqual(frozen?.block, rebuilt, "one build, stored for every later turn")

        // A later turn appends behind the summary: the frozen bytes replay.
        compacted.append(user("继续"))
        let next = try XCTUnwrap(try server.digestSubstitutedMessages(
            db: db, sessionID: session, original: compacted, messages: compacted,
            needIndex: 4))
        XCTAssertEqual(next[3].object?["content"]?.string, rebuilt,
                       "replay is byte-identical, or the prefix moves")
        XCTAssertEqual(next[4], compacted[4], "the new question stays raw")
    }

    /// A long genuine question is not a summary, however long it is: without the
    /// client preamble nothing is replaced and no snapshot is written.
    func testLongGenuineQuestionIsNotReplaced() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "fork-genuine-\(UUID().uuidString)"
        try db.recordTurnDigest(
            sessionID: session, turnIndex: 1,
            digest: "问题：问一。回答要点：答一。", keywords: "")

        let before: [JSONValue] = [
            user("问一"),
            .object([
                "role": .string("assistant"),
                "content": .string(""),
                "tool_calls": .array([
                    .object([
                        "id": .string("call_1"),
                        "function": .object([
                            "name": .string("read_file"),
                            "arguments": .string("{}"),
                        ]),
                    ]),
                ]),
            ]),
            .object([
                "role": .string("tool"),
                "tool_call_id": .string("call_1"),
                "content": .string(String(repeating: "历史读数。\n", count: 300)),
            ]),
        ]
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session, original: before, messages: before,
            needIndex: 1)

        let longQuestion = String(repeating: "这是一段很长的真实提问，不带客户端压缩前言。\n", count: 40)
        let compacted: [JSONValue] = [
            user("问一"),
            user(Self.instructions),
            user(longQuestion),
        ]
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session, original: compacted, messages: compacted,
            needIndex: 2)
        XCTAssertNil(try? db.loadRenderSnapshot(
            scope: "is-rebuild:" + session, index: 2,
            userTextSHA256: TurnDigestText.sourceSHA256(longQuestion)),
            "no snapshot for a real question")
    }

    /// Compaction round trips settle into the ledger; they must not enter the
    /// rebuild. On 01a24438 they were 13/36 turns and 66% of digest bytes.
    func testCompactionArtifactsAreNotRendered() throws {
        let db = try openDatabase()
        defer { db.close() }
        let session = "fork-artifacts-\(UUID().uuidString)"
        try db.recordTurnDigest(
            sessionID: session, turnIndex: 1,
            digest: "问题：问一。回答要点：答一。", keywords: "")
        try db.recordTurnDigest(
            sessionID: session, turnIndex: 2,
            digest: "问题：You are performing a CONTEXT CHECKPOINT COMPACTION。回答要点：# 交接。",
            keywords: "")
        try db.recordTurnDigest(
            sessionID: session, turnIndex: 3,
            digest: "问题：Another language model started to solve this problem。回答要点：续。",
            keywords: "")
        try db.recordTurnDigest(
            sessionID: session, turnIndex: 4,
            digest: "问题：问二。回答要点：答二。", keywords: "")
        let rebuild = try XCTUnwrap(try db.forkRebuildBlock(sessionID: session))
        XCTAssertFalse(rebuild.block.contains("CONTEXT CHECKPOINT"), "compactor prompt is not history")
        XCTAssertFalse(rebuild.block.contains("Another language model"), "summary-as-question is not history")
        XCTAssertTrue(rebuild.block.contains("问一") && rebuild.block.contains("问二"))
        XCTAssertEqual(rebuild.turns, 2)
        XCTAssertEqual(rebuild.firstTurn, 1)
        XCTAssertEqual(rebuild.lastTurn, 4)
    }

    /// Below the window the fork keeps the client's prose: rebuilding a prompt
    /// that is nowhere near the wall is structural work for no reason. Measured
    /// 2026-12-05: client compactions landed at 45–97% of the 200K window.
    func testBelowWindowForkKeepsClientProse() throws {
        setenv("SIMIGO_REBUILD_TRIGGER_TOKENS", "200000", 1)
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "fork-below-\(UUID().uuidString)"
        try db.recordTurnDigest(
            sessionID: session, turnIndex: 1,
            digest: "问题：问一。回答要点：答一。", keywords: "")

        let before: [JSONValue] = [
            user("问一"),
            .object([
                "role": .string("assistant"),
                "content": .string(""),
                "tool_calls": .array([
                    .object([
                        "id": .string("call_1"),
                        "function": .object([
                            "name": .string("read_file"),
                            "arguments": .string("{}"),
                        ]),
                    ]),
                ]),
            ]),
            .object([
                "role": .string("tool"),
                "tool_call_id": .string("call_1"),
                "content": .string(String(repeating: "读数。\n", count: 100)),
            ]),
            user("问二"),
        ]
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session, original: before, messages: before,
            needIndex: 3)

        let compacted: [JSONValue] = [
            user("问一"),
            user(Self.instructions),
            user("继续"),
            user(Self.summary),
        ]
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session, original: compacted, messages: compacted,
            needIndex: 3)
        XCTAssertNil(try? db.loadRenderSnapshot(
            scope: "is-rebuild:" + session, index: 3,
            userTextSHA256: TurnDigestText.sourceSHA256(Self.summary)),
            "below the window nothing is built")
    }

    /// At ~200K tokens of simigo's own prompt the fork rebuilds — even though the
    /// client's array has just shrunk to a few thousand characters.
    func testForkAtWindowIsRebuilt() throws {
        setenv("SIMIGO_REBUILD_TRIGGER_TOKENS", "200000", 1)
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "fork-window-\(UUID().uuidString)"
        try db.recordTurnDigest(
            sessionID: session, turnIndex: 1,
            digest: "问题：问一。回答要点：答一。", keywords: "")

        // Previous request ≈ 400K chars = 200K tokens by the same chars/2 ruler
        // the [DIGEST_BOUNDARY] pct uses.
        var before: [JSONValue] = [user("问一")]
        before.append(.object([
            "role": .string("assistant"),
            "content": .string(""),
            "tool_calls": .array([
                .object([
                    "id": .string("call_1"),
                    "function": .object([
                        "name": .string("read_file"),
                        "arguments": .string("{}"),
                    ]),
                ]),
            ]),
        ]))
        before.append(.object([
            "role": .string("tool"),
            "tool_call_id": .string("call_1"),
            "content": .string(String(repeating: "读数行。\n", count: 1000)),
        ]))
        for _ in 0..<200 {
            before.append(user(String(repeating: "过程记录。\n", count: 334)))
        }
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session, original: before, messages: before,
            needIndex: before.count - 1)

        let compacted: [JSONValue] = [
            user("问一"),
            user(Self.instructions),
            user("继续"),
            user(Self.summary),
        ]
        let out = try XCTUnwrap(try server.digestSubstitutedMessages(
            db: db, sessionID: session, original: compacted, messages: compacted,
            needIndex: 3))
        XCTAssertTrue(out[3].object?["content"]?.string?.hasPrefix("[IS rebuild") == true,
                      "at the window the summary is rebuilt")
    }
}
