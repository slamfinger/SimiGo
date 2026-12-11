import Foundation
import SQLite3
import Network
import XCTest
import LOCALBCore
import SimiGoRuntimeContract

@testable import SimiGo

/// "Reuse when possible, don't call the model" at the REAL product HTTP entry: an exact repeat of a
/// question already answered in this information scope is served from the
/// settled result with ZERO generation calls — on both Responses wire paths,
/// because most Agents stream by default.
///
/// Every assertion goes through the real dispatch:
///
///   signed HTTPS POST /v1/responses
///     -> HTTPServer.route -> handleResponses(Non)Streaming
///     -> prepareInformationTurn (real ES demand + IS resolve)
///     -> reusableAnswer gate (same question + live settlement/dependency; identity is provenance)
///     -> completed response carrying `simigo.model_calls = 0`
///
/// The only substituted component is generation (a counter, never a model).
///
/// Runs only with the three isolated roots injected (`SIMIGO_HOME`,
/// `SIMIGO_CACHE_ROOT`, `SIMIGO_STATE_GRAPH_STORE`); otherwise XCTSkip.
final class ResponsesAnswerReuseHTTPTests: XCTestCase {

    private let port = 59_372

    private var isolationRoot: URL!
    private var modelPath: String!
    private var otherModelPath: String!
    private var host: LOCALBAuthorizedE2E.Host!
    private var stub: Stub!

    private final class Stub: @unchecked Sendable {
        private let lock = NSLock()
        private var _generate = 0
        private var _warmDigest = 0
        nonisolated(unsafe) var text = ""
        nonisolated(unsafe) var digestText = """
        摘要：本轮结论已进入信息空间，后续轮次可以通过 Digest 替换已结算历史。
        关键词：信息空间 摘要 结算 检索 流式 非流式
        """
        func bump() { lock.withLock { _generate += 1 } }
        func bumpWarmDigest() { lock.withLock { _warmDigest += 1 } }
        var generate: Int { lock.withLock { _generate } }
        var warmDigest: Int { lock.withLock { _warmDigest } }
    }

    private struct Outcome {
        let status: Int
        let body: [String: Any]
        let raw: Data
        let generate: Int

        var simigo: [String: Any]? { body["simigo"] as? [String: Any] }

        var outputText: String? {
            guard let output = body["output"] as? [[String: Any]],
                  let content = output.first?["content"] as? [[String: Any]]
            else { return nil }
            return content.first?["text"] as? String
        }
    }

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["SIMIGO_HOME"], !home.isEmpty,
              let graphStore = env["SIMIGO_STATE_GRAPH_STORE"], !graphStore.isEmpty,
              let cache = env["SIMIGO_CACHE_ROOT"], !cache.isEmpty,
              home.hasPrefix("/"), graphStore.hasPrefix("/"), cache.hasPrefix("/") else {
            throw XCTSkip(
                "isolated roots not injected: run through tools/make_isolated_xctestrun.py "
                + "so no real model or user state is touched")
        }
        isolationRoot = URL(fileURLWithPath: (home as NSString).standardizingPath, isDirectory: true)
        XCTAssertTrue(
            ManagedPaths.databaseURL.path.hasPrefix(isolationRoot.path),
            "authoritative store resolves outside the isolation root")
        try DigestSchedulerTestGuard.install()

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SimiGoAnswerReuse-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"model_type":"answer-reuse-http-model-free-stand-in"}"#.utf8)
            .write(to: dir.appendingPathComponent("tokenizer.adapter.json"))
        modelPath = dir.path

        // A second engine whose tokenizer artifacts differ: its identity is
        // distinct, which is what a swapped local model looks like to ES/IS.
        let other = FileManager.default.temporaryDirectory
            .appendingPathComponent("SimiGoAnswerReuse-other-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data(#"{"model_type":"cross-model-stand-in-B"}"#.utf8)
            .write(to: other.appendingPathComponent("tokenizer.adapter.json"))
        otherModelPath = other.path

        host = try LOCALBAuthorizedE2E.makeHost()
        let stub = Stub()
        stub.text = "SETTLED-ANSWER-7F3"
        self.stub = stub
    }

    override func tearDown() async throws {
        try await DigestSchedulerTestGuard.tearDown()
        if let modelPath { try? FileManager.default.removeItem(atPath: modelPath) }
        if let otherModelPath { try? FileManager.default.removeItem(atPath: otherModelPath) }
        stub = nil
        host = nil
        try await super.tearDown()
    }

    // MARK: - Server + real authorized requests

    /// One server per test: the listener is started once and every request in
    /// the test goes through the real signed HTTP entry. `identityPath` and
    /// `stub` let a test stand up a SECOND engine (a swapped local model), so
    /// identity is exercised through the same real dispatch.
    @MainActor
    private func withServer(
        identityPath: String? = nil,
        stub activeStub: Stub? = nil,
        _ run: () async throws -> Void
    ) async throws {
        let stub = activeStub ?? self.stub!
        self.stub = stub
        let identity = ProducerIdentity.identity(fromPath: identityPath ?? modelPath)
        let server = HTTPServer(
            port: port,
            modelId: "answer-reuse-http-test",
            generateHandler: { _, _, sessionId, _, _, _, _, onChunk, _, _ in
                // Keep answer-generation counts separate from the digest lane.
                if sessionId == "simigo-turn-digest" {
                    stub.bumpWarmDigest()
                    onChunk(stub.digestText)
                    return GenerationResult(
                        text: stub.digestText, usage: nil, completion: .complete)
                }
                stub.bump()
                onChunk(stub.text)
                return GenerationResult(text: stub.text, usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, target in
                SessionCacheMetadata(
                    storageKey: "t/\(target)", modelId: "answer-reuse-http-test",
                    savedAt: Date(), history: [])
            },
            deleteBranchHandler: { _, _, _, _ in
                BranchDeletionOutcome(
                    deletedBranch: "", hadLiveSession: false,
                    hadCheckpointFile: false, generation: 1,
                    remainingLiveBranches: [],
                    remainingCheckpointBranches: [])
            },
            listBranchesHandler: { _, _ in (live: [], checkpoints: []) },
            checkHealthHandler: { true },
            informationTurnProducer: {
                InformationTurnProducer(
                    modelIdentity: identity.model, identity: identity)
            }
        )
        server.configureLOCALBTransport(identity: host.identity)
        server.configureLOCALBRequestAuth(
            coordinator: host.coordinator,
            trustedCheckpoint: host.checkpointProvider)
        try server.start()
        try? await Task.sleep(nanoseconds: 200_000_000)
        defer { server.stop() }
        try await run()
    }


    private func executeDatabaseSQL(_ sql: String) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(
            ManagedPaths.databaseURL.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let handle else {
            throw NSError(domain: "ResponsesAnswerReuseHTTPTests", code: Int(openRC))
        }
        // Q2 warm digest writes the ledger asynchronously after the answer
        // settles; wait out its brief write lock instead of failing the read.
        sqlite3_busy_timeout(handle, 5000)
        defer { sqlite3_close_v2(handle) }
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &error)
        guard rc == SQLITE_OK else {
            let message = error.map { String(cString: $0) }
                ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(error)
            throw NSError(domain: "ResponsesAnswerReuseHTTPTests", code: Int(rc),
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    @MainActor
    private func dispatch(_ body: [String: Any]) async throws -> Outcome {
        let stub = stub!
        let payload = try JSONSerialization.data(withJSONObject: body)
        var lastError: Error?
        var responseData: Data?
        var httpResponse: HTTPURLResponse?
        for _ in 0..<3 {
            do {
                let result = try await LOCALBAuthorizedE2E.send(
                    host: host, port: port, method: "POST",
                    path: "/v1/responses",
                    contentType: "application/json", body: payload)
                responseData = result.0
                httpResponse = result.1
                break
            } catch let error as URLError
            where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
                lastError = error
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        let sent = try XCTUnwrap(
            httpResponse,
            "authorized request never reached the server: \(String(describing: lastError))")
        let data = responseData ?? Data()
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return Outcome(status: sent.statusCode, body: json, raw: data, generate: stub.generate)
    }

    private func requestBody(session: String, input: String, stream: Bool = false) -> [String: Any] {
        [
            "model": "answer-reuse-http-test",
            "input": input,
            "session_id": session,
            "stream": stream,
        ]
    }

    /// Wait for the warm producer's durable IS write, not merely its model-call
    /// counter. The response handler awaits the digest lane after putting the
    /// completed wire response on the socket/send queue.
    @MainActor
    private func waitForWarmDigest(
        session: String
    ) async throws -> ESISDatabase.TurnDigestRecord {
        let db = try XCTUnwrap(ExecutionStateGraphStore().esis)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let digest = try db.turnDigest(sessionID: session, turnIndex: 1) {
                return digest
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Responses did not persist warm Digest for \(session)")
        throw XCTSkip("warm Digest missing")
    }


    // Both Responses wire modes must use the same settle-time warm producer
    // as Chat. Checking the durable digest row catches a dropped LiveDigestJob
    // as well as a producer call that never completes its IS write.
    @MainActor
    func testGeneratedTurnsWarmDigestOnBothResponsesWires() async throws {
        let previousWarm = ProcessInfo.processInfo.environment["SIMIGO_DIGEST_WARM"]
        let previousSubstitution = ProcessInfo.processInfo.environment[
            "SIMIGO_DIGEST_PREFIX_SUBSTITUTION"]
        setenv("SIMIGO_DIGEST_WARM", "1", 1)
        setenv("SIMIGO_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        defer {
            if let previousWarm { setenv("SIMIGO_DIGEST_WARM", previousWarm, 1) }
            else { unsetenv("SIMIGO_DIGEST_WARM") }
            if let previousSubstitution {
                setenv("SIMIGO_DIGEST_PREFIX_SUBSTITUTION", previousSubstitution, 1)
            } else {
                unsetenv("SIMIGO_DIGEST_PREFIX_SUBSTITUTION")
            }
        }

        let nonStreamingSession = "responses-digest-json-\(UUID().uuidString)"
        let streamingSession = "responses-digest-sse-\(UUID().uuidString)"
        let expectedDigest = TurnDigestText.mechanical(
            question: "what was decided", answer: "SETTLED-ANSWER-7F3").digest

        try await withServer {
            let json = try await dispatch(requestBody(
                session: nonStreamingSession, input: "what was decided"))
            XCTAssertEqual(json.status, 200, String(decoding: json.raw, as: UTF8.self))
            XCTAssertEqual(json.outputText, "SETTLED-ANSWER-7F3")
            XCTAssertEqual(json.generate, 1)
            let jsonDigest = try await waitForWarmDigest(session: nonStreamingSession)
            XCTAssertEqual(jsonDigest.lane, "mechanical",
                           "the settle-time digest is mechanical, not model-generated")
            XCTAssertEqual(jsonDigest.digest, expectedDigest)
            XCTAssertEqual(self.stub.warmDigest, 0,
                           "digest production must not call the model")

            let stream = try await dispatch(requestBody(
                session: streamingSession, input: "what was decided", stream: true))
            XCTAssertEqual(stream.status, 200, String(decoding: stream.raw, as: UTF8.self))
            XCTAssertTrue(String(decoding: stream.raw, as: UTF8.self).contains("response.completed"))
            XCTAssertEqual(stream.generate, 2)
            let streamDigest = try await waitForWarmDigest(session: streamingSession)
            XCTAssertEqual(streamDigest.lane, "mechanical")
            XCTAssertEqual(streamDigest.digest, expectedDigest,
                           "both Responses wires write the same mechanical digest")
            XCTAssertEqual(self.stub.warmDigest, 0,
                           "streaming Responses digest production must not call the model")
        }
    }

    // MARK: - 1) Non-streaming: exact repeat is served with zero model calls

    @MainActor
    func testExactRepeatIsServedWithoutModelCall() async throws {
        let session = "reuse-session-\(UUID().uuidString)"

        try await withServer {
            let first = try await dispatch(requestBody(session: session, input: "what is alpha"))
            XCTAssertEqual(first.status, 200, String(decoding: first.raw, as: UTF8.self))
            XCTAssertEqual(first.generate, 1, "the first turn generates")
            XCTAssertEqual(first.outputText, "SETTLED-ANSWER-7F3")
            XCTAssertNil(first.body["simigo"], "a generated turn is not a reuse")

            let store = ExecutionStateGraphStore()
            let db = try XCTUnwrap(store.esis)
            let stateAfterFirst = try db.currentChatStateID(sessionID: session)
            let settlementsAfterFirst = try db.readSettlementReceipts().count

            let second = try await dispatch(requestBody(session: session, input: "what is alpha"))
            XCTAssertEqual(second.status, 200, String(decoding: second.raw, as: UTF8.self))
            XCTAssertEqual(second.generate, 1, "an exact repeat must not call the model")
            XCTAssertEqual(second.outputText, "SETTLED-ANSWER-7F3",
                           "the served text is the settled result")

            let block = try XCTUnwrap(second.simigo, "reuse is reported on the wire")
            XCTAssertEqual(block["answer_reuse"] as? Bool, true)
            XCTAssertEqual(block["model_calls"] as? Int, 0)
            let demandID = try XCTUnwrap(block["demand_id"] as? String)
            let settlementID = try XCTUnwrap(block["settlement_id"] as? String)
            XCTAssertEqual(block["source_state_id"] as? String, stateAfterFirst,
                           "the source is the state that produced the answer")

            XCTAssertEqual(try db.currentChatStateID(sessionID: session), stateAfterFirst,
                           "serving a reused answer is a read: it creates no ES state")
            XCTAssertEqual(try db.readSettlementReceipts().count, settlementsAfterFirst,
                           "serving a reused answer writes no new settlement")

            let event = try XCTUnwrap(db.informationReuseEvent(demandID: demandID))
            XCTAssertEqual(event.sourceSettlementID, settlementID)
            XCTAssertEqual(event.modelCalls, 0)

            // A different question is not an exact repeat and still generates.
            let third = try await dispatch(requestBody(session: session, input: "what is beta"))
            XCTAssertEqual(third.status, 200, String(decoding: third.raw, as: UTF8.self))
            XCTAssertEqual(third.generate, 2, "a different question runs the ordinary path")
            XCTAssertNil(third.body["simigo"])
        }
    }

    // MARK: - 2) Streaming: same zero-call contract on the event wire

    @MainActor
    func testStreamingRepeatIsServedWithoutModelCall() async throws {
        let session = "reuse-stream-\(UUID().uuidString)"

        try await withServer {
            let first = try await dispatch(
                requestBody(session: session, input: "where is the exit"))
            XCTAssertEqual(first.status, 200, String(decoding: first.raw, as: UTF8.self))
            XCTAssertEqual(first.generate, 1)

            let second = try await dispatch(
                requestBody(session: session, input: "where is the exit", stream: true))
            XCTAssertEqual(second.status, 200, String(decoding: second.raw, as: UTF8.self))
            XCTAssertEqual(second.generate, 1, "a streaming exact repeat must not call the model")

            let sse = String(decoding: second.raw, as: UTF8.self)
            XCTAssertTrue(sse.contains("response.created"),
                          "the client still sees a full event chain")
            XCTAssertTrue(sse.contains("answer_reuse"), "reuse is reported on the stream")
            XCTAssertTrue(sse.contains("SETTLED-ANSWER-7F3"), "the settled text is streamed")
            XCTAssertTrue(sse.contains("response.completed"),
                          "a reuse terminates with response.completed")
            XCTAssertFalse(sse.contains("response.failed"), "a reuse is not a failure")
        }
    }

    // MARK: - 3) A swapped engine reads the same settled text

    /// Replace the local model and ask the SAME question in the SAME session:
    /// the settled result is a semantic result, so it is still served with zero
    /// model calls, and the engine now in use is what the reuse row records.
    /// Producer identity is provenance (P2 §5.32), never a reuse condition.
    @MainActor
    func testDifferentProducerIdentityStillReusesSettledText() async throws {
        let session = "reuse-identity-\(UUID().uuidString)"
        let stubA = Stub()
        stubA.text = "MODEL-A-ANSWER"
        let stubB = Stub()
        stubB.text = "MODEL-B-ANSWER"

        try await withServer(stub: stubA) {
            let first = try await dispatch(
                requestBody(session: session, input: "what is gamma"))
            XCTAssertEqual(first.status, 200, String(decoding: first.raw, as: UTF8.self))
            XCTAssertEqual(first.generate, 1)
            XCTAssertEqual(first.outputText, "MODEL-A-ANSWER")
            XCTAssertNil(first.body["simigo"], "the first turn is a generation")
        }

        // The first listener must be gone before the second binds the port.
        try? await Task.sleep(nanoseconds: 300_000_000)

        try await withServer(identityPath: otherModelPath, stub: stubB) {
            let second = try await dispatch(
                requestBody(session: session, input: "what is gamma"))
            XCTAssertEqual(second.status, 200, String(decoding: second.raw, as: UTF8.self))
            XCTAssertEqual(second.generate, 0,
                           "a reuse spends no model call, whichever engine asks")
            XCTAssertEqual(second.outputText, "MODEL-A-ANSWER",
                           "the settled text is the settled result, not the current engine's guess")
            let block = try XCTUnwrap(second.simigo, "reuse is reported on the wire")
            XCTAssertEqual(block["answer_reuse"] as? Bool, true)
            XCTAssertEqual(block["model_calls"] as? Int, 0)
            XCTAssertEqual(stubB.generate, 0,
                           "the engine in use was never asked to generate")
        }
    }

    // MARK: - 4) A tool continuation is never served from the settled answer

    /// D-1: after a settled answer, the follow-up that appends the tool output
    /// must reach generation. Before the fix the unchanged user text made the
    /// reuse gate serve the old text, and the tool loop ended without a call.
    ///
    /// The precondition is proven before the continuation is sent: the store
    /// holds an ADVANCED demand for this exact session and question backed by a
    /// valid settlement, and an ordinary repeat is actually served from it with
    /// zero model calls. Only then does the same question in tool-continuation
    /// form have to generate, so a pass can only come from the guard — a gate
    /// that missed fails the repeat assertions instead of passing silently.
    ///
    /// Both Responses wires carry the guard, so both are exercised: each wire
    /// first proves the same question is reusable there, then requires that the
    /// tool-continuation form of it generates.
    @MainActor
    func testToolContinuationIsNotServedFromSettledAnswer() async throws {
        let session = "reuse-tool-\(UUID().uuidString)"
        let question = "what is epsilon"

        try await withServer {
            let first = try await dispatch(requestBody(session: session, input: question))
            XCTAssertEqual(first.status, 200, String(decoding: first.raw, as: UTF8.self))
            XCTAssertEqual(first.generate, 1, "the first turn generates")
            XCTAssertNil(first.simigo, "the first turn is a generation")

            // Precondition 1 — the authoritative store: this exact question is
            // answered in this session by a still-valid settlement.
            let db = try XCTUnwrap(ExecutionStateGraphStore().esis)
            let answered = try XCTUnwrap(
                db.answeredDemand(sessionID: session, query: question),
                "no reusable answer was published for this session and question")
            let receipt = try XCTUnwrap(
                db.settlementReceipt(answered.answerSettlementID))
            XCTAssertEqual(receipt.validity, "valid")

            // Both ordinary wire forms must reuse the same exact demand before
            // a tool continuation changes the session's current information.
            let repeatTurn = try await dispatch(
                requestBody(session: session, input: question))
            XCTAssertEqual(repeatTurn.status, 200, String(decoding: repeatTurn.raw, as: UTF8.self))
            XCTAssertEqual(repeatTurn.generate, 1,
                           "the exact repeat must be served from the settled answer")
            XCTAssertEqual(repeatTurn.simigo?["answer_reuse"] as? Bool, true)
            XCTAssertEqual(repeatTurn.simigo?["model_calls"] as? Int, 0)
            XCTAssertEqual(repeatTurn.simigo?["settlement_id"] as? String,
                           answered.answerSettlementID,
                           "the repeat was served from the settlement checked above")

            let streamRepeat = try await dispatch(
                requestBody(session: session, input: question, stream: true))
            XCTAssertEqual(streamRepeat.status, 200,
                           String(decoding: streamRepeat.raw, as: UTF8.self))
            XCTAssertEqual(streamRepeat.generate, 1,
                           "an exact streaming retry of the same demand must not call the model")
            let streamRepeatSSE = String(decoding: streamRepeat.raw, as: UTF8.self)
            XCTAssertTrue(streamRepeatSSE.contains("answer_reuse"),
                          "the streaming repeat is served from the settled answer: \(streamRepeatSSE)")
            XCTAssertTrue(streamRepeatSSE.contains("response.completed"))

            // A tool output changes the current turn. Neither wire may reuse
            // the old settled answer once that continuation is present.
            var body = requestBody(session: session, input: question)
            body["input"] = [
                ["role": "user", "content": question],
                ["type": "function_call_output", "call_id": "call-1", "output": "42"],
            ]
            let continuation = try await dispatch(body)
            XCTAssertEqual(continuation.status, 200,
                           String(decoding: continuation.raw, as: UTF8.self))
            XCTAssertEqual(continuation.generate, 2,
                           "a tool continuation must reach the model, not the settled text")
            XCTAssertNil(continuation.body["simigo"],
                         "a tool continuation is not an answer reuse")
            XCTAssertEqual(continuation.outputText, "SETTLED-ANSWER-7F3",
                           "the turn is generated by the engine in use")

            var streamBody = requestBody(session: session, input: question, stream: true)
            streamBody["input"] = [
                ["role": "user", "content": question],
                ["type": "function_call_output", "call_id": "call-2", "output": "42"],
            ]
            let streamContinuation = try await dispatch(streamBody)
            XCTAssertEqual(streamContinuation.status, 200,
                           String(decoding: streamContinuation.raw, as: UTF8.self))
            XCTAssertEqual(streamContinuation.generate, 3,
                           "a streaming tool continuation must reach the model")
            let streamContinuationSSE = String(
                decoding: streamContinuation.raw, as: UTF8.self)
            XCTAssertFalse(streamContinuationSSE.contains("answer_reuse"),
                           "a streaming tool continuation is not an answer reuse")
            XCTAssertTrue(streamContinuationSSE.contains("response.completed"))
        }
    }

    /// A newly committed fact in the shared information space moves today's
    /// retrieval demand. It is not a source of the settled answer, so the answer
    /// stays servable: the gate reads the answer's own settlement and dependency
    /// closure, not the demand id. The model is not called.
    @MainActor
    func testSharedChatGrowthDoesNotRevokeSettledAnswer() async throws {
        let session = "responses-reuse-freshness-\(UUID().uuidString)"

        try await withServer {
            let first = try await dispatch(
                requestBody(session: session, input: "where is the vault"))
            XCTAssertEqual(first.status, 200, String(decoding: first.raw, as: UTF8.self))
            XCTAssertEqual(first.generate, 1)
            XCTAssertNil(first.simigo)

            let db = try XCTUnwrap(ExecutionStateGraphStore().esis)
            let externalSession = "new-information-\(UUID().uuidString)"
            let userID = try db.appendChatMessage(
                sessionID: externalSession, role: "user",
                content: "The vault location has changed", model: nil, createdAt: Date())
            try db.commitChatTurn(
                sessionID: externalSession, userMessageID: userID,
                assistantText: "The vault is now in the east wing.",
                model: nil, createdAt: Date())
            stub.text = "FRESH-RESPONSES-ANSWER-AFTER-IS-CHANGE"

            let second = try await dispatch(
                requestBody(session: session, input: "where is the vault"))
            XCTAssertEqual(second.status, 200, String(decoding: second.raw, as: UTF8.self))
            XCTAssertEqual(second.generate, 1,
                           "the settled answer is still the answer: no model call")
            XCTAssertEqual(second.simigo?["answer_reuse"] as? Bool, true)
            XCTAssertEqual(second.outputText, "SETTLED-ANSWER-7F3",
                           "unrelated chat growth cannot swap in a fresh generation")

            let third = try await dispatch(
                requestBody(session: session, input: "where is the vault"))
            XCTAssertEqual(third.status, 200, String(decoding: third.raw, as: UTF8.self))
            XCTAssertEqual(third.generate, 1,
                           "an exact repeat stays served from the settlement")
            XCTAssertEqual(third.simigo?["answer_reuse"] as? Bool, true)
            XCTAssertEqual(third.outputText, "SETTLED-ANSWER-7F3")
        }
    }


    /// Reuse on either Responses wire requires the database transaction to
    /// commit first. A failed event insert must trigger generation instead of
    /// sending the candidate that was read before the source validity re-check.
    @MainActor
    func testReuseCommitFailureFallsThroughToGenerationOnBothWireModes() async throws {
        let nonStreamingSession = "responses-reuse-commit-failure-\(UUID().uuidString)"
        let streamingSession = "responses-reuse-stream-commit-failure-\(UUID().uuidString)"

        try await withServer {
            let first = try await dispatch(
                requestBody(session: nonStreamingSession, input: "where is the vault", stream: false))
            XCTAssertEqual(first.status, 200, String(decoding: first.raw, as: UTF8.self))
            XCTAssertEqual(first.generate, 1)
            XCTAssertEqual(first.outputText, "SETTLED-ANSWER-7F3")

            let trigger = "fail_responses_reuse_event_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
            try executeDatabaseSQL("""
            CREATE TRIGGER \(trigger)
            BEFORE INSERT ON information_reuse_events
            BEGIN
                SELECT RAISE(ABORT, 'injected Responses answer reuse event failure');
            END;
            """)
            defer { try? executeDatabaseSQL("DROP TRIGGER IF EXISTS \(trigger)") }

            let fresh = "RESPONSES-FRESH-AFTER-REUSE-COMMIT-FAIL"
            stub.text = fresh
            let nonStreaming = try await dispatch(
                requestBody(session: nonStreamingSession, input: "where is the vault", stream: false))
            XCTAssertEqual(nonStreaming.status, 200, String(decoding: nonStreaming.raw, as: UTF8.self))
            XCTAssertEqual(nonStreaming.generate, 2,
                           "non-streaming Responses must generate after a failed reuse commit")
            XCTAssertNil(nonStreaming.simigo)
            XCTAssertEqual(nonStreaming.outputText, fresh)
            XCTAssertFalse(String(decoding: nonStreaming.raw, as: UTF8.self).contains("SETTLED-ANSWER-7F3"))

            let streamFirst = try await dispatch(
                requestBody(session: streamingSession, input: "where is the vault", stream: false))
            XCTAssertEqual(streamFirst.status, 200)
            XCTAssertEqual(streamFirst.generate, 3)
            let streaming = try await dispatch(
                requestBody(session: streamingSession, input: "where is the vault", stream: true))
            XCTAssertEqual(streaming.status, 200)
            XCTAssertEqual(streaming.generate, 4,
                           "streaming Responses must generate after a failed reuse commit")
            let sse = String(decoding: streaming.raw, as: UTF8.self)
            XCTAssertTrue(sse.contains(fresh))
            XCTAssertFalse(sse.contains("SETTLED-ANSWER-7F3"))
            XCTAssertFalse(sse.contains("answer_reuse"))
            XCTAssertTrue(sse.contains("response.completed"))
        }
    }


    /// A failed assistant-turn commit after SSE headers were sent must terminate
    /// as response.failed instead of emitting a completed response.
    @MainActor
    func testStreamingResponsesPersistenceFailureEndsAsFailed() async throws {
        let session = "responses-stream-persist-failure-\(UUID().uuidString)"
        let trigger = "fail_responses_stream_chat_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"

        try await withServer {
            try executeDatabaseSQL("""
            CREATE TRIGGER \(trigger)
            BEFORE INSERT ON chat_messages
            WHEN NEW.role = 'assistant'
            BEGIN
                SELECT RAISE(ABORT, 'injected Responses assistant persistence failure');
            END;
            """)
            defer { try? executeDatabaseSQL("DROP TRIGGER IF EXISTS \(trigger)") }

            let outcome = try await dispatch(
                requestBody(session: session, input: "persist this answer", stream: true))
            let sse = String(decoding: outcome.raw, as: UTF8.self)
            XCTAssertEqual(outcome.status, 200, sse)
            XCTAssertEqual(outcome.generate, 1)
            XCTAssertTrue(sse.contains("response.failed"), sse)
            XCTAssertFalse(sse.contains("response.completed"), sse)
        }
    }

}
