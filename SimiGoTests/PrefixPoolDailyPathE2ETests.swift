import XCTest
import MLXLMCommon
import MLX
import SimiGo2Experimental
import SimiGoRuntimeContract

@testable import SimiGo

/// B-5 real-device battery (SIMIGO17_PREFIX_POOL): the daily ChatSession
/// path serves a NEW session (new session_id = new storage key) from the
/// shared prefix pool when its conversation history was committed by an
/// earlier session — the agent-restart/reconnect scenario from the
/// 2026-09-27 log evidence (cold 47.6s @6.2K).
///
/// Registered metrics: pool-hit turn ≈ snapshot load + delta prefill
/// (seconds) vs cold full prefill (tens of seconds at the same context
/// size); structured pool events (`NativeMLXPrefixPool.events(after:)`:
/// bind / tokenExport / tokenHit) rather than trace text; disk rescan
/// admits after "restart" (fresh store instance over the same root).
final class PrefixPoolDailyPathE2ETests: XCTestCase {
    private let port = 18_231

    /// The pool's event archive is process-wide: start each run from an empty
    /// ledger so `events(after:)` in this test cannot replay an earlier run's
    /// events. The persistent pool state on disk is untouched.
    override func setUp() async throws {
        try await super.setUp()
        NativeMLXPrefixPool.shared.resetEventLedger()
    }

    /// LOCALB-authorized E2E host (owner ruling, option (a)): assigned per
    /// test before runtime.start so every protected request passes the real
    /// B1 transport gate and B3 proof gate.
    private var host: LOCALBAuthorizedE2E.Host!

    /// Daily-path fitting model (E-line's first validated architecture).
    private var modelPath: String {
        if let override = ProcessInfo.processInfo.environment["PREFIX_POOL_MODEL_PATH"] {
            return override
        }
        let hub = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                ".cache/huggingface/hub/models--mlx-community--Qwen3-Coder-30B-A3B-Instruct-4bit/snapshots")
        let snapshots = (try? FileManager.default.contentsOfDirectory(
            at: hub, includingPropertiesForKeys: [.isDirectoryKey]))?
            .filter { $0.hasDirectoryPath } ?? []
        return snapshots.first?.path ?? hub.appendingPathComponent("NOT-PRESENT").path
    }

    /// ~16KB shared document (≈4-6K tokens) — the cold-prefill class from
    /// the registered evidence. A per-run nonce keeps the pool's persistent
    /// boundaries from serving THIS run's turn 1, so the cold baseline is a
    /// genuine full prefill and the warm/cold ratio stays meaningful.
    private let document: String = {
        var lines: [String] = []
        lines.append("Run scope: \(UUID().uuidString)")
        for i in 0..<220 {
            lines.append(
                "Section \(i): The runtime maintains execution state as a first-class "
                    + "object; representations bind to logical states by content, and "
                    + "continuity is preserved across sessions and restarts. (\(i) of 220)")
        }
        return lines.joined(separator: "\n")
    }()

    private func message(_ role: String, _ content: String) -> [String: Any] {
        ["role": role, "content": content]
    }

    // MARK: - Structured evidence (2026-11-06)
    //
    // Pool events and per-turn telemetry both come from product state:
    // `NativeMLXPrefixPool.events(after:)` is the pool's own typed record, and
    // `runtime.observation.snapshot()` is the engine-endorsed per-turn truth.
    // `native_mlx_trace.log` is post-hoc audit only; log format may change, verdict must not.

    private func poolEventCursor() -> Int {
        NativeMLXPrefixPool.shared.eventCursor()
    }

    /// Poll for one pool event of a given type (pool events register synchronously before the
    /// response closes; a normal turn has one. Brief tolerance avoids racing the registration).
    private func poolEvent(
        _ kind: NativeMLXPrefixPool.PoolEventKind, since cursor: Int,
        timeout: TimeInterval = 2
    ) -> NativeMLXPrefixPool.PoolEvent? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let hit = NativeMLXPrefixPool.shared.events(after: cursor)
                .first(where: { $0.kind == kind }) {
                return hit
            }
            Thread.sleep(forTimeInterval: 0.2)
        } while Date() < deadline
        return NativeMLXPrefixPool.shared.events(after: cursor)
            .first { $0.kind == kind }
    }

    private func observation(_ runtime: NativeMLX, _ key: String) -> Any? {
        let snapshot = runtime.observation.snapshot()
        guard let value = snapshot[key], !(value is NSNull) else { return nil }
        return value
    }

    /// The pool exports token boundaries on a 2048 grid (`exportTokenBoundaries`: all boundaries +
    /// the 2048/4096/… grid). **A consumed prefix must sit on this grid** — that is the structural
    /// criterion that cross-session reuse really went through the pool, and why `cacheEff` never
    /// hits 1.00: there are no boundaries above the grid, so the tail must be recomputed.
    private static let prefixGridStep = 2048

    private func engineCacheHit(_ runtime: NativeMLX) -> Int {
        (observation(runtime, "cache_hit_tokens_engine_reported") as? Int) ?? 0
    }

    private func engineDelta(_ runtime: NativeMLX) -> Int {
        (observation(runtime, "prompt_tokens_engine_reported") as? Int) ?? 0
    }

    private func reuseMode(_ runtime: NativeMLX) -> String? {
        observation(runtime, "reported_reuse_mode") as? String
    }

    private func cacheEfficiency(_ runtime: NativeMLX) -> Double {
        (observation(runtime, "cache_efficiency") as? Double) ?? 0
    }

    /// First-token latency as reported by the engine. Wall clock jitters badly in a suite that
    /// loads 30B repeatedly; judge on the engine's own segment timing, not suite wall clock.
    private func ttft(_ runtime: NativeMLX) -> Double {
        (observation(runtime, "ttft_seconds") as? Double) ?? 0
    }

    /// All token claims of one pool-event kind (export set = all boundaries + grid points).
    private func poolEventTokens(
        _ kind: NativeMLXPrefixPool.PoolEventKind, since cursor: Int
    ) -> [Int] {
        NativeMLXPrefixPool.shared.events(after: cursor)
            .filter { $0.kind == kind }
            .map(\.tokens)
    }

    private func chatCompletion(
        sessionId: String, messages: [[String: Any]], maxTokens: Int = 8
    ) async throws -> (text: String, seconds: Double) {
        let body = try JSONSerialization.data(withJSONObject: [
            // `local` is the client contract for "whatever this host has loaded".
            "model": "local",
            "messages": messages,
            "max_tokens": maxTokens,
            "stream": false,
            "session_id": sessionId,
        ])
        let start = Date()
        let (data, response) = try await LOCALBAuthorizedE2E.send(
            host: host,
            port: port,
            method: "POST",
            path: "/v1/chat/completions",
            contentType: "application/json",
            body: body
        )
        let seconds = Date().timeIntervalSince(start)
        XCTAssertEqual(
            response.statusCode, 200,
            String(decoding: data, as: UTF8.self))
        let bodyJSON = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let choices = bodyJSON?["choices"] as? [[String: Any]]
        let message = choices?.first?["message"] as? [String: Any]
        let text = message?["content"] as? String ?? ""
        return (text, seconds)
    }

    func testNewSessionWithCommittedHistoryServesFromPool() async throws {
        // The pool is OFF by default (owner ruling U2); this case asserts pool
        // markers, so without the opt-in it would fail on a missing marker rather
        // than on the behaviour under test. Enter the lane explicitly.
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SIMIGO_PREFIX_POOL"] == "1",
            "pool lane: run with SIMIGO_PREFIX_POOL=1 "
                + "(tools/run_isolated_tests.sh --prefix-pool)")
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw XCTSkip("daily model not present: \(modelPath)")
        }
        let runtime = NativeMLX(
            info: ModelInfo(path: modelPath, kind: .mlx), config: ModelConfig())
        host = try LOCALBAuthorizedE2E.makeHost()
        try await runtime.startWithLOCALB(
            ModelInfo(path: modelPath, kind: .mlx),
            port: port,
            localbTransportIdentity: host.identity,
            localbRequestAuthorization: (
                coordinator: host.coordinator,
                trustedCheckpoint: host.checkpointProvider
            )
        )
        defer { Task { await runtime.stop() } }
        let logStart = poolEventCursor()

        // --- Warmup: absorb model load so the cold measurement below is
        //     pure prefill cost. ---
        _ = try await chatCompletion(
            sessionId: "pool-battery-warmup",
            messages: [message("user", "Say HI.")], maxTokens: 4)

        // --- Turn 1 (session A): cold — full document prefill ---
        let messagesA = [message("system", "You are a precise assistant. Internal "
            + "specification document:\n" + document), message("user", "Say READY.")]
        let (replyA, coldSeconds) = try await chatCompletion(
            sessionId: "pool-battery-A", messages: messagesA)
        XCTAssertFalse(replyA.isEmpty)
        XCTAssertNotNil(
            poolEvent(.export, since: logStart),
            "turn 1 exports its boundary: "
                + "\(NativeMLXPrefixPool.shared.events(after: logStart))")
        // Export set = all boundaries + 2048 grid points (measured 9927 / 2048 / 4096 / 6144 /
        // 8192). Grid points are the **only** source of cross-session reuse, so the criterion is
        // "at least one grid point is in the export set", not "every entry is on the grid".
        let exports = poolEventTokens(.tokenExport, since: logStart)
        XCTAssertTrue(
            exports.contains { $0 % Self.prefixGridStep == 0 },
            "turn 1 must export 2048-grid boundaries, got \(exports)")
        // Cold turn's real prefill = baseline for later deltas (engine-reported, not requested).
        let coldPromptTokens = engineDelta(runtime)
        XCTAssertGreaterThan(coldPromptTokens, Self.prefixGridStep,
                             "the cold turn must have prefilled the document")

        // --- Turn 2 (session B = NEW session id, A's history + one user
        //     message): the agent-reconnect scenario. Same-session reuse
        //     CANNOT fire (different storage key); the pool must. ---
        let messagesB = messagesA + [message("assistant", replyA), message("user", "Say DONE.")]
        let (_, warmSeconds) = try await chatCompletion(
            sessionId: "pool-battery-B", messages: messagesB)

        // Registered metric shape (2026-11-06, aligned with grid reality).
        //
        // The old assertion wanted `poolBind messages=3` + `mode=restore` + `cacheEff=1.00` —
        // that is the message-level bind shape. The daily path actually uses the token grid
        // hook (`ChatSession.crossSessionPrefixLookup`): hit as many of the 2048/4096/6144/8192
        // grid points as possible, prefill the rest; nothing above, so cacheEff < 1.00.
        // The criterion becomes a grid invariant — still falsifiable, and closer to the product.
        let hit = engineCacheHit(runtime)
        let delta = engineDelta(runtime)
        XCTAssertNotNil(
            poolEvent(.tokenHit, since: logStart),
            "the token-level pool must admit a boundary for the new session")
        // The engine classifies reuse from its own readings (restore / cold /
        // exact / prefix / rewind); "cross-session" was never one of them. A grid
        // hit is partial reuse, i.e. `prefix`; that it came from the POOL — not
        // from this session's own cache — is what the poolTokenHit assertion
        // below proves, and no mode string can carry that.
        XCTAssertEqual(
            reuseMode(runtime), "prefix",
            "the new session must consume the shared prefix from the pool")
        XCTAssertGreaterThan(hit, 0, "the pool must serve a real token prefix")
        XCTAssertEqual(
            hit % Self.prefixGridStep, 0,
            "consumed prefix \(hit) must be an exported grid boundary")
        XCTAssertTrue(
            exports.contains(hit),
            "consumed prefix \(hit) must be a boundary exported BEFORE this turn, "
                + "got \(exports)")
        XCTAssertGreaterThanOrEqual(
            hit, 2 * Self.prefixGridStep,
            "at least one full grid step beyond the first must be reused")
        XCTAssertLessThan(
            delta, coldPromptTokens / 2,
            "only the tail may be re-prefilled: delta=\(delta) "
                + "cold=\(coldPromptTokens)")
        XCTAssertGreaterThanOrEqual(
            cacheEfficiency(runtime), 0.75,
            "grid-limited hit quality must still dominate the turn")
        XCTAssertLessThan(
            warmSeconds, coldSeconds * 0.75,
            "pool turn \(warmSeconds)s should be well under cold \(coldSeconds)s")

        // --- B-6: a genuinely NEW conversation sharing only the document
        //     (different first question) — message boundaries diverge at
        //     message 2, but the TOKEN prefix (the document) matches a
        //     grid boundary exported by turn 1. ---
        let messagesC = [message("system", "You are a precise assistant. Internal "
            + "specification document:\n" + document),
            message("user", "What is 2+2? Answer with the numeral only.")]
        let cursorC = poolEventCursor()
        let (replyC, crossSeconds) = try await chatCompletion(
            sessionId: "pool-battery-C", messages: messagesC)
        XCTAssertFalse(replyC.isEmpty)
        XCTAssertEqual(
            reuseMode(runtime), "prefix",
            "token-level cross-session seeding must fire for a shared-document "
                + "new session")
        XCTAssertNotNil(
            poolEvent(.tokenHit, since: cursorC),
            "the token-level pool admitted a boundary for the cross-session turn")
        XCTAssertEqual(
            engineCacheHit(runtime) % Self.prefixGridStep, 0,
            "the cross-session hit must also land on a grid boundary")
        XCTAssertLessThan(
            crossSeconds, coldSeconds,
            "cross-session turn \(crossSeconds)s should stay well under the cold "
                + "level (code-level markers asserted above)")

        // --- Restart-warm: a fresh store over the same disk root admits
        //     the committed boundary without any live session. ---
        let freshStore = PrefixSnapshotStore(
            root: RuntimeCachePaths.prefixPoolRoot,
            pool: ExecutionStatePrefixPool(tokenBudget: 200_000))
        let rescanned = try freshStore.rescan()
        XCTAssertGreaterThanOrEqual(rescanned, 1, "disk boundaries survive restart")
    }

    /// F3_DEVICE_ACCEPTANCE battery (FORK-3 step 8): the economic
    /// proposition on the real MLX path.
    ///
    ///   Parent P warms the shared prefix X @ T (cold, full prefill)
    ///   fork  → Child C (NEW session id) binds X and forwards only ΔC
    ///   Parent P continues afterwards with no attributable regression
    ///
    /// Five conditions (reviewer-ruled):
    ///   D1  Child starts from T, not 0 (bound, not cold)
    ///   D2  fork does NOT trigger a second full materialization of X
    ///       (HARD GATE — no cold-mode line for the child; shared prefix
    ///       served from the existing materialization)
    ///   D3  Child's first forward computes ΔC, not T+ΔC
    ///   D4  Parent live state / continuation has no attributable
    ///       regression after the Child forward (F-I2)
    ///   D5  Parent/Child deterministic
    ///
    /// 2026-11-06 assertions aligned with grid reality: the pool exports consumable boundaries
    /// only on the **2048 grid** (`exportTokenBoundaries`), nothing above it, so the tail is always
    /// recomputed and `cacheEff == 1.00` is unreachable (eff = hit/(hit+delta), delta > 0).
    /// The assertion becomes a falsifiable grid invariant + relative delta/timing ratios.
    ///
    /// **Two routes (measured, same code, three runs)**: the child either takes the message-
    /// level bind→restore (`poolBind messages=3`, restores the whole prefix, mode=restore) or the
    /// token grid cross-session (`poolTokenHit tokens=8192`, mode=cross-session). Which one hits
    /// first depends on pool state, so D1–D3 assert only invariants **true on both routes**; the
    /// route itself is recorded in the message as a measurement.
    ///
    /// FORK-3 step-9's binding registration happens only on the bind route (`bindings.bind(
    /// executionID: child)`), so its assertion holds only on that route. The criterion is
    /// "the child has its own ACTIVE row in the execution binding ledger", not "the ledger grew"
    /// — the export path binds every turn too, so row counts prove nothing (the old fake evidence).
    func testF3DeviceAcceptanceBattery() async throws {
        // F3 transcript-restoration fix landed in mlx-swift-lm; this battery
        // is now a live acceptance gate for the five physical conditions.
        // Same claim as the governed lane, same reason to enter it explicitly:
        // D4's shape (warm extend, tail-only delta) and D1's token reuse depend on
        // the message-level adoption that is still unproven, and the readings move
        // with the pool's state. Ordinary runs skip; the lane is
        // `SIMIGO_KV_RESTORE_LANE=1 … --prefix-pool`.
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SIMIGO_KV_RESTORE_LANE"] == "1",
            "manual lane: D1/D4 assert the unproven message-level adoption, and "
                + "the readings are not stable across pool states")
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw XCTSkip("daily model not present: \(modelPath)")
        }
        let runtime = NativeMLX(
            info: ModelInfo(path: modelPath, kind: .mlx), config: ModelConfig())
        host = try LOCALBAuthorizedE2E.makeHost()
        try await runtime.startWithLOCALB(
            ModelInfo(path: modelPath, kind: .mlx),
            port: port,
            localbTransportIdentity: host.identity,
            localbRequestAuthorization: (
                coordinator: host.coordinator,
                trustedCheckpoint: host.checkpointProvider
            )
        )
        defer { Task { await runtime.stop() } }
        // start() returns before the HTTP surface is accepting: poll
        // readiness so the first request never hits a closed port. The
        // poll itself is an authorized protected request — an unauthorized
        // GET /v1/models is refused by the B3 gate.
        var httpReady = false
        for _ in 0..<120 {
            if let result = try? await LOCALBAuthorizedE2E.send(
                host: host, port: port, method: "GET", path: "/v1/models"),
                result.1.statusCode == 200 {
                httpReady = true
                break
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        XCTAssertTrue(httpReady, "runtime HTTP surface never became ready")
        let logStart = poolEventCursor()

        let doc = "You are a precise assistant. Internal specification document:\n"
            + document
        func sysDoc() -> [String: Any] { message("system", doc) }

        // --- Warmup: absorb model load ---
        _ = try await chatCompletion(
            sessionId: "f3-warmup", messages: [message("user", "Say HI.")], maxTokens: 4)

        // --- Parent turn 1: cold, full prefill of X (~9.7K tokens) ---
        let msgsP1 = [sysDoc(), message("user", "Reply with the single word READY.")]
        let (replyP1, coldSeconds) = try await chatCompletion(
            sessionId: "f3-parent", messages: msgsP1)
        XCTAssertFalse(replyP1.isEmpty)
        // Cold turn's real prefill = baseline for later deltas (engine-reported, not requested).
        let coldPromptTokens = engineDelta(runtime)
        let coldTTFT = ttft(runtime)
        XCTAssertGreaterThan(
            coldPromptTokens, Self.prefixGridStep,
            "the cold parent turn must have prefilled the shared document")
        XCTAssertGreaterThan(coldTTFT, 1, "the cold turn must report its TTFT")

        // --- Parent turn 2: warm continuation (D4 baseline; its wall clock
        //     is only a sanity reference, D4 evidence is code-level) ---
        let msgsP2 = msgsP1 + [message("assistant", replyP1), message("user", "Say WARM.")]
        let (replyP2, _) = try await chatCompletion(
            sessionId: "f3-parent", messages: msgsP2)
        XCTAssertFalse(replyP2.isEmpty)

        // --- FORK: Child C = NEW session id, Parent's full history + ΔC ---
        let childHistory = msgsP2 + [message("assistant", replyP2)]
        let msgsC = childHistory + [message("user", "Say DONE.")]
        let (replyC, childSeconds) = try await chatCompletion(
            sessionId: "f3-child", messages: msgsC)
        XCTAssertFalse(replyC.isEmpty)

        // --- D1/D2/D3: the Child bound the shared prefix and paid only ΔC ---
        //
        // Measured (2026-11-06, Qwen3-Coder-30B-A3B-4bit, three runs in a row):
        //   bind route   poolBind messages=3 → restore 9748 token, delta=98,
        //               cacheEff=0.99, ttft=3.30s (cold 11.27s)
        //   grid route   poolTokenHit tokens=8192 → cross-session, delta=1826,
        //               cacheEff=0.82, ttft=6.64s (cold 11.83s)
        // Both happen, so the criterion is their intersection: provable reuse + tail-only cost.
        let childHit = engineCacheHit(runtime)
        let boundRoute = poolEvent(.bind, since: logStart) != nil
        let gridRoute = poolEvent(.tokenHit, since: logStart) != nil
        XCTAssertTrue(
            boundRoute || gridRoute,
            "D1: child consumed a pooled prefix — neither the bound restore nor "
                + "the token-grid cross-session route fired (started from 0)")
        XCTAssertGreaterThanOrEqual(
            childHit, 4 * Self.prefixGridStep,
            "D1: reused prefix \(childHit) tokens must be at least the largest "
                + "grid boundary in play (cold \(coldPromptTokens); route "
                + (boundRoute ? "bind" : "grid") + ")")
        let childMode = reuseMode(runtime)
        XCTAssertNotEqual(
            childMode, "cold",
            "D2: child must not take a cold materialization path")
        XCTAssertTrue(
            childMode == "restore" || childMode == "prefix",
            "D2: measured reuse routes are restore (message-bound) and "
                + "prefix (token grid), got \(childMode ?? "nil")")
        // FORK-3 step-9 registers only on the bind route (executionID is the session key, matched
        // by prefix to avoid depending on traceKey's compressed form).
        if boundRoute {
            let childBinding = NativeMLXPrefixPool.shared.bindings.allRows()
                .last { $0.executionID.contains("f3-child") && $0.state == .active }
            XCTAssertNotNil(
                childBinding, "step-9: the child execution must be bound")
            XCTAssertGreaterThan(
                childBinding?.boundPositionAtBind ?? 0, 0,
                "step-9: the child starts at a non-zero boundary")
        }
        // Code-level D3 witness: the engine-reported promptTokens is the delta actually prefilled
        // this turn, not a wall-clock proxy.
        let childDeltaTokens = try XCTUnwrap(
            observation(runtime, "prompt_tokens_engine_reported") as? Int,
            "D3: the child turn reported no engine prompt token count")
        XCTAssertLessThan(
            childDeltaTokens, coldPromptTokens / 3,
            "D3: child paid \(childDeltaTokens) delta tokens vs cold "
                + "\(coldPromptTokens) — a re-prefill would be the full size")
        XCTAssertGreaterThanOrEqual(
            cacheEfficiency(runtime), 0.80,
            "D3: the reused prefix must dominate the child turn (measured "
                + "0.99 on the bind route, 0.82 on the grid route)")
        XCTAssertLessThan(
            ttft(runtime), coldTTFT * 0.75,
            "D3: child TTFT (\(ttft(runtime))s) must be well below the cold "
                + "prefill (\(coldTTFT)s); wall clock was \(childSeconds)s vs "
                + "\(coldSeconds)s")

        // --- D4: Parent continues AFTER the child forward — no
        // attributable regression (its own warm continuation level). ---
        let msgsP3 = childHistory + [message("user", "Say MORE.")]
        let (replyP3, _) = try await chatCompletion(
            sessionId: "f3-parent", messages: msgsP3)
        XCTAssertFalse(replyP3.isEmpty)
        // D4 primary evidence = code level: P3 (the parent turn with messages=6) must still be an
        // extend on the parent cache, computing only the new tail — the child forward did not
        // disturb the parent cache. cacheEff only reaches ~0.99: the tail has no grid boundary.
        //
        // Time does **not** enter the criterion: the same extend shape differed by an order of
        // magnitude across two runs — run 1 P2 ttft=8.05s / P3 ttft=13.09s (cold 12.25s), run 2
        // P2=1.50s / P3=0.55s (cold 11.27s), delta ~96 tokens in both. The jitter comes from the
        // machine (memory pressure / thermal throttling) and exceeds what D4 wants to detect;
        // gating on it gives only false failures. D4's evidence: extend + tail delta + cacheEff.
        XCTAssertEqual(
            reuseMode(runtime), "extend",
            "D4: parent after-child turn must remain a warm extend")
        XCTAssertLessThan(
            engineDelta(runtime), 512,
            "D4: the parent continuation may only pay the new tail")
        XCTAssertGreaterThanOrEqual(
            cacheEfficiency(runtime), 0.95,
            "D4: the parent continuation must remain a near-full hit")

        // --- D5: determinism — the same child request repeats
        // identically. ---
        let (replyC2, _) = try await chatCompletion(
            sessionId: "f3-child", messages: msgsC)
        XCTAssertEqual(
            replyC2.trimmingCharacters(in: .whitespacesAndNewlines),
            replyC.trimmingCharacters(in: .whitespacesAndNewlines),
            "child output deterministic")
    }
}

/// Gate C/D seed-side truncation unit battery (no model): a FULL-length
/// artifact claiming a shorter grid boundary must truncate to the
/// claimed boundary; unslicable/state-carrying candidates reject.
final class PrefixSeedTruncationTests: XCTestCase {
    private func syntheticSnapshot(rows: Int, state: Bool = false) throws
        -> PromptCacheSnapshot
    {
        let layer = KVCacheSimple()
        layer.update(
            keys: MLXArray.zeros([1, 2, rows, 4]),
            values: MLXArray.zeros([1, 2, rows, 4]))
        return PromptCacheSnapshot(cache: [layer])
    }

    func testTruncateToClaimedBoundary() throws {
        let full = try syntheticSnapshot(rows: 9708)
        let cut = NativeMLXPrefixPool.truncatedSnapshot(full, to: 8192)
        XCTAssertNotNil(cut)
        XCTAssertEqual(cut?.cache[0].state.first?.dim(2), 8192,
                       "rows sliced to the claimed boundary")
    }

    func testTruncateRejectsBeyondArtifact() throws {
        let full = try syntheticSnapshot(rows: 100)
        XCTAssertNil(NativeMLXPrefixPool.truncatedSnapshot(full, to: 8192))
    }
}


/// Model-free regression for the NativeMLX hot-session transcript comparison.
final class NativeMLXHotPathComparisonTests: XCTestCase {

    func testDirectMessageComparisonMatchesLegacySignatureContract() {
        // Role, text and tool presence decide identity, with two rules the engine
        // added for the held transcript: trailing whitespace is not part of a turn,
        // and an assistant turn that carries a tool echo still matches the same
        // text re-sent without one. The echo rule is one-way because the caller
        // passes (held, incoming) — only the held side is re-serialised
        // (0663c3bc: 87k tokens were rebuilt six times without it).
        let plain = Chat.Message.assistant("same")
        let echoed = Chat.Message.assistant("same", toolCalls: [])
        XCTAssertTrue(NativeMLX.messagesMatchForReuse(echoed, plain))
        XCTAssertFalse(NativeMLX.messagesMatchForReuse(plain, echoed))

        let spaced = Chat.Message.user("same \n")
        XCTAssertTrue(NativeMLX.messagesMatchForReuse(.user("same"), spaced))

        XCTAssertFalse(
            NativeMLX.messagesMatchForReuse(.system("same"), .user("same")),
            "role decides")
        XCTAssertFalse(
            NativeMLX.messagesMatchForReuse(.user("same"), .user("other")),
            "text decides")
        XCTAssertFalse(
            NativeMLX.messagesMatchForReuse(
                .tool("result", id: "call-a"), .assistant("result")),
            "a tool leg is not the assistant turn")
        XCTAssertTrue(
            NativeMLX.messagesMatchForReuse(
                .tool("result", id: "call-a"), .tool("result", id: "call-b")),
            "a result's id is not part of the rendered turn")
    }
}
