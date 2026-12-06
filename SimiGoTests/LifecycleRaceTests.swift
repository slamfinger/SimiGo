import XCTest
@testable import SimiGo

/// External review, third round, P1 candidate (2026-09-19): the lifecycle race between
/// generate() and suspendIfIdle(), suspend/resume round trips, checkpoint error paths.
///
/// Gating: `SIMIGO_LIFECYCLE_RACE=1` (needs local weights; `SIMIGO_FORK_MODEL` names the model
/// path, default Cyber-Tiel production equivalent) — same convention as BranchForkTests;
/// by default `XCTSkip` so regular runs stay clean.
///
/// Test seam: `RuntimeTuning.suspendIdleTimeoutOverrideSeconds` (default nil = production
/// semantics unchanged). Set to 0 and "idle task ⇒ suspendable" lets the suspend window be
/// hammered deterministically; the invariant asserted is **generate succeeds throughout +
/// consistent final state** (if real, generate fails with notLoaded/model_execution_error).
final class LifecycleRaceTests: XCTestCase {
    /// Env gating + model path (missing ⇒ skip, leaves regular test runs unpolluted).
    private static func requireModel() throws -> String {
        guard ProcessInfo.processInfo.environment["SIMIGO_LIFECYCLE_RACE"] == "1" else {
            throw XCTSkip("生命周期竞态：需 SIMIGO_LIFECYCLE_RACE=1 且本机存在权重")
        }
        guard let path = ProcessInfo.processInfo.environment["SIMIGO_FORK_MODEL"],
              !path.isEmpty else {
            throw XCTSkip("生命周期竞态：需 SIMIGO_FORK_MODEL 指定本机测试权重")
        }
        guard FileManager.default.fileExists(atPath: path + "/config.json") else {
            throw XCTSkip("模型不存在：\(path)")
        }
        return path
    }

    private static func greedyConfig() -> ModelConfig {
        var cfg = ModelConfig()
        cfg.temperature = 0
        cfg.maxTokens = 16
        cfg.disableThinking = true
        cfg.useMTP = false
        return cfg
    }

    @discardableResult
    private func gen(
        _ runtime: NativeMLX, _ tag: String, _ content: String
    ) async throws -> GenerationResult {
        let requestId = "race-\(tag)-\(UUID().uuidString.prefix(8).lowercased())"
        await RuntimeLifecycleCoordinator.shared.register(
            requestID: requestId, sessionID: "race")
        return try await runtime.generate(
            requestId: requestId,
            sessionId: "race",
            messages: [.object([
                "role": .string("user"),
                "content": .string(content),
            ])],
            tools: nil,
            config: Self.greedyConfig()
        ) { _ in }
    }

    // MARK: - headless regression (no weights needed)

    /// With no model loaded, loadSessionCache must refuse before touching the state pool, and
    /// suspendIfIdle returns false for a non-running instance — no half-initialised state.
    func testLoadSessionCacheWithoutModelDoesNotPoisonState() async throws {
        let runtime = NativeMLX(
            info: ModelInfo(path: "/nonexistent-model", kind: .mlx),
            config: ModelConfig())
        do {
            _ = try await runtime.loadSessionCache(
                sessionId: "nope",
                from: URL(fileURLWithPath: "/nonexistent-checkpoint-dir"))
            XCTFail("未加载模型时 loadSessionCache 应抛错")
        } catch RuntError.notLoaded {
            // Expected exact error: the notLoaded guard fires first, zero state-pool touches
            // (error-type assertion tightened, review round four P2)
        } catch {
            XCTFail("意外错误类型: \(error)")
        }
        XCTAssertFalse(runtime.isGenerating)
        let suspended = await runtime.suspendIfIdle()
        XCTAssertFalse(suspended, "未运行实例不可被挂起")
    }

    // MARK: - Generate vs suspend race (gated, needs weights)

    func testGenerateSurvivesSuspendIfIdleHammeringAndResumeRoundtrip() async throws {
        let modelPath = try Self.requireModel()
        let runtime = NativeMLX(
            info: ModelInfo(path: modelPath, kind: .mlx),
            config: Self.greedyConfig())

        // Load: start() is the only public entry (includes the HTTP server bind). Tests use
        // port 0 (system-assigned ephemeral port, no fixed port) and restore the
        // InferenceNodeConfiguration snapshot awaitably before exit — that fixes the async
        // defer dangling-window problem (review round four P2 adopted).
        let configSnapshot = await MainActor.run {
            InferenceNodeConfiguration.shared.snapshot()
        }
        var configRestored = false
        func restoreConfig() async {
            guard !configRestored else { return }
            configRestored = true
            await MainActor.run {
                InferenceNodeConfiguration.configure(
                    bindHost: configSnapshot.bindHost,
                    advertisedHost: configSnapshot.advertisedHost,
                    port: configSnapshot.port,
                    bonjourEnabled: configSnapshot.bonjourEnabled)
            }
        }
        // Resource cleanup (review round five P1 adopted): start() holds ModelContainer/
        // HTTPServer/session KV — the test must stop() on exit or model residency pollutes
        // later tests. Idempotent; stop() does not throw, so it cannot mask the real failure.
        var runtimeStopped = false
        func stopRuntime() async {
            guard !runtimeStopped else { return }
            runtimeStopped = true
            await runtime.stop()
        }
        // Test switch restored explicitly (review round six P2 adopted): stops DEBUG static
        // config from leaving 0 in later tests in-process — same cleanup path as stop/restore.
        #if DEBUG
        var seamReset = false
        func resetTestSeam() {
            guard !seamReset else { return }
            seamReset = true
            RuntimeTuning.suspendIdleTimeoutOverrideSeconds = nil
        }
        #else
        func resetTestSeam() {}
        #endif

        // Race hammering: 3 generation rounds, each with parallel rapid suspendIfIdle calls.
        // Invariant: however many times suspend hits inside the window, generate must complete.
        do {
            try await runtime.start(ModelInfo(path: modelPath, kind: .mlx), port: 0)

            // Warm-up: create the session
            _ = try await gen(runtime, "warm", "只回复:OK")

            // Open the seam: idle task allows suspend (production default nil unaffected).
            // Release builds lack the symbol (RuntimeTuning is #if DEBUG-gated); then keep the
            // production timeout and log the result as PROTECTION_PASS_NO_HIT.
            #if DEBUG
            RuntimeTuning.suspendIdleTimeoutOverrideSeconds = 0
            #endif

            var suspendWins = 0
            for round in 1...3 {
                let hammer = Task {
                    var wins = 0
                    for _ in 0..<200 {
                        if await runtime.suspendIfIdle() { wins += 1 }
                        try? await Task.sleep(nanoseconds: 2_000_000)
                    }
                    return wins
                }
                let result = try await gen(
                    runtime, "r\(round)", "第\(round)轮:只回复收到")
                XCTAssertFalse(
                    result.text.isEmpty, "round\(round) 生成不应为空")
                suspendWins += try await hammer.value
            }

            // Terminal consistency: running, container present, can keep generating
            let after = try await gen(runtime, "final", "只回复:END")
            XCTAssertFalse(after.text.isEmpty)

            // Repeated suspend/resume round trips (review item 5): suspend → auto-resume ok →
            // suspend again ok → suspend twice must be false (no double release).
            let s1 = await runtime.suspendIfIdle()
            XCTAssertTrue(s1, "任务空时应当可挂起")
            let resumed = try await gen(runtime, "resume", "只回复:BACK")
            XCTAssertFalse(resumed.text.isEmpty, "挂起后新请求应自动恢复并成功")
            let s2 = await runtime.suspendIfIdle()
            XCTAssertTrue(s2, "恢复后应可再次挂起")
            let s3 = await runtime.suspendIfIdle()
            XCTAssertFalse(s3, "已挂起实例重复挂起应返回 false，不重复释放")

            // Stop terminally closes the current operation gate. Restarting the
            // same NativeMLX instance must use a fresh gate, not the old closed one.
            await runtime.stop()
            runtimeStopped = false
            try await runtime.start(ModelInfo(path: modelPath, kind: .mlx), port: 0)
            let afterRestart = try await gen(runtime, "restart", "只回复:RESTARTED")
            XCTAssertFalse(afterRestart.text.isEmpty, "stop/start 同一实例后生成必须恢复")

            // Result semantics, layered (review round four P1 adopted):
            // RACE_WINDOW_HIT        = race window truly covered and generate survived — full proof
            // PROTECTION_PASS_NO_HIT = protection invariant holds but the window was not covered —
            //   must not claim race verification; record only that the protection side holds
            let outcome = suspendWins > 0 ? "RACE_WINDOW_HIT" : "PROTECTION_PASS_NO_HIT"
            print("[race] outcome=\(outcome) suspendWins=\(suspendWins) generate 全部存活")
        } catch {
            resetTestSeam()
            await stopRuntime()
            await restoreConfig()
            throw error
        }
        resetTestSeam()
        await stopRuntime()
        await restoreConfig()
    }
}
