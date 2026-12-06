import XCTest

@testable import SimiGo
@testable import SimiGoRuntimeContract

/// L44 mechanical digest tier: flag on ⇒ digest lands with zero model calls (zero HTTP hits),
/// digest no longer occupies the main backend. Flag-off is covered by TurnDigestRetryTests.
final class TurnDigestMechanicalSchedulerTests: XCTestCase {
    private var previousHome: String?
    private var homeURL: URL!
    private var previousSession: URLSession!
    private var previousIdleQuietPeriod: TimeInterval?
    private var previousAdmissionLivenessForTesting: (@Sendable () -> (active: Int, waiting: Int))?
    private var previousTopicSemantics: (@Sendable (String, String?) async throws -> Bool)?

    private final class Stub: URLProtocol {
        nonisolated(unsafe) static var hits = 0

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.hits += 1
            // Any model call in the mechanical tier is a defect: a hit returns 599 for diagnosis.
            let http = HTTPURLResponse(
                url: request.url!, statusCode: 599, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("mechanical-must-not-call-model".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    override func setUpWithError() throws {
        guard TurnDigestScheduler.resetQueueForTesting() else {
            throw NSError(
                domain: "TurnDigestMechanicalSchedulerTests", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "previous test left a live digest worker"])
        }
        let env = ProcessInfo.processInfo.environment
        previousHome = env["SIMIGO_HOME"]
        homeURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(
                "simigo-digest-mechanical-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: homeURL, withIntermediateDirectories: true)
        setenv("SIMIGO_HOME", homeURL.path, 1)
        previousHome = previousHome ?? env["SIMIGO_HOME"]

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
        setenv("SIMIGO_DIGEST_MECHANICAL", "1", 1)
        // The topic queue calls a model by design; stubbing it keeps this test's
        // hit counter about the digest job alone.
        previousTopicSemantics = TurnDigestScheduler.processTopicSemantics
        TurnDigestScheduler.processTopicSemantics = { _, _ in false }
    }

    override func tearDown() async throws {
        let drained = await TurnDigestScheduler.waitForDrainToBecomeIdleForTesting()
        _ = await TurnDigestScheduler.waitForTopicsToBecomeIdleForTesting()
        guard drained else {
            XCTFail("digest drain must finish before SIMIGO_HOME is restored")
            throw NSError(
                domain: "TurnDigestMechanicalSchedulerTests", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "digest drain timed out; cleanup parked"])
        }
        XCTAssertTrue(TurnDigestScheduler.resetQueueForTesting())
        if let previousTopicSemantics {
            TurnDigestScheduler.processTopicSemantics = previousTopicSemantics
        }
        TurnDigestScheduler.idleQuietPeriodForTesting = previousIdleQuietPeriod
        TurnDigestScheduler.admissionLivenessForTesting = previousAdmissionLivenessForTesting
        TurnDigestScheduler.completeSession = previousSession
        if let previousHome {
            setenv("SIMIGO_HOME", previousHome, 1)
        } else {
            unsetenv("SIMIGO_HOME")
        }
        unsetenv("SIMIGO_DIGEST_MECHANICAL")
        try? FileManager.default.removeItem(at: homeURL)
        try await super.tearDown()
    }

    private func openDatabase() throws -> ESISDatabase {
        let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
        try db.runMigrations()
        return db
    }

    /// Make a real gap: on the turn ledger, absent from the digest.
    private func seedUndigestedTurn(
        session: String, question: String, answer: String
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

    /// owner 2026-12-01: the digest is the mechanical digest; there is no "fall back by condition"
    /// and no model tier to fall back to — so this asserts one path, not a branch.
    func testDigestIsAlwaysMechanicalWithZeroModelCalls() async throws {
        let session = "mech-sched-1"
        try seedUndigestedTurn(
            session: session,
            question: "机械摘要档落库要满足什么条件",
            answer: "摘要一律零模型调用，机械产出确定性与关键词一并落库。")
        TurnDigestScheduler.schedule(
            sessionID: session, turnIndex: 1,
            question: "机械摘要档落库要满足什么条件",
            answer: "摘要一律零模型调用，机械产出确定性与关键词一并落库。")
        let drained = await TurnDigestScheduler.waitForDrainToBecomeIdleForTesting()
        XCTAssertTrue(drained, "drain 必须自行排空（不等模型）")
        // The digest job itself must not call the model. Topic semantics is a
        // separate queue that may call one later, so the handoff is asserted
        // instead of the total hit count.
        XCTAssertEqual(Stub.hits, 0, "摘要不得发起任何模型调用")
        XCTAssertGreaterThanOrEqual(
            TurnDigestScheduler.topicHandoffsForTesting, 1,
            "话题语义必须移交给独立队列，不能留在摘要作业里")
        let db = try openDatabase()
        defer { db.close() }
        let record = try db.turnDigest(sessionID: session, turnIndex: 1)
        XCTAssertNotNil(record, "机械档摘要必须落库")
        XCTAssertFalse(record?.digest.isEmpty ?? true)
        XCTAssertTrue(record?.digest.contains("回答要点") ?? false,
                      "机械档摘要形态：\(record?.digest.prefix(80) ?? "")")
        XCTAssertFalse(record?.keywords.isEmpty ?? true, "机械档关键词必须落库")
    }

}
