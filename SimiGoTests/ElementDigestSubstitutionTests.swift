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
        ])
    }

    private func fold(
        _ server: HTTPServer, _ db: ESISDatabase, _ session: String,
        _ array: [JSONValue]
    ) throws -> [JSONValue] {
        try server.elementFoldedMessages(
            db: db, sessionID: session, original: array, array: array,
            needIndex: array.count, recordShape: false,
            wire: "chat", windowTokens: nil)
    }

    /// Long single-line text: over the head/tail budget, under the line-count floor.
    private func longReading(_ seed: String) -> String {
        // Over the head/tail floor (900 + 240 + 120 bytes): under it the tool
        // rule is identity by contract, and the fixture would test nothing.
        String(repeating: seed, count: 700) + "\n" + String(repeating: seed, count: 80)
    }

    /// The fold is a function of the array, not of what arrived before it: an
    /// element folds the round it arrives, not the round after.
    func testElementFoldsTheRoundItArrives() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-first-sight"
        let original: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "问1"),
            message(role: "tool", text: longReading("读数")),
            message(role: "user", text: "问2"),
        ]

        let folded = try fold(server, db, session, original)

        XCTAssertEqual(folded.count, original.count, "element count unchanged")
        XCTAssertLessThan(
            folded[2].object?["content"]?.string?.count ?? .max,
            original[2].object?["content"]?.string?.count ?? 0,
            "the tool element folds on first sight")
        XCTAssertEqual(folded[0].object?["content"]?.string, "sys")
        XCTAssertEqual(folded[1].object?["content"]?.string, "问1")
        XCTAssertEqual(folded[3].object?["content"]?.string, "问2")
        XCTAssertEqual(try db.elementDigests(sessionID: session).count, 1,
                       "one row per folded element")
    }

    /// Deleting the cache changes nothing: a miss recomputes, it does not render
    /// different bytes. This is what makes the table a cache and not a criterion.
    func testCacheMissRendersTheSameBytesAsAHit() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-cache-pure"
        let array: [JSONValue] = [
            message(role: "user", text: "问1"),
            message(role: "tool", text: longReading("读数")),
            message(role: "assistant", text: longReading("回答")),
        ]

        let first = try fold(server, db, session, array)
        XCTAssertFalse(try db.elementDigests(sessionID: session).isEmpty)

        _ = try db.clearElementDigests(sessionID: session)
        XCTAssertTrue(try db.elementDigests(sessionID: session).isEmpty)

        let second = try fold(server, db, session, array)
        XCTAssertEqual(first, second, "hit and miss must render the same bytes")
    }

    /// Tool-call arguments are part of the prompt and carry most of its bytes;
    /// they fold like content, and the call keeps id, name and position.
    func testToolCallArgumentsFoldAndKeepIdentity() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-tool-call-args"
        let arguments = longReading("参数")
        let array: [JSONValue] = [
            message(role: "user", text: "问1"),
            .object([
                "role": .string("assistant"),
                "content": .string(""),
                "tool_calls": .array([
                    .object([
                        "id": .string("call-1"),
                        "type": .string("function"),
                        "function": .object([
                            "name": .string("read_file"),
                            "arguments": .string(arguments),
                        ]),
                    ]),
                ]),
            ]),
        ]

        let folded = try fold(server, db, session, array)

        guard case .array(let calls)? = folded[1].object?["tool_calls"],
              let call = calls.first?.object,
              let function = call["function"]?.object
        else { return XCTFail("tool_calls shape must survive the fold") }
        XCTAssertEqual(call["id"]?.string, "call-1")
        XCTAssertEqual(function["name"]?.string, "read_file")
        XCTAssertLessThan(
            function["arguments"]?.string?.count ?? .max, arguments.count,
            "arguments fold like content")
        XCTAssertEqual(folded.count, array.count)
    }

    /// A message that already carries a digest is left alone: folding a summary
    /// again would put two levels of summary in one slot and move every round.
    func testRenderedDigestIsNotFoldedAgain() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-double-fold"
        let digest = "[Earlier turn t3 digest] " + longReading("摘要")
        let array: [JSONValue] = [
            message(role: "user", text: "问1"),
            message(role: "assistant", text: digest),
        ]

        let folded = try fold(server, db, session, array)

        XCTAssertEqual(folded[1].object?["content"]?.string, digest)
        XCTAssertTrue(try db.elementDigests(sessionID: session).isEmpty,
                      "an already-rendered digest writes no cache row")
    }

    /// Below the fold floor the digest is the element itself; identity writes
    /// nothing and changes nothing.
    func testShortElementIsIdentity() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-identity"
        let array: [JSONValue] = [
            message(role: "user", text: "问1"),
            message(role: "assistant", text: "好的"),
        ]

        let folded = try fold(server, db, session, array)

        XCTAssertEqual(folded, array)
        XCTAssertTrue(try db.elementDigests(sessionID: session).isEmpty)
    }
}
