import Foundation
import XCTest
import SimiGoRuntimeContract

@testable import SimiGo

/// A request that carries no assistant/tool element observes nothing about the
/// conversation; side calls (titles, suggestions) arrive exactly like that. It must
/// neither replace the session fingerprint nor prune the digest table.
final class ElementlessRequestTests: XCTestCase {
    override func setUp() {
        super.setUp()
        VolatileElementSessions.reset()
    }

    /// The fingerprint belongs to the conversation, not to whatever request came last.
    func testElementlessRequestDoesNotReplaceSessionFingerprint() {
        _ = VolatileElementSessions.note(
            session: "s", firstUserSHA: "问1", liveKeys: ["a"])
        let side = VolatileElementSessions.note(
            session: "s", firstUserSHA: "起个标题", liveKeys: [])
        XCTAssertFalse(side.firstUserChanged, "a side call does not change the conversation")
        XCTAssertEqual(side.previousKeys, ["a"])
        let real = VolatileElementSessions.note(
            session: "s", firstUserSHA: "问1", liveKeys: ["a", "b"])
        XCTAssertFalse(real.firstUserChanged, "a real turn with the same first question must not void the table")
    }

    /// A leg whose text restates its own tool arguments is the call, not an answer.
    func testToolArgumentEchoIsRecognisedAsJSONNotBytes() {
        let args = #"{"title":"更新 SimiGo 代码图谱"}"#
        XCTAssertTrue(HTTPServer.echoesToolCall(args, [args]))
        XCTAssertTrue(HTTPServer.echoesToolCall(
            "{ \"title\" : \"更新 SimiGo 代码图谱\" }", [args]))
        XCTAssertFalse(HTTPServer.echoesToolCall(
            #"{"title":"别的标题"}"#, [args]))
        XCTAssertFalse(HTTPServer.echoesToolCall("已刷新代码图谱", [args]))
    }
}

/// `[ELEMENT_SPAN]`'s prefix segment is empty once the fold interval starts at
/// message 0, so it cannot say whether a render appended or rewrote. This
/// reading compares per-message shas instead. 2026-12-06: one turn boundary
/// changed the whole-span hash while every one of the 254 shared messages kept
/// its sha — exactly the case the span hash misreads.
final class RenderedShapeTests: XCTestCase {
    func testAppendKeepsEveryPreviousMessage() {
        let previous = ["aa", "bb", "cc"]
        let shape = HTTPServer.renderedShape(
            previous: previous, current: previous + ["dd", "ee"])
        XCTAssertEqual(shape.lcp, 3)
        XCTAssertEqual(shape.action, "append")
    }

    func testFirstSightIsNeitherAppendNorRewrite() {
        let shape = HTTPServer.renderedShape(previous: nil, current: ["aa"])
        XCTAssertEqual(shape.lcp, 0)
        XCTAssertEqual(shape.action, "first")
    }

    func testRewrittenMiddleIsDivergedAndNamesTheIndex() {
        let shape = HTTPServer.renderedShape(
            previous: ["aa", "bb", "cc"], current: ["aa", "bb", "zz"])
        XCTAssertEqual(shape.lcp, 2)
        XCTAssertEqual(shape.action, "diverged")
    }

    /// A shorter array cannot be an append even if the shared prefix matches.
    func testTruncationIsDiverged() {
        let shape = HTTPServer.renderedShape(
            previous: ["aa", "bb", "cc"], current: ["aa", "bb"])
        XCTAssertEqual(shape.lcp, 2)
        XCTAssertEqual(shape.action, "diverged")
    }
}

/// Element substitution criteria (owner 2026-12-03, gate removed).
///
/// Two structural conditions only: the rendered array is byte-identical to the
/// client's, and the digest is non-empty and differs from the original. How much
/// a digest shortens is not the loop's call: mechanical digest is deterministic,
/// millisecond, zero model calls, and a trim is still a digest. The earlier
/// "must really shrink" rule was a self-set gate and is gone.
final class ElementDigestSubstitutionTests: XCTestCase {
    private var previousHome: String?
    private var homeURL: URL!

    override func setUpWithError() throws {
        previousHome = ProcessInfo.processInfo.environment["SIMIGO_HOME"]
        homeURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(
                "simigo-element-sub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: homeURL, withIntermediateDirectories: true)
        setenv("SIMIGO_HOME", homeURL.path, 1)
        VolatileElementSessions.reset()
    }

    override func tearDownWithError() throws {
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

    private func message(role: String, text: String) -> JSONValue {
        .object([
            "role": .string(role),
            "content": .string(text),
            "tool_call_id": .string("call-1"),
        ])
    }

    /// An element that only trims still folds: digest != original is a real substitution.
    func testTrimOnlyElementIsSubstituted() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-sub-trim"
        // ~140-char tool reading (codex-sized), one newline at each end: far below
        // the tool fold floor, so `elementDigest` only trims it.
        let short = "\n" + String(repeating: "读数一行", count: 34) + "\n"
        XCTAssertLessThan(short.count, 1260, "the fixture must stay under the fold floor")
        let original: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "问1"),
            message(role: "tool", text: short),
            message(role: "user", text: "问2"),
        ]

        let substituted = try XCTUnwrap(try server.elementSubstitutedMessages(
            db: db, sessionID: session,
            original: original, messages: original,
            needIndex: 3, from: 0))

        XCTAssertEqual(substituted.count, original.count, "element count unchanged")
        XCTAssertEqual(
            substituted[2].object?["content"]?.string,
            short.trimmingCharacters(in: .whitespacesAndNewlines),
            "trim counts: this is the element the removed gate used to skip")
        // The question and system are anchors, never rewritten.
        XCTAssertEqual(substituted[0].object?["content"]?.string, "sys")
        XCTAssertEqual(substituted[1].object?["content"]?.string, "问1")
        XCTAssertEqual(substituted[3].object?["content"]?.string, "问2")
    }

    /// The element-less request must not prune. Pruning with an empty keep set wiped
    /// the session (qoder 0e124ca9: 139 rows at 07:30, 0 rows after a messages=2
    /// suggestion call), so the next real turn resent every leg raw.
    func testElementlessRequestKeepsDigestTable() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-less-side-call"
        let readout = "\n" + String(repeating: "读数一行", count: 34) + "\n"
        let real: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "问1"),
            message(role: "tool", text: readout),
            message(role: "user", text: "问2"),
        ]
        _ = try server.elementSubstitutedMessages(
            db: db, sessionID: session,
            original: real, messages: real, needIndex: 3, from: 0)
        XCTAssertEqual(
            try db.elementDigests(sessionID: session).count, 1, "one row registered first")

        let side: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "给这段对话起个标题"),
        ]
        _ = try server.elementSubstitutedMessages(
            db: db, sessionID: session,
            original: side, messages: side, needIndex: 1, from: 0)
        XCTAssertEqual(
            try db.elementDigests(sessionID: session).count, 1,
            "a side call keeps nothing, but must not wipe the table")
    }

    /// Large and small tool readings in one round both fold; count, order and role unchanged.
    func testMixedElementsAreBothSubstituted() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-sub-mixed"
        let long = String(repeating: "工具读数明细一行", count: 200)   // 1600 chars
        XCTAssertGreaterThan(long.count, 1260, "the fixture must exceed the tool fold floor")
        let short = "\n  ok  \n"
        let original: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "问1"),
            message(role: "tool", text: long),
            message(role: "tool", text: short),
            message(role: "user", text: "问2"),
        ]

        let substituted = try XCTUnwrap(try server.elementSubstitutedMessages(
            db: db, sessionID: session,
            original: original, messages: original,
            needIndex: 4, from: 0))

        XCTAssertEqual(substituted.count, original.count, "element count unchanged")
        let folded = try XCTUnwrap(substituted[2].object?["content"]?.string)
        XCTAssertLessThan(folded.count, long.count, "a large reading still really shrinks")
        // v2 renders legs via MechanicalDigest, tagged `[leg v2 …]` or the `[leg raw …]`
        // fallback, not v1's `[element digest ·tool`.
        XCTAssertTrue(
            folded.hasPrefix("[leg "),
            "folded text must identify itself: \(folded.prefix(40))")
        XCTAssertEqual(
            substituted[3].object?["content"]?.string, "ok",
            "a small reading folds on trim too: no room-making gate")
    }

    /// Element already canonical (trim is a no-op): nothing folds, no empty digest stored.
    func testCanonicalElementIsLeftByteIdentical() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-sub-canonical"
        let original: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "问1"),
            message(role: "tool", text: "ok"),
            message(role: "user", text: "问2"),
        ]

        let substituted = try server.elementSubstitutedMessages(
            db: db, sessionID: session,
            original: original, messages: original,
            needIndex: 3, from: 0)

        XCTAssertNil(substituted, "identical bytes leave nothing to substitute")
    }

    /// When the client stops resending an element, its digest row is dropped (owner 2026-12-03).
    ///
    /// Element digests summarise a volatile process: an agent that concludes often
    /// drops intermediate tool rounds from the array, and no renderer references those
    /// rows. Keeping them is not insurance but dead weight — recomputing from content
    /// is byte-identical anyway.
    func testDigestsOfDroppedElementsArePruned() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-prune"
        let first = String(repeating: "长读数一行", count: 300)
        let second = String(repeating: "另一段读数", count: 300)
        let withTools: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "问1"),
            message(role: "tool", text: first),
            message(role: "tool", text: second),
            message(role: "user", text: "问2"),
        ]
        _ = try server.elementSubstitutedMessages(
            db: db, sessionID: session,
            original: withTools, messages: withTools,
            needIndex: 4, from: 0)
        XCTAssertEqual(try db.elementDigests(sessionID: session).count, 2)

        // Mutation: both tool rounds vanish, only the final answer remains.
        let mutated: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "问1"),
            message(role: "assistant", text: "最终结论"),
            message(role: "user", text: "问2"),
        ]
        _ = try server.elementSubstitutedMessages(
            db: db, sessionID: session,
            original: mutated, messages: mutated,
            needIndex: 3, from: 0)

        let remaining = try db.elementDigests(sessionID: session)
        XCTAssertEqual(remaining.count, 1, "digests of dropped tool rounds are cleared")
        XCTAssertEqual(
            remaining.values.first, "最终结论",
            "only the final answer's own digest survives")
    }

    /// The probe records shape only: vanished count is a key-set difference; no body text is stored.
    func testProbeCountsVanishedElementsAndNeverWritesContent() throws {
        let db = try openDatabase()
        defer { db.close() }
        let session = "probe-\(UUID().uuidString)"
        func key(_ text: String) -> String {
            HTTPServer.elementKey(
                role: "tool", textSHA256: TurnDigestText.sourceSHA256(text))
        }
        let secret = "SECRET-BODY-\(UUID().uuidString)"
        let messages: [Any] = [
            ["role": "tool", "content": secret],
            ["role": "assistant", "content": "中间结论"],
        ]
        PromptShapeProbe.record(
            db: db, session: session, messages: messages,
            roles: ["tool": 1, "assistant": 1],
            liveKeys: [key(secret), key("中间结论")], known: 2,
            dropped: 0, replaced: 0, window: (2, 3),
            firstUser: "aaaa", previousKeys: nil, reset: false)
        // Mutation: tool rounds vanish, one answer left. One of last round's two keys is gone.
        PromptShapeProbe.record(
            db: db, session: session,
            messages: [["role": "assistant", "content": "中间结论"]],
            roles: ["assistant": 1],
            liveKeys: [key("中间结论")], known: 2,
            dropped: 1, replaced: 1, window: (1, 2),
            firstUser: "aaaa",
            previousKeys: [key(secret), key("中间结论")], reset: false)

        let mine = try db.promptShapes(sessionID: session)
        XCTAssertEqual(mine.count, 2)
        XCTAssertFalse(mine[0].itemsJSON.contains(secret), "the probe stores no content")
        XCTAssertNil(mine[0].prevMissing, "the first request has no previous round")
        XCTAssertEqual(mine[1].prevLive, 2)
        XCTAssertEqual(mine[1].prevMissing, 1, "vanished = previous key set minus this one")
        XCTAssertEqual(mine[1].dropped, 1)
        XCTAssertTrue(mine[1].itemsJSON.contains("\"kind\":\"message\""))
        XCTAssertEqual(mine[1].windowStart, 1)
        XCTAssertEqual(mine[1].windowEnd, 2)
    }

    /// Legs enter the volatile table whether or not they fold (owner 2026-12-03).
    ///
    /// This request's fold interval is empty (no assistant/tool between the two users),
    /// so replacement is necessarily 0. The two legs — one tool_call and its
    /// tool_result — still enter `element_digests` with call_id and name; otherwise
    /// nothing outside the prompt can say which bytes a leg carried, which call it
    /// belongs to, or the sha of its result.
    func testToolLegsAreRecordedBeforeAnyBoundary() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "legs-\(UUID().uuidString)"
        let callArgs = #"{"path":"/tmp/readme.md"}"#
        let array: [JSONValue] = [
            .object(["role": .string("user"), "content": .string("问一")]),
            .object([
                "role": .string("assistant"),
                "content": .string(""),
                "tool_calls": .array([
                    .object([
                        "id": .string("call_1"),
                        "function": .object([
                            "name": .string("read_file"),
                            "arguments": .string(callArgs),
                        ]),
                    ]),
                ]),
            ]),
            .object([
                "role": .string("tool"),
                "tool_call_id": .string("call_1"),
                "content": .string("工具结果正文"),
            ]),
            .object(["role": .string("user"), "content": .string("问二")]),
        ]
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session,
            original: array, messages: array, needIndex: 3)

        let legs = try db.elementLegRows(sessionID: session)
        XCTAssertEqual(legs.count, 2, "both legs enter the volatile table")
        XCTAssertEqual(Set(legs.map(\.kind)), ["tool_call", "tool_result"])
        XCTAssertEqual(Set(legs.compactMap(\.callID)), ["call_1"], "call and result pair through call_id")
        XCTAssertEqual(
            legs.first { $0.kind == "tool_call" }?.name, "read_file")
        XCTAssertEqual(
            legs.first { $0.kind == "tool_result" }?.bytesIn, "工具结果正文".count)
    }

    /// Legs behind the current question: raw on the first hop, digest after (owner 2026-12-03).
    ///
    /// This is where the raw bytes are: in one codex request 87 of 185 elements were
    /// legs carrying 86% of the characters, all behind the current question, beyond the
    /// fold interval's reach. One timing criterion: replace only when the previous
    /// request already stored this digest — the model must read the raw bytes once to
    /// know what to do next.
    func testLegBehindTheQuestionIsReplacedOnlyOnceItsDigestIsKnown() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "leg-tail-\(UUID().uuidString)"
        let reading = String(repeating: "读数行\n", count: 400)
        let array: [JSONValue] = [
            .object(["role": .string("user"), "content": .string("问一")]),
            .object(["role": .string("user"), "content": .string("问二")]),
            .object([
                "role": .string("tool"),
                "tool_call_id": .string("call_9"),
                "content": .string(reading),
            ]),
        ]
        // First hop: leg behind the question, absent from the table -> raw bytes, digest computed only.
        let first = try server.digestSubstitutedMessages(
            db: db, sessionID: session,
            original: array, messages: array, needIndex: 1)
        XCTAssertNil(first, "first hop must send raw bytes, or the model never reads the tool output")
        XCTAssertEqual(try db.elementLegRows(sessionID: session).count, 1,
                       "the computed digest lands in the volatile table")

        // Second hop: same leg returns, digest now known -> replace.
        let second = try server.digestSubstitutedMessages(
            db: db, sessionID: session,
            original: array, messages: array, needIndex: 1)
        let out = try XCTUnwrap(second)
        XCTAssertEqual(out.count, array.count, "substitution keeps the array shape")
        XCTAssertEqual(out[0], array[0], "question bytes untouched")
        XCTAssertEqual(out[1], array[1], "question bytes untouched")
        let replacedText = try XCTUnwrap(out[2].object?["content"]?.string)
        XCTAssertNotEqual(replacedText, reading)
        XCTAssertTrue(replacedText.hasPrefix("[leg "),
                      "what lands is the digest, not another truncation of the raw text")
        XCTAssertLessThan(replacedText.count, reading.count)
        // The fold interval is empty; only the leg was replaced. `replaced` in the
        // shape row is the interval's number, so it must stay 0 — a leg counted as a
        // fold made `elements=0 replaced=N` and corrupted the stability reading.
        let shapes = try db.promptShapes(sessionID: session)
        XCTAssertEqual(shapes.last?.replaced, 0,
                       "a leg behind the question is not a fold in prompt_shapes")
        XCTAssertEqual(shapes.last?.messages, array.count)
    }

    /// Single question: history has nothing foldable, the leg still folds (owner 2026-12-03).
    ///
    /// Measured on qoder 2026-12-03: one question plus a long tool chain, trunkEnd ==
    /// needIndex, and the early return shut the tail loop off — 32 requests replaced 0,
    /// array chars climbing 43k to 49k, 25 legs entering the prompt raw. This case keeps
    /// "history not foldable" separate from "nothing to do in this request".
    func testLegInSingleQuestionSessionIsReplacedOnceDigestKnown() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "leg-single-\(UUID().uuidString)"
        let reading = String(repeating: "读数行\n", count: 400)
        let array: [JSONValue] = [
            .object(["role": .string("system"), "content": .string("sys")]),
            .object(["role": .string("user"), "content": .string("问一")]),
            .object([
                "role": .string("tool"),
                "tool_call_id": .string("call_1"),
                "content": .string(reading),
            ]),
        ]
        // First hop: leg absent from the table -> not a byte changes, digest computed only.
        let first = try server.digestSubstitutedMessages(
            db: db, sessionID: session, original: array, messages: array, needIndex: 1)
        XCTAssertEqual(first, array, "first hop must go out verbatim")
        XCTAssertEqual(try db.elementLegRows(sessionID: session).count, 1,
                       "a leg is registered on arrival, or it never sees a second hop")

        // Second hop: same leg returns -> replaced by its digest.
        let second = try server.digestSubstitutedMessages(
            db: db, sessionID: session, original: array, messages: array, needIndex: 1)
        let out = try XCTUnwrap(second, "in a single-question session the leg folds on its second hop")
        XCTAssertEqual(out.count, array.count, "substitution keeps the array shape")
        XCTAssertEqual(out[0], array[0], "system untouched")
        XCTAssertEqual(out[1], array[1], "question bytes untouched")
        XCTAssertTrue(
            try XCTUnwrap(out[2].object?["content"]?.string).hasPrefix("[leg "),
            "the digest is what lands")
    }

    /// With no history in the array (the shape after compaction or reconnect), digests
    /// are reclaimed from the array too.
    ///
    /// This path used to delete nothing: only the element path pruned, and a compacted
    /// request never reaches it. Owner 2026-12-03: which tool results really entered the
    /// array is observable, everything else is dead rows — recovering fact, not losing
    /// evidence.
    ///
    /// Reclaim happens on the NEXT request that carries elements, not on the empty one:
    /// an empty array is either a compacted conversation or a side call (title,
    /// suggestion), structurally the same. Pruning with an empty keep set wipes the
    /// table, and the price is resending every leg raw and moving the prefix; a stale
    /// row only costs space. So the empty request observes and touches nothing.
    func testDigestsOfDroppedElementsArePrunedWithoutAnchorableHistory() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-prune-noanchor"
        let toolText = String(repeating: "中间读数", count: 400)
        let toolKey = HTTPServer.elementKey(
            role: "tool", textSHA256: TurnDigestText.sourceSHA256(toolText))
        try db.storeElementDigests(
            sessionID: session,
            rows: [(
                key: toolKey,
                role: "tool",
                textSHA256: TurnDigestText.sourceSHA256(toolText),
                digest: TurnDigestText.elementDigest(role: "tool", text: toolText),
                bytesIn: toolText.count,
                bytesOut: TurnDigestText.elementDigest(role: "tool", text: toolText).count
            )])
        XCTAssertEqual(try db.elementDigests(sessionID: session).count, 1)

        // Current question only: no history left in the array.
        let collapsed: [JSONValue] = [message(role: "user", text: "问1")]
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session,
            original: collapsed, messages: collapsed, needIndex: 0)
        XCTAssertEqual(
            try db.elementDigests(sessionID: session).count, 1,
            "an empty request only observes: it looks the same as a side call")

        // The next request with elements reclaims by its own array: rows gone from it are dropped then.
        let resumed: [JSONValue] = [
            message(role: "user", text: "问1"),
            message(role: "assistant", text: "答1"),
        ]
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session,
            original: resumed, messages: resumed, needIndex: 2)
        XCTAssertNil(
            try db.elementDigests(sessionID: session)[toolKey],
            "rows for elements absent from the array are dropped")
    }

    /// A different first user question is another conversation: the volatile table is void (owner 2026-12-03).
    ///
    /// Not keyed on window id or element overlap — if the question does not match, old
    /// tool results have nothing to do with the current prompt; keeping them wastes space.
    func testNewFirstQuestionVoidsVolatileRows() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-reset"
        let toolText = String(repeating: "旧对话的读数", count: 300)
        let digest = TurnDigestText.elementDigest(role: "tool", text: toolText)
        try db.storeElementDigests(
            sessionID: session,
            rows: [(key: HTTPServer.elementKey(
                role: "tool",
                textSHA256: TurnDigestText.sourceSHA256(toolText)),
                role: "tool",
                textSHA256: TurnDigestText.sourceSHA256(toolText),
                digest: digest, bytesIn: toolText.count,
                bytesOut: digest.count)])
        XCTAssertEqual(try db.elementDigests(sessionID: session).count, 1)

        // First conversation: question A.
        let conversationA: [JSONValue] = [
            message(role: "user", text: "问句A"),
            message(role: "assistant", text: "答复A"),
            message(role: "user", text: "追问A"),
        ]
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session,
            original: conversationA, messages: conversationA, needIndex: 2)

        // Same session id, head now question B: another conversation.
        let conversationB: [JSONValue] = [
            message(role: "user", text: "问句B"),
            message(role: "assistant", text: "答复B"),
            message(role: "user", text: "追问B"),
        ]
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session,
            original: conversationB, messages: conversationB, needIndex: 2)

        let remaining = try db.elementDigests(sessionID: session)
        XCTAssertFalse(
            remaining.values.contains(digest),
            "a different conversation must not keep the old volatile digests")
    }
    /// Question-less continuation (tool loop): no question anchors a fold
    /// interval, but the legs still fold. Before the fix the render was skipped,
    /// so a compacted long loop forwarded the whole array raw
    /// (52 requests, 0 ELEMENT_PREFIX, 2026-12-04 11:45-12:03).
    func testQuestionlessContinuationFoldsKnownLegs() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "questionless-\(UUID().uuidString)"
        let reading = String(repeating: "读数行\n", count: 400)
        let array: [JSONValue] = [
            .object(["role": .string("system"), "content": .string("sys")]),
            .object([
                "role": .string("user"),
                "content": .string(
                    "Another language model started to solve this problem and produced a summary"),
            ]),
            .object([
                "role": .string("tool"),
                "tool_call_id": .string("call_7"),
                "content": .string(reading),
            ]),
        ]
        // First hop: unseen leg goes out raw; digest is computed and stored only.
        XCTAssertNil(
            try server.elementOnlySubstitutedMessages(
                db: db, sessionID: session, original: array),
            "first hop must send raw bytes, or the model never reads the tool output")
        XCTAssertEqual(try db.elementLegRows(sessionID: session).count, 1,
                       "computed digest must land in the volatile table")

        // Second hop: same leg returns -> replaced, user bytes untouched.
        let out = try XCTUnwrap(try server.elementOnlySubstitutedMessages(
            db: db, sessionID: session, original: array))
        XCTAssertEqual(out.count, array.count, "substitution keeps the array shape")
        XCTAssertEqual(out[0], array[0], "system bytes untouched")
        XCTAssertEqual(out[1], array[1], "user bytes untouched")
        let replaced = try XCTUnwrap(out[2].object?["content"]?.string)
        XCTAssertNotEqual(replaced, reading)
        XCTAssertLessThan(replaced.count, reading.count)
    }
}
