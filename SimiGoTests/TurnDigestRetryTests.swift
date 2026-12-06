import XCTest
import SimiGoRuntimeContract

@testable import SimiGo

/// R11 App-layer regression: one failure because the model was not up yet must **not** be
/// treated as "done". The old code called `finish(job)` in the failure branch, so t61
/// sat in the gap until a human pressed "start".
///
/// Same method as `TurnDigestReceiptTests`: `completeSession` injects a URLProtocol
/// stub, `SIMIGO_HOME` points at a temp root. Here we check queue behavior, not the receipt.
final class TurnDigestRetryTests: XCTestCase {
    private var previousHome: String?
    private var homeURL: URL!
    private var previousSession: URLSession!
    private var previousIdleQuietPeriod: TimeInterval?
    private var previousAdmissionLivenessForTesting: (@Sendable () -> (active: Int, waiting: Int))?
    private var previousTopicSemantics: (@Sendable (String) async throws -> Bool)!

    private final class Stub: URLProtocol {
        nonisolated(unsafe) static var responder: ((URLRequest) -> (Int, String))?
        nonisolated(unsafe) static var hits = 0
        nonisolated(unsafe) static var lastURL: URL?
        nonisolated(unsafe) static var responseDelay: TimeInterval = 0
        nonisolated(unsafe) static var blockFirstResponse = false
        nonisolated(unsafe) static var firstRequestStarted = DispatchSemaphore(value: 0)
        nonisolated(unsafe) static var releaseFirstResponse = DispatchSemaphore(value: 0)

        override class func canInit(with request: URLRequest) -> Bool {
            responder != nil
        }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let responder = Self.responder, let url = request.url else { return }
            Self.hits += 1
            Self.lastURL = url
            let hit = Self.hits
            if hit == 1 && Self.blockFirstResponse {
                Self.firstRequestStarted.signal()
                _ = Self.releaseFirstResponse.wait(timeout: .now() + 20)
            }
            if Self.responseDelay > 0 { Thread.sleep(forTimeInterval: Self.responseDelay) }
            let (status, body) = responder(request)
            let http = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    override func setUpWithError() throws {
        guard TurnDigestScheduler.resetQueueForTesting() else {
            throw NSError(
                domain: "TurnDigestRetryTests", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "previous test left a live digest worker"])
        }
        let env = ProcessInfo.processInfo.environment
        previousHome = env["SIMIGO_HOME"]
        homeURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(
                "simigo-digest-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: homeURL, withIntermediateDirectories: true)
        setenv("SIMIGO_HOME", homeURL.path, 1)

        // These tests enqueue jobs directly instead of seeding a turn through
        // recordExternalTurn/recordExternalResponse. The worker still probes
        // turn_digests before generation, so initialize the isolated IS schema
        // here; otherwise the probe fails with "no such table" before URLProtocol
        // is reached and every retry assertion measures fixture setup, not retry.
        let database = try openDatabase()
        database.close()

        previousSession = TurnDigestScheduler.completeSession
        previousIdleQuietPeriod = TurnDigestScheduler.idleQuietPeriodForTesting
        previousAdmissionLivenessForTesting = TurnDigestScheduler.admissionLivenessForTesting
        previousTopicSemantics = TurnDigestScheduler.processTopicSemantics
        TurnDigestScheduler.processTopicSemantics = { _ in false }
        TurnDigestScheduler.idleQuietPeriodForTesting = 0
        TurnDigestScheduler.admissionLivenessForTesting = { (active: 0, waiting: 0) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Stub.self]
        TurnDigestScheduler.completeSession = URLSession(configuration: config)
        TurnDigestScheduler.resetQueueForTesting()
        Stub.hits = 0
        Stub.lastURL = nil
        Stub.blockFirstResponse = false
        Stub.firstRequestStarted = DispatchSemaphore(value: 0)
        Stub.releaseFirstResponse = DispatchSemaphore(value: 0)
    }

    override func tearDown() async throws {
        // Unblock an in-flight URLProtocol request before waiting for the
        // detached drain worker to relinquish the isolated database.
        Stub.releaseFirstResponse.signal()
        Stub.responder = { _ in (503, "digest-stub-teardown-guard") }
        let drained = await TurnDigestScheduler.waitForDrainToBecomeIdleForTesting()
        guard drained else {
            XCTFail("digest drain must finish before SIMIGO_HOME is restored")
            throw NSError(
                domain: "TurnDigestRetryTests", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "digest drain timed out; cleanup parked"])
        }
        XCTAssertTrue(TurnDigestScheduler.resetQueueForTesting())
        Stub.responder = nil
        Stub.responseDelay = 0
        Stub.blockFirstResponse = false
        TurnDigestScheduler.idleQuietPeriodForTesting = previousIdleQuietPeriod
        TurnDigestScheduler.admissionLivenessForTesting = previousAdmissionLivenessForTesting
        TurnDigestScheduler.processTopicSemantics = previousTopicSemantics
        TurnDigestScheduler.completeSession = previousSession
        if let previousHome {
            setenv("SIMIGO_HOME", previousHome, 1)
        } else {
            unsetenv("SIMIGO_HOME")
        }
        try? FileManager.default.removeItem(at: homeURL)
        try await super.tearDown()
    }

    private func openDatabase() throws -> ESISDatabase {
        let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
        try db.runMigrations()
        return db
    }

    // This helper opens a new connection and reruns migration checks. Tests must
    // wait for the drain to become idle before calling it; polling by reopening
    // while the worker writes can race SQLite schema/FTS initialization.
    private func digestCount(session: String, turn: Int) throws -> Int {
        let db = try openDatabase()
        defer { db.close() }
        return try db.turnDigest(sessionID: session, turnIndex: turn) == nil ? 0 : 1
    }

    /// Make a real gap: on the ledger, absent from the digest. Startup rebuild follows this ledger.
    private func seedUndigestedTurn(
        session: String,
        question: String = "问：模型没起来的那一轮怎么办",
        answer: String = "答：留在队里等下一次调度"
    ) throws {
        let db = try openDatabase()
        defer { db.close() }
        try db.recordExternalTurn(
            sessionID: session, provider: "local", requestID: "r1",
            userText: question, model: nil, createdAt: Date())
        try db.recordExternalResponse(
            sessionID: session, provider: "local", requestID: "r1",
            assistantText: answer, model: nil, createdAt: Date())
        try db.recordTurnIndex(sessionID: session, turnIndex: 1,
                               requestID: "r1", at: Date())
    }

    private static func modelBody(_ content: String) -> String {
        let object: [String: Any] = [
            "choices": [["message": ["role": "assistant", "content": content]]]
        ]
        let data = try! JSONSerialization.data(withJSONObject: object)
        return String(data: data, encoding: .utf8)!
    }

    private static let goodAnswer = """
    摘要：这一轮定的是失败之后留在队里等下一次调度，不设上限也不丢弃
    关键词：摘要 重试 队列 缺口
    """

    /// Wait until it holds and fail red on timeout. A digest job first waits a 1.5 s window.
    private func waitUntil(
        _ what: String, timeout: TimeInterval = 25,
        file: StaticString = #filePath, line: UInt = #line,
        _ condition: () throws -> Bool
    ) async rethrows {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try condition() { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("等不到：\(what)", file: file, line: line)
    }

    func testDigestEndpointHonorsEnvironmentHostWithIPv6Brackets() {
        let endpoint = TurnDigestScheduler.resolveEndpoint(
            environment: ["SIMIGO_HOST": "::1", "SIMIGO_PORT": "18004"],
            configuredPort: 18005)
        XCTAssertEqual(endpoint.absoluteString, "http://[::1]:18004/v1/chat/completions")
        let bracketedEndpoint = TurnDigestScheduler.resolveEndpoint(
            environment: ["SIMIGO_HOST": "[::1]", "SIMIGO_PORT": "18004"],
            configuredPort: 18005)
        XCTAssertEqual(bracketedEndpoint.absoluteString, endpoint.absoluteString)
    }

    func testDigestEndpointFallsBackForBlankEnvironmentHost() {
        let endpoint = TurnDigestScheduler.resolveEndpoint(
            environment: ["SIMIGO_HOST": "  ", "SIMIGO_PORT": "18004"],
            configuredPort: 18005)
        XCTAssertEqual(endpoint.absoluteString, "http://127.0.0.1:18004/v1/chat/completions")
    }







    func testMalformedSourceRecordIsPermanentlyDeferredWithoutRetry() async throws {
        let malformedQuestion = """
        source_id: C60C1378-2740-4B57-9EB9-1F0F4E2AA306
        version: two
        document_id: IS-NOTE-C60C1378
        value: C fileScan 提效已实施提交 d664d12
        note_kind: status@owner
        status: current
        representation: verbatim
        supersedes: 91A72DB4-A5D9-415F-A238-9ABE1D12C8B2
        recorded_at: 816971551.91812599
        content:
        C fileScan 提效已实施提交 d664d12。
        """
        Stub.responder = { _ in (200, Self.modelBody(Self.goodAnswer)) }
        TurnDigestScheduler.schedule(
            sessionID: "s-malformed-source", turnIndex: 1,
            question: malformedQuestion, answer: "答：已收到")
        let idle = await TurnDigestScheduler.waitForDrainToBecomeIdleForTesting()
        guard idle else { XCTFail("malformed source attempt must relinquish drain"); return }
        XCTAssertEqual(Stub.hits, 0, "摘要不得发起模型请求")
        XCTAssertEqual(TurnDigestScheduler.pendingDepth, 0)
        XCTAssertNil(TurnDigestScheduler.lastTransientFailure)
        XCTAssertEqual(try digestCount(session: "s-malformed-source", turn: 1), 0)
    }




    /// Re-triggering the same turn makes no second digest: the write is UPSERT, so retry is safe.
    func testRetryOfSameTurnWritesOneDigest() async throws {
        Stub.responder = { _ in (200, Self.modelBody(Self.goodAnswer)) }
        TurnDigestScheduler.schedule(
            sessionID: "s-idem", turnIndex: 1, question: "问：一", answer: "答：一")
        let firstDrainIdle = await TurnDigestScheduler.waitForDrainToBecomeIdleForTesting()
        guard firstDrainIdle else {
            XCTFail("the first digest write must finish before database inspection")
            return
        }
        XCTAssertEqual(try digestCount(session: "s-idem", turn: 1), 1)

        TurnDigestScheduler.schedule(
            sessionID: "s-idem", turnIndex: 1, question: "问：一", answer: "答：一")
        let secondDrainIdle = await TurnDigestScheduler.waitForDrainToBecomeIdleForTesting()
        guard secondDrainIdle else {
            XCTFail("the duplicate scheduling pass must relinquish the worker")
            return
        }

        let db = try openDatabase()
        defer { db.close() }
        XCTAssertEqual(try db.count("turn_digests"), 1, "同一轮只有一份摘要")
    }

    // MARK: - One side call, three wires

    /// Each face carries the answer in its own shape; the side call must read the
    /// one it asked on, or a route with a different wire reads as an empty answer.
    func testSideCallReadsEachWireShape() {
        let responses = Data("""
        {"status":"completed","output":[
          {"type":"reasoning","summary":[]},
          {"type":"message","content":[{"type":"output_text","text":"摘要：甲"}]},
          {"type":"message","content":[{"type":"output_text","text":"；关键词：乙"}]}]}
        """.utf8)
        XCTAssertEqual(TurnDigestScheduler.responsesText(responses), "摘要：甲；关键词：乙")

        let anthropic = Data("""
        {"content":[{"type":"text","text":"摘要：甲"},
                    {"type":"tool_use","id":"t","name":"n","input":{}},
                    {"type":"text","text":"；关键词：乙"}]}
        """.utf8)
        XCTAssertEqual(TurnDigestScheduler.anthropicText(anthropic), "摘要：甲；关键词：乙")

        let chat = Data(#"{"choices":[{"message":{"role":"assistant","content":"摘要：甲"}}]}"#.utf8)
        XCTAssertEqual(TurnDigestScheduler.chatText(chat), "摘要：甲")

        // A body with no text part is empty, not a silent empty digest.
        XCTAssertNil(TurnDigestScheduler.responsesText(Data(#"{"output":[]}"#.utf8)))
        XCTAssertNil(TurnDigestScheduler.chatText(Data(#"{"choices":[]}"#.utf8)))
    }

    /// A side call reads the model id off a chat row, and legacy rows carry the
    /// prefix the ingress already strips. The question the lookup must answer is
    /// "which wire serves this row's model", so the row id has to be normalized
    /// first — otherwise the model never matches the table and every retry lands
    /// on the chat face's "use /v1/responses" refusal.
    func testLegacyRowModelNormalizesToThePublishedRoute() {
        let row = "cloud:deepseek-v4.1-flash-1017"
        XCTAssertEqual(ModelRouteID.normalize(row), "deepseek-v4.1-flash-1017")
        XCTAssertTrue(ModelRouteID.isCloud(ModelRouteID.normalize(row)))
        // Shapes that must survive normalization untouched.
        for id in ["ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit",
                   "models/gemini-3.7-flash",
                   "deepseek-v4.1-flash-1017"] {
            XCTAssertEqual(ModelRouteID.normalize(id), id)
        }
    }



}
