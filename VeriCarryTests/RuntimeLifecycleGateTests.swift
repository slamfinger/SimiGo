import XCTest
@testable import VeriCarry

/// RuntimeLifecycleGate contract test (Tier 1: load/stop/suspend/resume mutual exclusion).
/// Audit P2: add second-layer strength — serial, waiter cancellation, grant to the next waiter,
/// cancel/grant race, and hundreds of stress rounds without hanging.
final class RuntimeLifecycleGateTests: XCTestCase {
    // MARK: - Mutual exclusion semantics

    func testSecondOperationWaitsUntilFirstReleases() async throws {
        let gate = RuntimeLifecycleGate()
        let aStarted = TestSignal()
        let releaseA = TestSignal()
        let bStarted = TestSignal()

        let taskA = Task {
            try await gate.withLock {
                await aStarted.fire()
                await releaseA.wait()
            }
        }

        await aStarted.wait()

        let taskB = Task {
            try await gate.withLock {
                await bStarted.fire()
            }
        }

        try await Task.sleep(nanoseconds: 200_000_000)
        let bStartedEarly = await bStarted.fired
        XCTAssertFalse(bStartedEarly, "持有者未释放时第二个操作不得进入")

        await releaseA.fire()
        try await withTestTimeout(seconds: 5) {
            await bStarted.wait()
        }
        try await withTestTimeout(seconds: 5) { try await taskB.value }
        try await taskA.value
    }

    func testWithLockVoidSkipsOperationWhenCancelled() async throws {
        let gate = RuntimeLifecycleGate()
        let aStarted = TestSignal()
        let releaseA = TestSignal()

        let taskA = Task {
            await gate.withLockVoid {
                await aStarted.fire()
                await releaseA.wait()
            }
        }

        await aStarted.wait()

        let ran = TestSignal()
        let waiterTask = Task {
            await gate.withLockVoid {
                await ran.fire()
            }
        }

        try await Task.sleep(nanoseconds: 200_000_000)
        waiterTask.cancel()
        try await withTestTimeout(seconds: 5) { await waiterTask.value }

        let ranAfterCancel = await ran.fired
        XCTAssertFalse(ranAfterCancel, "取消的 withLockVoid 不得执行操作体")

        await releaseA.fire()
        try await taskA.value

        // gate still usable
        try await withTestTimeout(seconds: 5) {
            await gate.withLockVoid {}
        }
    }

    // MARK: - Waiter cancellation

    func testCancelledWaiterThrowsAndGateStaysUsable() async throws {
        let gate = RuntimeLifecycleGate()
        let aStarted = TestSignal()
        let releaseA = TestSignal()

        let taskA = Task {
            try await gate.withLock {
                await aStarted.fire()
                await releaseA.wait()
            }
        }

        await aStarted.wait()

        let waiterTask = Task {
            try await gate.withLock { "ran" }
        }

        try await Task.sleep(nanoseconds: 200_000_000)
        waiterTask.cancel()

        do {
            _ = try await withTestTimeout(seconds: 5) { try await waiterTask.value }
            XCTFail("等待中的取消应抛 CancellationError")
        } catch is CancellationError {
            // Expected path (withTestTimeout propagates the original error)
        } catch is TestTimeout {
            XCTFail("取消的等待者不得悬挂")
        } catch {
            XCTFail("意外错误: \(error)")
        }

        await releaseA.fire()
        try await taskA.value

        try await withTestTimeout(seconds: 5) {
            try await gate.withLock {}
        }
    }

    // MARK: - Races and stress

    /// Cancel vs grant race: waiter.cancel and holder.release concurrently;
    /// exactly one of cancel / grant must happen, and the gate must not wedge on busy.
    func testCancelAndReleaseRaceKeepsGateUsable() async throws {
        try await withTestTimeout(seconds: 120) {
            for round in 0..<150 {
                let gate = RuntimeLifecycleGate()
                let started = TestSignal()
                let releaseHolder = TestSignal()

                let holder = Task {
                    try await gate.withLock {
                        await started.fire()
                        await releaseHolder.wait()
                    }
                }

                await started.wait()

                let waiter = Task {
                    try await gate.withLock { "ran" }
                }

                // Let the waiter queue (it may not have yet — both paths must converge)
                try await Task.sleep(nanoseconds: 30_000_000)
                waiter.cancel()
                await releaseHolder.fire()

                _ = try? await holder.value
                _ = try? await waiter.value

                // Probe: the gate must not be stuck busy
                try await gate.withLock {}
            }
        }
    }

    /// Hundreds of random cancels: waiters converge, exclusion holds, the gate ends usable.
    func testStressRandomCancellationRounds() async throws {
        try await withTestTimeout(seconds: 120) {
            let overlap = OverloadTracker()

            for round in 0..<150 {
                let gate = RuntimeLifecycleGate()
                let started = TestSignal()
                let releaseHolder = TestSignal()

                let holder = Task {
                    try await gate.withLock {
                        await overlap.enter()
                        await started.fire()
                        try? await Task.sleep(nanoseconds: 20_000_000)
                        await overlap.exit()
                        await releaseHolder.wait()
                    }
                }

                await started.wait()

                var waiters: [Task<String, Error>] = []
                for waiterIndex in 0..<3 {
                    let task = Task {
                        try await gate.withLock {
                            await overlap.enter()
                            try? await Task.sleep(nanoseconds: 5_000_000)
                            await overlap.exit()
                            return "w\(waiterIndex)"
                        }
                    }
                    waiters.append(task)
                }

                // Randomly cancel one waiter (timing may cancel all / none)
                if round % 2 == 0 {
                    try await Task.sleep(nanoseconds: 10_000_000)
                    waiters[Int(round / 2) % 3].cancel()
                }

                await releaseHolder.fire()

                try await withTestTimeout(seconds: 10) {
                    try await holder.value
                    for waiter in waiters {
                        _ = try? await waiter.value
                    }
                }
            }

            let maxOverlap = await overlap.maxConcurrent
            XCTAssertEqual(maxOverlap, 1, "gate 内任何时刻至多一个操作体在执行（实测 \(maxOverlap)）")
        }
    }

    /// Exclusion overlap observer: enter/exit tracks concurrency depth.
    private actor OverloadTracker {
        private var current = 0
        private var peak = 0

        func enter() {
            current += 1
            peak = max(peak, current)
        }

        func exit() {
            current -= 1
        }

        var maxConcurrent: Int { peak }
    }
}
