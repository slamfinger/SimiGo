import XCTest
import SimiGoRuntimeContract

@testable import SimiGo

/// #189 App-layer regression: every failed digest fill must leave a reason in the receipt —
/// format mismatch / HTTP / stop each have a name; yielded and stop do not count as failures.
///
/// Method: `TurnDigestScheduler.completeSession` injects a URLProtocol stub to intercept
/// model requests; `SIMIGO_HOME` points at a temp root; fillMissing uses the isolation DB.
/// Yielded needs real engine contention that a stub cannot produce credibly, so this file does not
/// cover it — the `yielded` receipt field wiring and real empty-window behavior carry that.
final class TurnDigestReceiptTests: XCTestCase {
    private var previousHome: String?
    private var homeURL: URL!
    private var previousSession: URLSession!
    private var previousIdleQuietPeriod: TimeInterval?
    private var previousAdmissionLivenessForTesting: (@Sendable () -> (active: Int, waiting: Int))?
    private var previousTopicSemantics: (@Sendable (String, String?) async throws -> Bool)!

    private final class DigestStubURLProtocol: URLProtocol {
        nonisolated(unsafe) static var responder: ((URLRequest) -> (Int, String))?
        nonisolated(unsafe) static var requestDelay: TimeInterval = 0

        private final class RequestCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var active = 0
            private var peak = 0
            private var total = 0

            func enter() {
                lock.lock()
                active += 1
                total += 1
                peak = max(peak, active)
                lock.unlock()
            }

            func leave() {
                lock.lock()
                active -= 1
                lock.unlock()
            }

            func reset() {
                lock.lock()
                active = 0
                peak = 0
                total = 0
                lock.unlock()
            }

            var snapshot: (active: Int, peak: Int, total: Int) {
                lock.lock()
                defer { lock.unlock() }
                return (active, peak, total)
            }
        }

        private static let counter = RequestCounter()
        static func resetRequestCounters() { counter.reset() }
        static var requestSnapshot: (active: Int, peak: Int, total: Int) { counter.snapshot }

        override class func canInit(with request: URLRequest) -> Bool { responder != nil }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let responder = Self.responder, let url = request.url else { return }
            Self.counter.enter()
            defer { Self.counter.leave() }
            if Self.requestDelay > 0 { Thread.sleep(forTimeInterval: Self.requestDelay) }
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
                domain: "TurnDigestReceiptTests", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "previous test left a live digest worker"])
        }
        let env = ProcessInfo.processInfo.environment
        previousHome = env["SIMIGO_HOME"]
        homeURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("simigo-digest-receipt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
        setenv("SIMIGO_HOME", homeURL.path, 1)

        previousSession = TurnDigestScheduler.completeSession
        previousIdleQuietPeriod = TurnDigestScheduler.idleQuietPeriodForTesting
        previousAdmissionLivenessForTesting = TurnDigestScheduler.admissionLivenessForTesting
        previousTopicSemantics = TurnDigestScheduler.processTopicSemantics
        TurnDigestScheduler.processTopicSemantics = { _, _ in false }
        TurnDigestScheduler.idleQuietPeriodForTesting = 0
        TurnDigestScheduler.admissionLivenessForTesting = { (active: 0, waiting: 0) }
        TurnDigestScheduler.resetQueueForTesting()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DigestStubURLProtocol.self]
        TurnDigestScheduler.completeSession = URLSession(configuration: config)
    }

    override func tearDown() async throws {
        DigestStubURLProtocol.responder = { _ in (503, "digest-stub-teardown-guard") }
        let drained = await TurnDigestScheduler.waitForDrainToBecomeIdleForTesting()
        guard drained else {
            XCTFail("digest drain must finish before SIMIGO_HOME is restored")
            throw NSError(
                domain: "TurnDigestReceiptTests", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "digest drain timed out; cleanup parked"])
        }
        XCTAssertTrue(TurnDigestScheduler.resetQueueForTesting())
        DigestStubURLProtocol.responder = nil
        DigestStubURLProtocol.requestDelay = 0
        DigestStubURLProtocol.resetRequestCounters()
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
        let db = try ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: true)
        try db.runMigrations()
        return db
    }

    /// Make a "ledger without digest" turn (a real gap; only then is there something to fill).
    private func seedUndigestedTurn(session: String, question: String = "问：闸门什么时候开") throws {
        let db = try openDatabase()
        defer { db.close() }
        try db.recordExternalTurn(
            sessionID: session, provider: "local", requestID: "r1",
            userText: question, model: nil, createdAt: Date())
        try db.recordExternalResponse(
            sessionID: session, provider: "local", requestID: "r1",
            assistantText: "答：汛前三天", model: nil, createdAt: Date())
        try db.recordTurnIndex(sessionID: session, turnIndex: 1,
                               requestID: "r1", at: Date())
    }

    func testGeneratedDigestPersistsCompleteSourceCarrier() async throws {
        let question = """
        source_id: C60C1378-2740-4B57-9EB9-1F0F4E2AA306
        version: 2
        document_id: IS-NOTE-C60C1378
        value: C fileScan 提效已实施提交 d664d12
        note_kind: status@owner
        status: current
        representation: verbatim
        supersedes: 91A72DB4-A5D9-415F-A238-9ABE1D12C8B2
        recorded_at: 816971551.91812599
        content:
        新记录正文
        """
        try seedUndigestedTurn(session: "s-l3", question: question)
        let receipt = await TurnDigestScheduler.fillMissing(limit: 1) { _, _ in }
        XCTAssertEqual(receipt.done, 1)
        let db = try openDatabase()
        defer { db.close() }
        let digest = try XCTUnwrap(try db.turnDigest(sessionID: "s-l3", turnIndex: 1)).digest
        // The digest is mechanical (owner 2026-12-01); the source carrier is appended as before.
        XCTAssertTrue(digest.contains("[L3 source records t1]"), digest)
        XCTAssertTrue(digest.contains("source_id: C60C1378-2740-4B57-9EB9-1F0F4E2AA306"))
        XCTAssertTrue(digest.contains("version: 2"))
        XCTAssertTrue(digest.contains("value: C fileScan 提效已实施提交 d664d12"))
        XCTAssertFalse(digest.contains("document_id:"))
    }

    func testIncrementalDrainPersistsCompleteSourceCarrier() async throws {
        let question = """
        source_id: C60C1378-2740-4B57-9EB9-1F0F4E2AA306
        version: 2
        document_id: IS-NOTE-C60C1378
        value: C fileScan 提效已实施提交 d664d12
        note_kind: status@owner
        status: current
        representation: verbatim
        supersedes: 91A72DB4-A5D9-415F-A238-9ABE1D12C8B2
        recorded_at: 816971551.91812599
        content:
        新记录正文
        """
        try seedUndigestedTurn(session: "s-l3-drain", question: question)
        TurnDigestScheduler.schedule(
            sessionID: "s-l3-drain", turnIndex: 1,
            question: question, answer: "答：汛前三天")
        let drained = await TurnDigestScheduler.waitForDrainToBecomeIdleForTesting()
        XCTAssertTrue(drained)
        let db = try openDatabase()
        defer { db.close() }
        let digest = try XCTUnwrap(try db.turnDigest(sessionID: "s-l3-drain", turnIndex: 1)).digest
        let carrier = try TurnDigestText.sourceCarrier(
            turnIndex: 1, records: TurnDigestText.sourceRecords(in: question))
        XCTAssertTrue(digest.hasSuffix("\n" + carrier!), digest)
        XCTAssertEqual(
            DigestStubURLProtocol.requestSnapshot.total, 0,
            "摘要不得发起模型请求")
    }




    func testStopIsNotCountedAsFailure() async throws {
        try seedUndigestedTurn(session: "s-stop")
        let stop = TurnDigestScheduler.DigestStop()
        stop.cancel()

        let receipt = await TurnDigestScheduler.fillMissing(stop: stop) { _, _ in }

        XCTAssertEqual(receipt.done, 0)
        XCTAssertEqual(receipt.failed, 0, "停止不是失败（#189 验收原文）")
        XCTAssertEqual(receipt.failures, [])
        XCTAssertEqual(receipt.stoppedAt, "s-stop#1")
    }


    // MARK: - Topic semantics (ADR 2026-11-28)

    /// After the digest lands, trigger topic semantics; mechanical tier too, never a model call.
    func testDigestCompletionTriggersTopicSemanticsForItsSession() async throws {
        try seedUndigestedTurn(session: "s-topic-success")
        TurnDigestScheduler.processTopicSemantics = { sessionID, _ in
            XCTAssertEqual(sessionID, "s-topic-success")
            return true
        }
        defer { TurnDigestScheduler.processTopicSemantics = { _, _ in true } }

        let receipt = await TurnDigestScheduler.fillMissing(limit: 1) { _, _ in }

        XCTAssertEqual(receipt.done, 1)
        let db = try openDatabase()
        defer { db.close() }
        XCTAssertNotNil(try db.turnDigest(sessionID: "s-topic-success", turnIndex: 1))
    }

    /// Topic semantic failure does not roll back the digest: the gap stays for the next round.
    func testTopicSemanticFailureDoesNotInvalidateWrittenDigest() async throws {
        try seedUndigestedTurn(session: "s-topic-failure")
        TurnDigestScheduler.processTopicSemantics = { _, _ in
            throw NSError(domain: "topic-test", code: 1)
        }
        defer { TurnDigestScheduler.processTopicSemantics = { _, _ in true } }

        TurnDigestScheduler.schedule(
            sessionID: "s-topic-failure", turnIndex: 1,
            question: "问：闸门什么时候开", answer: "答：汛前三天")
        let drained = await TurnDigestScheduler.waitForDrainToBecomeIdleForTesting()
        XCTAssertTrue(drained)
        let db = try openDatabase()
        defer { db.close() }
        XCTAssertNotNil(try db.turnDigest(sessionID: "s-topic-failure", turnIndex: 1))
        XCTAssertEqual(
            try db.turnsNeedingTopicSemantics(sessionID: "s-topic-failure").count, 1)
    }
}
