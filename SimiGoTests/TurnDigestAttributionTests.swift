import XCTest
import SimiGoRuntimeContract

@testable import SimiGo

/// G3: digest attribution. With both tiers mixed, the DB must answer "which tier made this
/// digest, from which route's turn". Run a session through both tiers, assert the two rows
/// differ in lane / source_route and are both queryable.
final class TurnDigestAttributionTests: XCTestCase {
    private var previousHome: String?
    private var homeURL: URL!
    private var previousSession: URLSession!
    private var previousIdleQuietPeriod: TimeInterval?
    private var previousAdmissionLivenessForTesting: (@Sendable () -> (active: Int, waiting: Int))?
    private var previousTopicSemantics: (@Sendable (String, String?) async throws -> Bool)?
    private var previousMechanical: String?
    private var previousLocalModelAvailable: Bool?
    private var previousLocalInferenceBusy: Bool?

    private final class Stub: URLProtocol {
        nonisolated(unsafe) static var body = ""
        nonisolated(unsafe) static var hits = 0

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.hits += 1
            let http = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(Self.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    override func setUpWithError() throws {
        guard TurnDigestScheduler.resetQueueForTesting() else {
            throw NSError(
                domain: "TurnDigestAttributionTests", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "previous test left a live digest worker"])
        }
        let env = ProcessInfo.processInfo.environment
        previousHome = env["SIMIGO_HOME"]
        previousMechanical = env["SIMIGO_DIGEST_MECHANICAL"]
        homeURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(
                "simigo-digest-attribution-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: homeURL, withIntermediateDirectories: true)
        setenv("SIMIGO_HOME", homeURL.path, 1)

        let database = try openDatabase()
        database.close()

        previousSession = TurnDigestScheduler.completeSession
        previousIdleQuietPeriod = TurnDigestScheduler.idleQuietPeriodForTesting
        previousAdmissionLivenessForTesting = TurnDigestScheduler.admissionLivenessForTesting
        TurnDigestScheduler.idleQuietPeriodForTesting = 0
        TurnDigestScheduler.admissionLivenessForTesting = { (active: 0, waiting: 0) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Stub.self]
        TurnDigestScheduler.completeSession = URLSession(configuration: config)
        TurnDigestScheduler.resetQueueForTesting()
        Stub.hits = 0
        Stub.body = """
        {"choices":[{"message":{"role":"assistant","content":"摘要：这一轮定的是归属怎么记\\n关键词：摘要 归属 路由"}}]}
        """
        unsetenv("SIMIGO_DIGEST_MECHANICAL")
        previousTopicSemantics = TurnDigestScheduler.processTopicSemantics
        TurnDigestScheduler.processTopicSemantics = { _, _ in false }
    }

    override func tearDown() async throws {
        let drained = await TurnDigestScheduler.waitForDrainToBecomeIdleForTesting()
        _ = await TurnDigestScheduler.waitForTopicsToBecomeIdleForTesting()
        guard drained else {
            XCTFail("digest drain must finish before SIMIGO_HOME is restored")
            throw NSError(
                domain: "TurnDigestAttributionTests", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "digest drain timed out; cleanup parked"])
        }
        XCTAssertTrue(TurnDigestScheduler.resetQueueForTesting())
        TurnDigestScheduler.idleQuietPeriodForTesting = previousIdleQuietPeriod
        TurnDigestScheduler.admissionLivenessForTesting = previousAdmissionLivenessForTesting
        TurnDigestScheduler.completeSession = previousSession
        if let previousHome {
            setenv("SIMIGO_HOME", previousHome, 1)
        } else {
            unsetenv("SIMIGO_HOME")
        }
        if let previousMechanical {
            setenv("SIMIGO_DIGEST_MECHANICAL", previousMechanical, 1)
        } else {
            unsetenv("SIMIGO_DIGEST_MECHANICAL")
        }
        if let previousTopicSemantics {
            TurnDigestScheduler.processTopicSemantics = previousTopicSemantics
        }
        try? FileManager.default.removeItem(at: homeURL)
        try await super.tearDown()
    }

    private func openDatabase() throws -> ESISDatabase {
        let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
        try db.runMigrations()
        return db
    }

    /// Forge a real gap and set this turn's answer model to the value the session row records.
    @discardableResult
    private func seedTurn(
        session: String, turn: Int, requestID: String, model: String?
    ) throws -> (question: String, answer: String) {
        let question = "问\(turn)：这一轮摘要算哪一档"
        let answer = "答\(turn)：按生成方式与来源路由各记一列"
        let db = try openDatabase()
        defer { db.close() }
        try db.recordExternalTurn(
            sessionID: session, provider: "local", requestID: requestID,
            userText: question, model: model, createdAt: Date())
        try db.recordExternalResponse(
            sessionID: session, provider: "local", requestID: requestID,
            assistantText: answer, model: model, createdAt: Date())
        try db.recordTurnIndex(
            sessionID: session, turnIndex: turn, requestID: requestID, at: Date())
        return (question, answer)
    }

    /// owner 2026-12-01: digests are mechanical-only. What is guarded is that attribution still
    /// copies the answer model id, lane always mechanical — no two-tier paths left to compare.
    ///
    /// owner 2026-12-02: attribution no longer synthesises `local:` / `cloud:` prefixes. Cloud is a
    /// model name, local is HF's `org/name`; the shape is the routing rule. Old `cloud:` prefixes
    /// on old rows are stripped on read, so old and new rows share one spelling.
    func testDigestLaneIsMechanicalAndSourceRouteStillFollowsTheTurn() async throws {
        let session = "digest-attribution"

        // First turn: a turn produced by the local model.
        let first = try seedTurn(
            session: session, turn: 1, requestID: "r1",
            model: "mlx-community/Ornith-1.5-35B-A3B-MLX-4bit")
        TurnDigestScheduler.schedule(
            sessionID: session, turnIndex: 1,
            question: first.question, answer: first.answer)
        var drained = await TurnDigestScheduler.waitForDrainToBecomeIdleForTesting()
        XCTAssertTrue(drained, "drain 必须自行排空")
        XCTAssertEqual(Stub.hits, 0, "摘要不得发起模型调用")

        // Second turn: a cloud-routed turn.
        let second = try seedTurn(
            session: session, turn: 2, requestID: "r2", model: "gpt-5")
        TurnDigestScheduler.schedule(
            sessionID: session, turnIndex: 2,
            question: second.question, answer: second.answer)
        drained = await TurnDigestScheduler.waitForDrainToBecomeIdleForTesting()
        XCTAssertTrue(drained, "drain 必须自行排空")
        XCTAssertEqual(Stub.hits, 0, "云路由的轮也不调模型：摘要是机械的")

        // Third turn: an old row predating the rename, model still carrying a retired `cloud:`.
        let third = try seedTurn(
            session: session, turn: 3, requestID: "r3", model: "cloud:gpt-6-luna")
        TurnDigestScheduler.schedule(
            sessionID: session, turnIndex: 3,
            question: third.question, answer: third.answer)
        drained = await TurnDigestScheduler.waitForDrainToBecomeIdleForTesting()
        XCTAssertTrue(drained, "drain 必须自行排空")

        let db = try openDatabase()
        defer { db.close() }
        let mechanical = try XCTUnwrap(db.turnDigest(sessionID: session, turnIndex: 1))
        let model = try XCTUnwrap(db.turnDigest(sessionID: session, turnIndex: 2))
        let legacy = try XCTUnwrap(db.turnDigest(sessionID: session, turnIndex: 3))
        XCTAssertEqual(mechanical.lane, "mechanical")
        XCTAssertEqual(
            mechanical.sourceRoute, "mlx-community/Ornith-1.5-35B-A3B-MLX-4bit",
            "本地轮的归属就是 org/name，不加前缀")
        XCTAssertEqual(model.lane, "mechanical")
        XCTAssertEqual(model.sourceRoute, "gpt-5", "云端轮的归属就是模型名")
        XCTAssertEqual(
            legacy.sourceRoute, "gpt-6-luna",
            "旧行的 cloud: 前缀在读出时剥掉，不与新行分家")
        XCTAssertNotEqual(mechanical.sourceRoute, model.sourceRoute)
        // The generator column is not the route: it means "local mechanical tier", not a model id.
        XCTAssertEqual(mechanical.model, TurnDigestScheduler.model)
        XCTAssertFalse(
            (mechanical.model ?? "").contains(":"),
            "生成者列不再合成 local:/cloud: 前缀（旧写法产出过 local:local）")
    }
}
