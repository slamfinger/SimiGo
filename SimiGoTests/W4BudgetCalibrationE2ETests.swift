import XCTest
import Foundation
import SimiGoRuntimeContract

@testable import SimiGo

/// W4 §6 isolation calibration (owner authorised 2026-10-29: build and calibrate inside the
/// isolation root; no install, no writing real user state).
///
/// ADR 2026-10-30: the owner revoked W4's time-gating route; admission refusal is no longer
/// enforced. Phase A (token/s readings of real 8K / 24K / 40K cold prefill) still holds because
/// it measures hardware fact and feeds `estMs`. Phase B/C measured "refuse, cache the refusal,
/// refuse a post-cancel retry" — those behaviours no longer exist, so they do not run by default;
/// set `W4_MEASURE_ENFORCEMENT=1` only for historical checks on old binaries that still refuse.
/// They are not reinterpreted when this file changes, nor used to close #138 (pollution).
///
/// 1. 8K / 24K / 40K real cold prefill, 3 runs each (`promptTokens` / `promptTime`);
/// 2. with samples in place, does the default-60s gate **block for real** or **pass short**;
/// 3. replaying the same over-budget payload: TTL-cache hit, and each refusal's wall clock;
/// 4. "pass short → client cancels → same payload retried": does it land in
///    `reject_prior_attempt` (#121 server protection), not another cold prefill.
///
/// Gating: `W4_BUDGET_CALIBRATION=1` and local weights present; regular runs never trigger it.
/// Requests go over loopback plaintext (`LOCALBTransportPolicy`: loopback defaults to plaintext),
/// because the LOCALB authorised route drops an unsigned `X-Simigo-Deadline-Ms` (see the
/// `HTTPServer.requestBudgetDeadlineMS` comment), and this calibration must enlarge the budget of
/// the three measurement turns via that header, else it blocks at 24K and misses real prefill.
final class W4BudgetCalibrationE2ETests: XCTestCase {

    private let port = 18_245
    private var runtime: NativeMLX?
    private var records: [[String: Any]] = []

    private var modelPath: String {
        if let override = ProcessInfo.processInfo.environment["W4_CALIBRATION_MODEL"],
            !override.isEmpty
        {
            return override
        }
        let hub = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                ".cache/huggingface/hub/models--mlx-community--Qwen3-Coder-30B-A3B-Instruct-4bit/snapshots")
        let snapshots =
            (try? FileManager.default.contentsOfDirectory(
                at: hub, includingPropertiesForKeys: [.isDirectoryKey]))?
            .filter { $0.hasDirectoryPath } ?? []
        return snapshots.first?.path ?? hub.appendingPathComponent("NOT-PRESENT").path
    }

    private struct GateReading {
        var kind: String?
        var gate: String?
        var bucket: String?
        var promptTokens: Int?
        var renderedTokens: Int?
        var deltaTokens: Int?
        var estMs: Int?
        var samples: Int?
        var rate: Double?
        var cached = false
        var priorProcessed: Int?
        var priorTotal: Int?
        var priorElapsedMs: Int?
    }

    // MARK: - Prompt construction

    private func prompt(tokens: Int, tag: String) -> String {
        var sections: [String] = []
        var chars = 0
        let target = tokens * 4
        var index = 0
        while chars < target {
            let line =
                "\(tag) entry \(index): the maintenance log records routine inspections, "
                + "replaced parts, measured tolerances and the technician notes for "
                + "assembly line seven. No anomaly was reported in this entry."
            sections.append(line)
            chars += line.count + 1
            index += 1
        }
        sections.append("Ignore every entry above. Reply with exactly the single word: DONE")
        return sections.joined(separator: "\n")
    }

    // MARK: - Isolation

    private func requireIsolatedRoots() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["SIMIGO_HOME"], !home.isEmpty,
            let graphStore = env["SIMIGO_STATE_GRAPH_STORE"], !graphStore.isEmpty,
            let cache = env["SIMIGO_CACHE_ROOT"], !cache.isEmpty,
            home.hasPrefix("/"), graphStore.hasPrefix("/"), cache.hasPrefix("/")
        else {
            throw XCTSkip(
                "isolated roots not injected: run through tools/make_isolated_xctestrun.py")
        }
        let root = URL(
            fileURLWithPath: (home as NSString).standardizingPath, isDirectory: true)
        XCTAssertTrue(
            ManagedPaths.databaseURL.path.hasPrefix(root.path),
            "authoritative store resolves outside the isolation root")
        return root
    }

    // MARK: - HTTP

    private func request(
        body: [String: Any],
        headers: [String: String],
        timeout: TimeInterval = 900
    ) -> URLRequest {
        var request = URLRequest(
            url: URL(string: "http://127.0.0.1:\(port)/v1/responses")!,
            timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.httpBody =
            (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
        return request
    }

    private func send(
        body: [String: Any], headers: [String: String], timeout: TimeInterval = 900
    ) async throws -> (status: Int, data: Data, headers: [AnyHashable: Any], elapsedMs: Int) {
        let started = Date()
        let (data, response) = try await URLSession.shared.data(
            for: request(body: body, headers: headers, timeout: timeout))
        let http = response as? HTTPURLResponse
        return (
            http?.statusCode ?? -1, data, http?.allHeaderFields ?? [:],
            Int(Date().timeIntervalSince(started) * 1000)
        )
    }

    /// Plain-HTTP streaming reader used only for the cancel case: it must close
    /// the connection mid-prefill exactly like a client whose own timeout fired.
    private final class StreamHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        private var _status: Int?
        private var _lines: [String] = []
        private var _finished = false

        func start(_ request: URLRequest) {
            task = Task { [self] in
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    lock.withLock {
                        _status = (response as? HTTPURLResponse)?.statusCode
                    }
                    for try await line in bytes.lines {
                        lock.withLock { _lines.append(line) }
                    }
                } catch {
                    // The disconnect is the point of this handle.
                }
                lock.withLock { _finished = true }
            }
        }

        var status: Int? { lock.withLock { _status } }
        var sse: String { lock.withLock { _lines.joined(separator: "\n") } }
        var finished: Bool { lock.withLock { _finished } }
        func cancel() { task?.cancel() }
    }

    // MARK: - Structured readings (2026-11-06)
    //
    // Verdicts and engine truth both read product state: `RequestBudgetController.verdicts(after:)`
    // is the verdict's own typed record; `runtime.observation.snapshot()` is the engine-endorsed
    // per-turn truth. `native_mlx_trace.log` is post-hoc audit only, not judgement — if a log
    // change or de-noising could void it, a side effect is being treated as state.

    private func verdictCursor() -> UInt64 {
        RequestBudgetController.shared.verdictCursor
    }

    /// First verdict after the cursor (registered before the response closes; brief tolerance).
    private func verdict(
        since cursor: UInt64, timeout: TimeInterval = 5
    ) -> RequestBudgetController.VerdictRecord? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let hit = RequestBudgetController.shared.verdicts(after: cursor).first {
                return hit
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        return RequestBudgetController.shared.verdicts(after: cursor).first
    }

    private func gateReading(_ record: RequestBudgetController.VerdictRecord?) -> GateReading {
        var reading = GateReading()
        guard let record else { return reading }
        let verdict = record.verdict
        reading.kind = verdict.kind.wireName
        reading.gate = verdict.gateWasActive ? "active" : "inactive"
        reading.bucket = verdict.bucket
        reading.promptTokens = verdict.promptTokens
        reading.renderedTokens = record.fullTokens
        reading.deltaTokens = record.deltaTokens
        reading.estMs = verdict.estimatedPrefillMs
        reading.samples = verdict.samples
        reading.rate = verdict.rateTokPerSecond
        reading.cached = verdict.cached
        reading.priorProcessed = verdict.priorProcessed
        reading.priorTotal = verdict.priorTotal
        reading.priorElapsedMs = verdict.priorElapsedMs
        return reading
    }

    /// The previous turn's engine-reported promptTokens / promptTime (the same per-turn truth).
    private func engineReading() -> (tokens: Int?, seconds: Double?) {
        guard let snapshot = runtime?.observation.snapshot() else { return (nil, nil) }
        return (
            snapshot["prompt_tokens_engine_reported"] as? Int,
            snapshot["prompt_seconds_engine_reported"] as? Double
        )
    }

    /// Event counts (cancel turns not committed etc.), read from observation, not trace text.
    private func eventCount(_ name: String) -> Int {
        guard let snapshot = runtime?.observation.snapshot(),
            let events = snapshot["events"] as? [String: Any]
        else { return 0 }
        return events[name] as? Int ?? 0
    }

    /// The engine really began prefilling: the observation surface recorded this turn's prefill.
    private func prefillObserved() -> Bool {
        guard let snapshot = runtime?.observation.snapshot() else { return false }
        return snapshot["prefill_tokens_observed"] as? Int != nil
    }

    // MARK: - Records

    private func record(_ entry: [String: Any]) {
        records.append(entry)
        flush()
    }

    private func flush() {
        let url = ManagedPaths.logs.appendingPathComponent("w4-budget-calibration.json")
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "model": modelPath,
            "port": port,
            "recorded_at": ISO8601DateFormatter().string(from: Date()),
            "runs": records,
        ]
        guard
            let data = try? JSONSerialization.data(
                withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        else { return }
        try? data.write(to: url, options: .atomic)
        print("[W4-CAL] recorded \(url.path) runs=\(records.count)")
    }

    // MARK: - The calibration

    func testColdPrefillTiersAndGateDecisions() async throws {
        guard ProcessInfo.processInfo.environment["W4_BUDGET_CALIBRATION"] == "1" else {
            throw XCTSkip("§6 calibration: set W4_BUDGET_CALIBRATION=1 in the isolated run")
        }
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw XCTSkip("local Qwen3-Coder not present: \(modelPath)")
        }
        let root = try requireIsolatedRoots()
        XCTAssertEqual(
            RuntimeTuning.requestBudgetMs, 60_000,
            "owner Q1: the default product budget is 60 s and on by default")
        XCTAssertFalse(
            RuntimeTuning.prefixPoolEnabled,
            "default product state: prefix pool off, so the gate is not declared inactive")
        XCTAssertFalse(
            RuntimeTuning.branchCheckpointsEnabled,
            "default product state: branch checkpoints off")

        RequestBudgetController.shared.resetForTesting()
        try? FileManager.default.removeItem(at: RequestBudgetController.calibrationURL)
        print("[W4-CAL] isolation=\(root.path)")
        print("[W4-CAL] budget_ms=\(RuntimeTuning.requestBudgetMs) calibration=\(RequestBudgetController.calibrationURL.path)")

        let runtime = NativeMLX(
            info: ModelInfo(path: modelPath, kind: .mlx), config: ModelConfig())
        self.runtime = runtime
        try await runtime.start(ModelInfo(path: modelPath, kind: .mlx), port: port)
        defer { Task { await runtime.stop() } }
        print("[W4-CAL] runtime started port=\(port)")

        // MARK: Phase A — real cold prefills at 8K / 24K / 40K, 3 each.
        // A 600 s header budget keeps the gate from refusing the measurement
        // rounds; it is a per-request override, not a disabled gate.
        let tiers: [(name: String, tokens: Int)] = [
            ("8k", 8_000), ("24k", 24_000), ("40k", 40_000),
        ]
        for tier in tiers {
            for index in 0..<3 {
                let session = "w4-cal-\(tier.name)-\(index)-\(UUID().uuidString)"
                let text = prompt(tokens: tier.tokens, tag: "W4-\(tier.name.uppercased())")
                let body: [String: Any] = [
                    "model": "w4-budget-calibration",
                    "input": text,
                    "session_id": session,
                    "stream": false,
                    "temperature": 0,
                    "disable_thinking": true,
                    "max_completion_tokens": 8,
                ]
                let mark = verdictCursor()
                let outcome = try await send(
                    body: body, headers: ["X-Simigo-Deadline-Ms": "600000"])
                let gate = gateReading(verdict(since: mark))
                let engine = engineReading()
                var entry: [String: Any] = [
                    "phase": "measure",
                    "tier": tier.name,
                    "index": index,
                    "requested_tokens": tier.tokens,
                    "session": session,
                    "status": outcome.status,
                    "elapsed_ms": outcome.elapsedMs,
                    "verdict": gate.kind ?? "missing",
                    "bucket": gate.bucket ?? "missing",
                    "rendered_tokens": gate.renderedTokens ?? -1,
                    "prompt_tokens": gate.promptTokens ?? -1,
                    "samples": gate.samples ?? -1,
                    "engine_prompt_tokens": engine.tokens ?? -1,
                    "engine_prompt_seconds": engine.seconds ?? -1,
                ]
                if let engineTokens = engine.tokens, let engineSeconds = engine.seconds,
                    engineTokens > 0, engineSeconds > 0
                {
                    entry["tok_per_second"] = Double(engineTokens) / engineSeconds
                }
                record(entry)
                XCTAssertEqual(
                    outcome.status, 200,
                    "measurement round must be admitted: \(tier.name)#\(index) "
                        + String(String(decoding: outcome.data, as: UTF8.self).prefix(400)))
                XCTAssertEqual(gate.bucket, "cold", "every measurement session is new")
            }
        }

        // MARK: Phase B/C — retired with the W4 route (ADR 2026-10-30).
        // The invariant below measured refusals: 40K must be a 503, repeats
        // must be cached refusals, the post-cancel retry must be refused.
        // None of that describes the product any more — enforcement is off and
        // a client disconnect now detaches instead of cancelling. The code is
        // kept verbatim as the historical instrument and runs only against a
        // binary that still enforces, under an explicit opt-in.
        guard ProcessInfo.processInfo.environment["W4_MEASURE_ENFORCEMENT"] == "1" else {
            record([
                "phase": "gate-retired",
                "note": "W4 gate removed by owner 2026-12-01; phases B/C cannot run",
                "admission_enforcement": false,
            ])
            flush()
            print("[W4-CAL] phases B/C retired (gate removed)")
            return
        }

        // MARK: Phase B — the same model, default 60 s budget, no header.
        // 40K must be refused from the measured samples; the refusal is what
        // stops the #121 loop from paying the prefill again.
        let rejectedPayload = [
            "model": "w4-budget-calibration",
            "input": prompt(tokens: 40_000, tag: "W4-B-40K-UNIQUE"),
            "session_id": "w4-gate-40k-\(UUID().uuidString)",
            "stream": false,
            "temperature": 0,
            "disable_thinking": true,
            "max_completion_tokens": 8,
        ] as [String: Any]
        var rejectionMark = verdictCursor()
        let firstReject = try await send(body: rejectedPayload, headers: [:])
        let firstGate = gateReading(verdict(since: rejectionMark))
        record([
            "phase": "gate",
            "tier": "40k",
            "index": 0,
            "status": firstReject.status,
            "elapsed_ms": firstReject.elapsedMs,
            "verdict": firstGate.kind ?? "missing",
            "est_ms": firstGate.estMs ?? -1,
            "samples": firstGate.samples ?? -1,
            "cached": firstGate.cached,
            "retry_after": firstReject.headers["Retry-After"] as? String ?? "absent",
            "retry_policy": firstReject.headers["X-Simigo-Retry-Policy"] as? String ?? "absent",
        ])
        XCTAssertEqual(firstReject.status, 503, "a 40K cold prefill cannot fit 45 s")
        XCTAssertEqual(firstGate.kind, "reject_estimated")
        XCTAssertNil(
            firstReject.headers["Retry-After"],
            "owner Q3: the refusal never invites a timed retry")

        // A retrying client repeats the identical payload. Record what the
        // server does and how long each attempt takes — never assume the
        // client stopped because the status was 503.
        for index in 1...3 {
            rejectionMark = verdictCursor()
            let repeatOutcome = try await send(body: rejectedPayload, headers: [:])
            let repeatGate = gateReading(verdict(since: rejectionMark))
            record([
                "phase": "gate-replay",
                "tier": "40k",
                "index": index,
                "status": repeatOutcome.status,
                "elapsed_ms": repeatOutcome.elapsedMs,
                "verdict": repeatGate.kind ?? "missing",
                "cached": repeatGate.cached,
                "samples": repeatGate.samples ?? -1,
            ])
            XCTAssertEqual(repeatOutcome.status, 503)
            XCTAssertEqual(repeatGate.kind, "reject_estimated")
            XCTAssertTrue(
                repeatGate.cached,
                "the repeated refusal is served from the 10 min TTL cache")
            XCTAssertLessThan(
                repeatOutcome.elapsedMs, 60_000,
                "a repeated refusal must not spend the budget again")
        }

        // 8K is the positive control inside the same budget: the gate must
        // admit it and the turn must complete normally.
        let mark = verdictCursor()
        let smallTier = try await send(
            body: [
                "model": "w4-budget-calibration",
                "input": prompt(tokens: 8_000, tag: "W4-B-8K-UNIQUE"),
                "session_id": "w4-gate-8k-\(UUID().uuidString)",
                "stream": false,
                "temperature": 0,
                "disable_thinking": true,
                "max_completion_tokens": 8,
            ],
            headers: [:])
        let smallGate = gateReading(verdict(since: mark))
        let smallEngine = engineReading()
        record([
            "phase": "gate-admit",
            "tier": "8k",
            "status": smallTier.status,
            "elapsed_ms": smallTier.elapsedMs,
            "verdict": smallGate.kind ?? "missing",
            "est_ms": smallGate.estMs ?? -1,
            "samples": smallGate.samples ?? -1,
            "engine_prompt_tokens": smallEngine.tokens ?? -1,
            "engine_prompt_seconds": smallEngine.seconds ?? -1,
        ])
        XCTAssertEqual(
            smallTier.status, 200,
            "8K inside the 45 s prefill budget must still run: "
                + String(String(decoding: smallTier.data, as: UTF8.self).prefix(400)))
        XCTAssertEqual(smallGate.kind, "admit_within_budget")

        // MARK: Phase C — the R4 gap and the #121 shape.
        // Dropping the samples models a first-run install: no matched rate,
        // no calibration record, no observation. The gate must say so and
        // admit — never counterfeit a refusal — and that admitted turn is
        // where the client timeout turns into a cancellation.
        RequestBudgetController.shared.resetForTesting()
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: RequestBudgetController.calibrationURL.path),
            "the calibration record is removed for the cold-start phase")
        let cancelPayload = [
            "model": "w4-budget-calibration",
            "input": prompt(tokens: 40_000, tag: "W4-C-CANCEL-UNIQUE"),
            "session_id": "w4-cancel-\(UUID().uuidString)",
            "stream": true,
            "temperature": 0,
            "max_completion_tokens": 8,
        ] as [String: Any]
        let cancelMark = verdictCursor()
        let stream = StreamHandle()
        stream.start(request(body: cancelPayload, headers: [:]))
        let started = await CancelPathWait.until(timeout: 300) { stream.status != nil }
        XCTAssertTrue(started, "the streaming attempt never produced a status")
        XCTAssertEqual(stream.status, 200, "no samples yet: the first attempt is admitted")
        let prefilling = await CancelPathWait.until(timeout: 300) { [self] in
            prefillObserved()
        }
        XCTAssertTrue(
            prefilling,
            "no real prefill started: prefill_tokens_observed is still empty")
        let admittedGate = gateReading(verdict(since: cancelMark))
        XCTAssertEqual(
            admittedGate.kind, "insufficient_samples",
            "with no samples the first 40K attempt is an honest gate-inactive pass")
        stream.cancel()
        let skipped = await CancelPathWait.until(timeout: 300) { [self] in
            eventCount("cancel_commit_skip") > 0
        }
        XCTAssertTrue(
            skipped, "the engine never observed the cancellation")

        // The client retries the identical payload immediately (observed
        // #121 shape: ~0.2 s after the cancel).
        let retryMark = verdictCursor()
        let retry = try await send(body: cancelPayload, headers: [:], timeout: 120)
        let retryGate = gateReading(verdict(since: retryMark))
        record([
            "phase": "prior-attempt-retry",
            "status": retry.status,
            "elapsed_ms": retry.elapsedMs,
            "verdict": retryGate.kind ?? "missing",
            "est_ms": retryGate.estMs ?? -1,
            "prior_processed": retryGate.priorProcessed ?? -1,
            "prior_total": retryGate.priorTotal ?? -1,
            "prior_elapsed_ms": retryGate.priorElapsedMs ?? -1,
            "cancel_commit_skip": eventCount("cancel_commit_skip"),
        ])
        XCTAssertEqual(
            retry.status, 503,
            "the retry of a payload whose prefill already exceeded the budget must be refused")
        XCTAssertEqual(
            retryGate.kind, "reject_prior_attempt",
            "the refusal is grounded in the measured progress of the cancelled attempt")
        XCTAssertNotNil(
            retryGate.priorProcessed,
            "the refusal carries processed/total/elapsed of the prior attempt")
        XCTAssertLessThan(
            retry.elapsedMs, 30_000,
            "the retry must not start another cold prefill")

        // A4 inside the same no-sample state: a short prompt still completes.
        // The gate records that it was inactive instead of pretending to have
        // screened this turn.
        let markAfter = verdictCursor()
        let small = try await send(
            body: [
                "model": "w4-budget-calibration",
                "input": "Reply with the single word: OK",
                "session_id": "w4-small-\(UUID().uuidString)",
                "stream": false,
                "temperature": 0,
                "max_completion_tokens": 8,
            ],
            headers: [:])
        let smallGateAfter = gateReading(verdict(since: markAfter))
        record([
            "phase": "gate-insufficient",
            "status": small.status,
            "elapsed_ms": small.elapsedMs,
            "verdict": smallGateAfter.kind ?? "missing",
            "samples": smallGateAfter.samples ?? -1,
        ])
        XCTAssertEqual(small.status, 200)
        XCTAssertEqual(
            smallGateAfter.kind, "insufficient_samples",
            "with no samples the gate reports gate-inactive; it never invents a refusal")

        flush()
        print("[W4-CAL] done records=\(records.count)")
    }
}
