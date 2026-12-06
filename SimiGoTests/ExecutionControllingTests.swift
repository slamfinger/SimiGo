import XCTest
@testable import SimiGo

/// S4 acceptance: ExecutionControlling's five-action thin wrapper —
/// with no model loaded, every action must pass through the underlying error (notLoaded/no live
/// session): protocol surface is pure delegation, no second execution semantics (review r8).
final class ExecutionControllingTests: XCTestCase {
    private func freshRuntime() -> NativeMLX {
        NativeMLX(
            info: ModelInfo(path: "/nonexistent-model", kind: .mlx),
            config: ModelConfig())
    }

    private let identity = ExecutionID(sessionId: "s4", logicalBranchId: "main")

    func testExecuteDelegatesAndSurfacesNotLoaded() async {
        let runtime = freshRuntime()
        do {
            _ = try await runtime.execute(ExecutionRequest(
                requestId: "s4-execute", identity: identity,
                messages: [.object(["role": .string("user"),
                                    "content": .string("x")])],
                config: ModelConfig()))
            XCTFail("未加载模型时 execute 应抛错")
        } catch let error as RuntError {
            if case .notLoaded = error {
                // Expect: underlying notLoaded passed through
            } else {
                XCTFail("意外 RuntError: \(error)")
            }
        } catch {
            XCTFail("意外错误类型: \(error)")
        }
        XCTAssertFalse(runtime.isGenerating)
    }

    func testContinueDelegatesAndSurfacesNotLoaded() async {
        let runtime = freshRuntime()
        do {
            _ = try await runtime.continue(ExecutionRequest(
                requestId: "s4-continue", identity: identity,
                messages: [.object(["role": .string("user"),
                                    "content": .string("x")])],
                config: ModelConfig()))
            XCTFail("未加载模型时 continue 应抛错")
        } catch let error as RuntError {
            if case .notLoaded = error {
                // Expect: underlying notLoaded passed through
            } else {
                XCTFail("意外 RuntError: \(error)")
            }
        } catch {
            XCTFail("意外错误类型: \(error)")
        }
    }

    func testCheckpointRestoreForkDelegationWithoutModel() async {
        let runtime = freshRuntime()
        await XCTAssertThrowsNotLoadedAsync(try await runtime.checkpoint(
            identity, to: nil))
        await XCTAssertThrowsNotLoadedAsync(try await runtime.restore(
            identity, from: nil))
        await XCTAssertThrowsNotLoadedAsync(try await runtime.fork(
            identity, sourceBranch: "main", targetBranch: "s4fork", in: nil))
    }

    /// Protocol-surface dispatch check: called through an `any ExecutionControlling` existential,
    /// proving protocol def → conformance → existential → call works end to end (review round nine
    /// P2 test strengthening: a static NativeMLX call only proved the extension exists).
    func testProtocolExistentialDispatch() async {
        let controller: any ExecutionControlling = freshRuntime()
        do {
            _ = try await controller.execute(ExecutionRequest(
                requestId: "s4-existential", identity: identity,
                messages: [.object(["role": .string("user"),
                                    "content": .string("x")])],
                config: ModelConfig()))
            XCTFail("未加载模型时协议面 execute 应抛错")
        } catch let error as RuntError {
            if case .notLoaded = error {
                // Expect: underlying notLoaded passed through
            } else {
                XCTFail("意外 RuntError: \(error)")
            }
        } catch {
            XCTFail("意外错误类型: \(error)")
        }
    }

    /// S4 red-line pin (2026-10-16 convergence supplement): ExecutionID ↔ AgentExecutionKey
    /// triple maps directly — the protocol surface must not invent a second identity semantics.
    /// Each field checked directly; the storageKey concat shape is pinned too (UI labels use it).
    func testExecutionIdentityDirectMapping() throws {
        let id = ExecutionID(agentId: "agent-a", sessionId: "es-idmap", logicalBranchId: "b1")
        let key = try AgentExecutionKey.resolve(
            agentId: id.agentId,
            sessionId: id.sessionId,
            logicalBranchId: id.logicalBranchId)
        XCTAssertEqual(key.agentId, id.agentId)
        XCTAssertEqual(key.sessionId, id.sessionId)
        XCTAssertEqual(key.logicalBranchId, id.logicalBranchId)
        XCTAssertEqual(key.storageKey, "agent-a/es-idmap/b1")
    }

    /// Projection label convention (2026-10-16 convergence supplement): compactLabel must mirror
    /// traceKey semantics (default agent omitted, session folds the last segment to ≤6 chars),
    /// client-split shard suffix kept — two client shards must be distinguishable in the UI.
    func testCompactLabelMirrorsTraceKeyConvention() throws {
        let key = try AgentExecutionKey.resolve(
            agentId: nil, sessionId: "01a13e47-9dc810ab", logicalBranchId: "main")
        XCTAssertEqual(key.traceKey, "c810ab/main")
        XCTAssertEqual(
            EngineExecutionStateSnapshot.compactLabel(mapKey: key.storageKey),
            key.traceKey)
        XCTAssertEqual(
            EngineExecutionStateSnapshot.compactLabel(mapKey: key.storageKey + "#b2b3ae34"),
            "c810ab/main#b2b3ae34")
        XCTAssertEqual(
            EngineExecutionStateSnapshot.compactLabel(mapKey: "agent-x/01a13e47-9dc810ab/main"),
            "agent-x/c810ab/main")
        // Non-standard storageKey shape (degraded path): last 12 chars + shard suffix.
        XCTAssertEqual(
            EngineExecutionStateSnapshot.compactLabel(mapKey: "irregular#abc"),
            "irregular#abc")
    }

    /// F1 regression pin (2026-10-16 review): display labels can collide after lossy compression —
    /// two sessions with different raw keys but the same compressed label need different mapKeys.
    /// ForEach must not use label as the id.
    func testCollidingLabelsKeepDistinctIdentities() {
        let first = "default/s-aaaa111111/main"
        let second = "default/s-bbbb111111/main"
        let firstLabel = EngineExecutionStateSnapshot.compactLabel(mapKey: first)
        let secondLabel = EngineExecutionStateSnapshot.compactLabel(mapKey: second)
        XCTAssertEqual(firstLabel, secondLabel, "用例构造前提：两键压缩标签必须相同")
        XCTAssertNotEqual(first, second, "身份必须以完整 mapKey 区分，不受标签碰撞影响")
    }

    /// F4 tightening (2026-10-16 review): the production label path is label(mapKey:executionKey:)
    /// — with executionKey it restores the shard suffix from the traceKey+storageKey prefix diff,
    /// so that branch needs its own collision/preservation pin (compactLabel tests miss it).
    func testProductionLabelBranchKeepsShardSuffix() throws {
        let key = try AgentExecutionKey.resolve(
            agentId: nil, sessionId: "01a13e47-9dc810ab", logicalBranchId: "main")
        XCTAssertEqual(key.traceKey, "c810ab/main")
        XCTAssertEqual(
            EngineExecutionStateSnapshot.label(mapKey: key.storageKey, executionKey: key),
            key.traceKey)
        XCTAssertEqual(
            EngineExecutionStateSnapshot.label(
                mapKey: key.storageKey + "#b2b3ae34", executionKey: key),
            "c810ab/main#b2b3ae34")
        XCTAssertEqual(
            EngineExecutionStateSnapshot.label(mapKey: "unrelated", executionKey: key),
            key.traceKey)
    }

    /// F2 residual closure regression (2026-10-16 re-review): on compact-label collision (same
    /// agent/session tail/branch) the fork display id must still be distinguishable — the digest
    /// slot comes from the full storageKey. Also pins stability: same key, same id.
    func testForkProvenanceLabelsDistinctUnderLabelCollision() {
        let first = "default/s-aaaa111111/main"
        let second = "default/s-bbbb111111/main"
        XCTAssertEqual(
            EngineExecutionStateSnapshot.compactLabel(mapKey: first),
            EngineExecutionStateSnapshot.compactLabel(mapKey: second),
            "用例构造前提：两键紧凑标签必须相同（碰撞场景）")
        XCTAssertNotEqual(
            EngineExecutionStateSnapshot.forkProvenanceLabel(storageKey: first),
            EngineExecutionStateSnapshot.forkProvenanceLabel(storageKey: second),
            "完整键不同的 fork 展示标识必须可区分")
        XCTAssertEqual(
            EngineExecutionStateSnapshot.forkProvenanceLabel(storageKey: first),
            EngineExecutionStateSnapshot.forkProvenanceLabel(storageKey: first),
            "同键标识必须稳定")
        XCTAssertTrue(
            EngineExecutionStateSnapshot.forkProvenanceLabel(storageKey: first)
                .hasSuffix("~" + EngineExecutionStateSnapshot.digestSuffix(first)),
            "展示标识 = 紧凑标签 + 摘要后缀的组成形态")
    }

    /// F4 tightening (2026-10-16 review): identity direct mapping must be pinned on the **prod
    /// call path**. execute → generate identity passthrough is observable via lineage (an admission
    /// failure is also a failed execution, recording the original triple) — a wrong or reordered
    /// field on the protocol surface turns red here. No refactor: no new seam for the test.
    func testExecuteIdentityPassthroughPinnedByLineage() async {
        let runtime = freshRuntime()
        let id = ExecutionID(agentId: "agent-pin", sessionId: "es-pin", logicalBranchId: "bp")
        do {
            _ = try await runtime.execute(ExecutionRequest(
                requestId: "pin-exec", identity: id,
                messages: [.object(["role": .string("user"),
                                    "content": .string("x")])],
                config: ModelConfig()))
            XCTFail("未加载模型时 execute 应抛错")
        } catch {
            // Expect: notLoaded
        }
        let records = runtime.lineage.snapshot.records
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.requestId, "pin-exec")
        XCTAssertEqual(records.first?.agentId, id.agentId)
        XCTAssertEqual(records.first?.sessionId, id.sessionId)
        XCTAssertEqual(records.first?.logicalBranchId, id.logicalBranchId)
        XCTAssertEqual(records.first?.status, .failed)
    }

    /// Projection read-only-ness (2026-10-16 suppl.): an unloaded runtime projection
    /// must be available with zero side effects — no throw, no change to isGenerating/isRunning.
    func testExecutionStateSnapshotWithoutModel() {
        let runtime = freshRuntime()
        let snapshot = runtime.executionStateSnapshot()
        XCTAssertFalse(snapshot.isRunning)
        XCTAssertTrue(snapshot.sessions.isEmpty)
        XCTAssertTrue(snapshot.lineageRecords.isEmpty)
        XCTAssertTrue(snapshot.forks.isEmpty)
        XCTAssertEqual(snapshot.pendingRequests, 0)
        XCTAssertEqual(snapshot.activeGenerations, 0)
    }
}

/// S4 P2-1 tightening (review round nine): "proof of underlying-error passthrough" on the async
/// path must assert the exact error type — any error passing hides delegation vs impl bug.
func XCTAssertThrowsNotLoadedAsync(
    _ expression: @autoclosure () async throws -> some Any
) async {
    do {
        _ = try await expression()
        XCTFail("预期抛 RuntError.notLoaded，实际成功返回")
    } catch let error as RuntError {
        if case .notLoaded = error {
            // Expected
        } else {
            XCTFail("意外 RuntError: \(error)")
        }
    } catch {
        XCTFail("意外错误类型: \(error)")
    }
}
