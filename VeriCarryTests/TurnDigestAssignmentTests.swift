import XCTest
import VeriCarryRuntimeContract

@testable import VeriCarry

/// #187's App-layer regression: runs the same code `write()` uses (`recordDigestAndAssign`),
/// not a hand-assembled replay by the test.
///
/// The contract layer already proved with a real lock that "digest and todo die together on
/// BUSY"; this proves the other end: after ownership assignment fails, that turn is **already in
/// the queue**, still there after a restart, and one replay fills it in. Ownership failure is
/// injected — `assignRoom` and `completeSession` share the rule; only the test writes it.
final class TurnDigestAssignmentTests: XCTestCase {
    private final class OneShotGate: @unchecked Sendable {
        private let lock = NSLock()
        private var consumed = false

        func consume() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !consumed else { return false }
            consumed = true
            return true
        }
    }

    private var previousHome: String?
    private var homeURL: URL!
    private var previousAssignRoom: (@Sendable (ESISDatabase, String, Int) throws -> Void)!

    override func setUpWithError() throws {
        previousHome = ProcessInfo.processInfo.environment["VERICARRY_HOME"]
        homeURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vericarry-digest-assign-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
        setenv("VERICARRY_HOME", homeURL.path, 1)
        previousAssignRoom = TurnDigestScheduler.assignRoom
    }

    override func tearDown() {
        TurnDigestScheduler.assignRoom = previousAssignRoom
        if let previousHome {
            setenv("VERICARRY_HOME", previousHome, 1)
        } else {
            unsetenv("VERICARRY_HOME")
        }
        try? FileManager.default.removeItem(at: homeURL)
        super.tearDown()
    }

    private func openDatabase() throws -> ESISDatabase {
        let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
        try db.runMigrations()
        return db
    }

    /// The retry monitor is process-global. A previous test may have armed its
    /// production 30-second timer; an idempotent start(0.2) does not reschedule it.
    /// Stop that inherited timer for deterministic coverage, then restore its
    /// prior liveness and cadence after the test.
    private func isolateRoomAssignmentRetryMonitor(
        interval: TimeInterval
    ) -> (wasRunning: Bool, previousInterval: TimeInterval) {
        let previous = (
            wasRunning: TurnDigestScheduler.isRoomAssignmentRetryMonitorRunning,
            previousInterval: TurnDigestScheduler.retryMonitorInterval
        )
        TurnDigestScheduler.stopRoomAssignmentRetryMonitor()
        TurnDigestScheduler.retryMonitorInterval = interval
        return previous
    }

    private func restoreRoomAssignmentRetryMonitor(
        _ previous: (wasRunning: Bool, previousInterval: TimeInterval)
    ) {
        TurnDigestScheduler.stopRoomAssignmentRetryMonitor()
        TurnDigestScheduler.retryMonitorInterval = previous.previousInterval
        if previous.wasRunning {
            TurnDigestScheduler.startRoomAssignRetryMonitor()
        }
    }

    /// The monitor's tick is async: between `space_turns` being written and the debt being cleared
    /// there is one interval (0.2s in tests). Asserting right away reads "in progress" as "lost".
    /// Wait to drain with a cap — if the wake-up was lost it stays 1 and the assert goes red.
    private func waitForPendingDrain(
        _ db: ESISDatabase, timeout: TimeInterval = 5
    ) throws -> Int {
        var pending = try db.pendingSpaceAssignmentRetries()
        let deadline = Date().addingTimeInterval(timeout)
        while pending > 0, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
            pending = try db.pendingSpaceAssignmentRetries()
        }
        return pending
    }

    private func seedUndigestedTurn(session: String) throws {
        let db = try openDatabase()
        defer { db.close() }
        try db.recordExternalTurn(
            sessionID: session, provider: "local", requestID: "r1",
            userText: "问：这一轮进哪个房间", model: nil, createdAt: Date())
        try db.recordExternalResponse(
            sessionID: session, provider: "local", requestID: "r1",
            assistantText: "答：VeriCarry HTTPServer", model: nil, createdAt: Date())
        try db.recordTurnIndex(sessionID: session, turnIndex: 1,
                               requestID: "r1", at: Date())
    }

    /// Ownership fails → the todo is already in the DB (not log comfort) → replay → filled.
    func testAssignmentFailureLeavesDurablePendingRowThenReplayFixesIt() throws {
        try seedUndigestedTurn(session: "s-assign")

        TurnDigestScheduler.assignRoom = { _, _, _ in
            throw NSError(domain: "test", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "模拟锁竞争",
            ])
        }
        try TurnDigestScheduler.recordDigestAndAssign(
            sessionID: "s-assign", turnIndex: 1,
            digest: "这一轮讲了归属失败之后怎么恢复",
            keywords: ["VeriCarry", "HTTPServer"],
            expectedQuestionSHA256: TurnDigestText.sourceSHA256("问：这一轮进哪个房间"),
            expectedAnswerSHA256: TurnDigestText.sourceSHA256("答：VeriCarry HTTPServer"))

        do {
            let db = try openDatabase()
            defer { db.close() }
            XCTAssertEqual(try db.count("turn_digests"), 1, "摘要已经落了")
            XCTAssertEqual(try db.count("space_turns"), 0, "归属没写上")
            XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 1,
                           "失败要在队列里留下一条，重启也在")
            XCTAssertEqual(try db.turnGapCounts().rooms, 1,
                           "第五项缺口能看见这一轮")
            let status = try db.spaceAssignmentRetryStatus()
            XCTAssertNotNil(status.lastError, "失败原因也留了")
        }

        // "Restart": a different connection, the real implementation, one replay.
        TurnDigestScheduler.assignRoom = previousAssignRoom
        let db = try openDatabase()
        defer { db.close() }
        let report = try db.retryPendingSpaceAssignments(
            now: Date().addingTimeInterval(120))
        XCTAssertEqual(report.succeeded, 1)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 0)
        XCTAssertEqual(try db.turnGapCounts().rooms, 0)
    }

    /// The monitor is not "defined but unwired": a due debt gets claimed by the monitor itself with
    /// **no** replay call. Interval squeezed to 0.2s, stopped right after — it is process-wide and
    /// would keep hitting the real DB at the factory rhythm.
    func testDuePendingRowIsAssignedByMonitorAlone() throws {
        let db = try openDatabase()
        defer { db.close() }
        try seedUndigestedTurn(session: "s-monitor")
        // Write the digest and record the todo directly, not via write(): this case proves the
        // monitor, not the "digest write also replays once" path.
        _ = try db.recordTurnDigest(
            sessionID: "s-monitor", turnIndex: 1,
            digest: "这一轮只欠一次归属判断",
            keywords: "VeriCarry HTTPServer", requestSpaceAssignment: true,
            expectedQuestionSHA256: TurnDigestText.sourceSHA256("问：这一轮进哪个房间"),
            expectedAnswerSHA256: TurnDigestText.sourceSHA256("答：VeriCarry HTTPServer"))
        XCTAssertEqual(try db.count("space_turns"), 0, "归属还没写上")
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 1, "欠账在队列里")

        let previousMonitor = isolateRoomAssignmentRetryMonitor(interval: 0.2)
        TurnDigestScheduler.startRoomAssignRetryMonitor()
        defer { restoreRoomAssignmentRetryMonitor(previousMonitor) }

        let deadline = Date().addingTimeInterval(15)
        var assigned = 0
        while Date() < deadline {
            if let probe = try? openDatabase() {
                assigned = (try? probe.count("space_turns")) ?? 0
                probe.close()
            }
            if assigned > 0 { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertEqual(assigned, 1, "监视器应当自己把到期的一轮判上，不靠人点")

        let after = try openDatabase()
        defer { after.close() }
        XCTAssertEqual(try waitForPendingDrain(after), 0, "判上之后欠账销掉")

        // Stop once empty: no 30s idle timer left; the next start or write restarts it.
        let stopDeadline = Date().addingTimeInterval(5)
        while Date() < stopDeadline,
              TurnDigestScheduler.isRoomAssignmentRetryMonitorRunning {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertFalse(TurnDigestScheduler.isRoomAssignmentRetryMonitorRunning,
                       "欠账清空之后监视器应当自己停，不无限期轮询")
    }
    /// The writer may enqueue and wake after the heartbeat saw an empty queue but before it really
    /// stops. That wake must void the "stop" decision, or the new row waits for the next write.
    func testMonitorDoesNotStopWhenNewRetryArrivesAtIdleBoundary() throws {
        try seedUndigestedTurn(session: "s-idle-race")

        let previousMonitor = isolateRoomAssignmentRetryMonitor(interval: 0.2)
        let previousHook = TurnDigestScheduler.retryMonitorIdleStopHookForTesting
        let gate = OneShotGate()
        TurnDigestScheduler.retryMonitorIdleStopHookForTesting = {
            guard gate.consume() else { return }
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                _ = try db.recordTurnDigest(
                    sessionID: "s-idle-race", turnIndex: 1,
                    digest: "空队列检查与新待办到达之间的竞态",
                    keywords: "VeriCarry HTTPServer", requestSpaceAssignment: true,
                    expectedQuestionSHA256: TurnDigestText.sourceSHA256("问：这一轮进哪个房间"),
                    expectedAnswerSHA256: TurnDigestText.sourceSHA256("答：VeriCarry HTTPServer"))
                // The row is committed before requesting the wake.
                TurnDigestScheduler.startRoomAssignRetryMonitor()
            } catch {
                NSLog("[test] idle-boundary injection failed: \(error)")
            }
        }
        TurnDigestScheduler.startRoomAssignRetryMonitor()
        defer {
            TurnDigestScheduler.retryMonitorIdleStopHookForTesting = previousHook
            restoreRoomAssignmentRetryMonitor(previousMonitor)
        }

        let deadline = Date().addingTimeInterval(15)
        var assigned = 0
        while Date() < deadline {
            if let probe = try? openDatabase() {
                assigned = (try? probe.count("space_turns")) ?? 0
                probe.close()
            }
            if assigned > 0 { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertEqual(assigned, 1,
                       "空队列停表边界到达的新待办必须由下一跳监视器补上")

        let after = try openDatabase()
        defer { after.close() }
        // The injected row is taken by the next hop: `assigned > 0` proves only the first row.
        XCTAssertEqual(
            try waitForPendingDrain(after), 0, "注入的新待办必须被下一跳接走，不能躺在队列里")

        let stopDeadline = Date().addingTimeInterval(5)
        while Date() < stopDeadline,
              TurnDigestScheduler.isRoomAssignmentRetryMonitorRunning {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertFalse(TurnDigestScheduler.isRoomAssignmentRetryMonitorRunning)
    }


}
