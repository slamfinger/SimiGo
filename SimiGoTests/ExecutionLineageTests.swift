import XCTest
@testable import SimiGo

/// S5 acceptance: lineage log — failure capture, capacity eviction, checkpoint linkage, fork truth.
final class ExecutionLineageTests: XCTestCase {
    private func record(_ id: String) -> ExecutionRecord {
        ExecutionRecord(
            executionId: id, requestId: "req-\(id)", agentId: nil,
            sessionId: "s", logicalBranchId: "main", status: .running,
            startedAt: Date())
    }

    /// With no model loaded generate throws notLoaded; lineage must capture the failed
    /// terminal state rather than leave an orphan .running record (headless, no weights).
    func testGenerateFailureProducesFailedRecord() async {
        let runtime = NativeMLX(
            info: ModelInfo(path: "/nonexistent-model", kind: .mlx),
            config: ModelConfig())
        do {
            _ = try await runtime.generate(
                sessionId: "lin",
                messages: [.object(["role": .string("user"),
                                    "content": .string("x")])],
                tools: nil,
                config: ModelConfig()) { _ in }
            XCTFail("未加载模型时 generate 应抛错")
        } catch {
            // Expected
        }
        let snapshot = runtime.lineage.snapshot
        XCTAssertEqual(snapshot.records.count, 1)
        XCTAssertEqual(snapshot.records.first?.status, .failed)
        XCTAssertNotNil(snapshot.records.first?.completedAt)
        // Failure-chain proof (external review round 11): begin→running→failed→completedAt
        // whole chain observable: time order consistent and identity fields passed through intact
        let rec = snapshot.records.first!
        XCTAssertLessThanOrEqual(rec.startedAt, rec.completedAt!)
        XCTAssertFalse(rec.executionId.isEmpty)
        XCTAssertEqual(rec.logicalBranchId, "main")
    }

    /// Capacity eviction: past the limit, FIFO drops the oldest record.
    func testBoundedCapacity() {
        let lineage = ExecutionLineage(capacity: 128)
        for i in 0..<200 {
            lineage.begin(record("exec-\(i)"))
        }
        let snapshot = lineage.snapshot
        XCTAssertEqual(snapshot.records.count, 128)
        XCTAssertEqual(snapshot.records.first?.executionId, "exec-72")
        XCTAssertEqual(snapshot.records.last?.executionId, "exec-199")
    }

    /// checkpoint linkage + terminal-state semantics.
    func testCheckpointAssociationAndTerminalStatus() {
        let lineage = ExecutionLineage()
        lineage.begin(record("exec-a"))
        lineage.attachCheckpoint(executionId: "exec-a", checkpointKey: "k/main")
        lineage.end(executionId: "exec-a", status: .completed)
        let rec = lineage.snapshot.records.first
        XCTAssertEqual(rec?.status, .completed)
        XCTAssertEqual(rec?.checkpointKey, "k/main")
        XCTAssertNotNil(rec?.completedAt)
    }

    /// fork derivation truth: parent/child are both storageKey, events are bounded.
    /// Direct failure-chain proof: begin(running) → end(.failed) → terminal state and timestamps.
    func testBeginRunningToEndFailedChain() {
        let lineage = ExecutionLineage()
        lineage.begin(record("exec-f"))
        XCTAssertEqual(lineage.snapshot.records.first?.status, .running)
        lineage.end(executionId: "exec-f", status: .failed)
        let rec = lineage.snapshot.records.first
        XCTAssertEqual(rec?.status, .failed)
        XCTAssertNotNil(rec?.completedAt)
        XCTAssertLessThanOrEqual(rec!.startedAt, rec!.completedAt!)
    }

    func testForkRecording() {
        let lineage = ExecutionLineage(capacity: 2)
        lineage.recordFork(parent: "a/main", child: "a/fork1")
        lineage.recordFork(parent: "a/fork1", child: "a/fork2")
        lineage.recordFork(parent: "a/fork2", child: "a/fork3")
        let forks = lineage.snapshot.forks
        XCTAssertEqual(forks.count, 2, "容量 2 应淘汰最旧")
        XCTAssertEqual(forks.first?.parent, "a/fork1")
        XCTAssertEqual(forks.last?.child, "a/fork3")
    }
}
