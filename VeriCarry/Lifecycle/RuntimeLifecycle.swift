import Foundation
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// VeriCarry v4.5 Lifecycle Control Plane
/// RuntimeState + legal transition table + single terminal exit; nothing else owns termination.
/// Passive ledger only: it never touches Physical KV / Gate / Scheduler / Tool Protocol.
/// All trace output goes through RuntimeTraceLogger (native_mlx_trace.log).

public enum RuntimeState: String, Sendable, CaseIterable {
    case created = "CREATED"
    case queued = "QUEUED"
    case running = "RUNNING"
    case streaming = "STREAMING"
    case completing = "COMPLETING"
    case completed = "COMPLETED"
    case cancelling = "CANCELLING"
    case draining = "DRAINING"
    case releasing = "RELEASING"
    case released = "RELEASED"

    public var isTerminal: Bool {
        self == .released
    }
}

public struct RuntimeTransitionRule {
    /// Legal transition table. Any edge not listed here is INVALID.
    /// RUNNING→COMPLETING and CREATED→COMPLETING are required: non-streaming and SSE
    /// direct-dispatch requests close without passing STREAMING, QUEUED or RUNNING, so
    /// rejecting these edges fires FORCE_RELEASED on every normal completion.
    /// CREATED→RUNNING is required because a request holding the generation gate
    /// is factually RUNNING; trace from=CREATED to=RUNNING marks the absent QUEUED
    /// entry, not a state error.
    /// QUEUED→COMPLETING covers completion without an engine slot: IS reuse
    /// (model_calls=0), skipped settlement of a tool-call round, `max_tokens` direct
    /// close. These never acquire the engine, so their factual state stays QUEUED;
    /// without the edge every reused answer fires FORCE_RELEASED and dilutes the
    /// table-rejected signal into noise.
    /// This edge must not mask a real engine run that never set RUNNING; the inference
    /// layer sets RUNNING after acquiring the gate (NativeMLX, ManagedGGUFRuntime).
    public nonisolated static func isValid(
        from: RuntimeState,
        to: RuntimeState
    ) -> Bool {
        if to == .cancelling {
            // Any state except the terminal RELEASED can enter the cancel pipeline
            return from != .released
        }

        switch (from, to) {
        case (.created, .queued),
             (.created, .running),
             (.created, .completing),
             (.queued, .completing),
             (.queued, .running),
             (.running, .streaming),
             (.running, .completing),
             (.streaming, .completing),
             (.completing, .completed),
             (.completed, .releasing),
             (.cancelling, .draining),
             (.draining, .releasing),
             (.releasing, .released):
            return true
        default:
            return false
        }
    }
}

/// Collapses a rejection storm into one head record plus one aggregated tail line.
///
/// A client with broken compression emits over-limit requests at sub-second intervals:
/// hundreds per minute, each adding log lines that drown out the few real generations.
/// The run is one event repeated, so the first request is recorded in full and member
/// requests have their REJECT and LC closing lines suppressed. arrive and
/// QUEUED→RUNNING are emitted before the decision and stay: the salvo rhythm is the
/// client-behaviour evidence anchor and execution_bench depends on to=RUNNING.
/// Storm end (same-key request passing the gate, or window timeout) flushes one
/// aggregated tail line. Exception events (off-table transitions, FORCE_RELEASED,
/// INVALID_*, *_UNKNOWN) are not on the suppression allowlist and never suppressed.
public final class RejectBurstTracker: @unchecked Sendable {

    public static let shared = RejectBurstTracker()

    /// Window: rejections less than 10s apart belong to one storm; salvo spacing is
    /// ~370ms while normal user turns are far wider, so distinct turns never merge.
    private static let burstWindow: TimeInterval = 10

    private struct Burst {
        var count = 0
        var firstAt = Date()
        var lastAt = Date()
        var demandMin = Int.max
        var demandMax = 0
    }

    private let lock = NSLock()
    private var bursts: [String: Burst] = [:]
    private var quietKeysByRequest: [String: String] = [:]
    private var flushTasks: [String: Task<Void, Never>] = [:]

    private init() {}

    /// Called at the REJECT decision. true means this request is a storm member and its
    /// REJECT and LC closing lines belong to the suppression hook; false means it is the
    /// head, and the caller records the full line set as usual.
    public func noteReject(
        key: String,
        requestID: String,
        demand: Int
    ) -> Bool {
        let now = Date()
        let member: Bool
        lock.lock()
        if var burst = bursts[key] {
            burst.count += 1
            burst.lastAt = now
            burst.demandMin = min(burst.demandMin, demand)
            burst.demandMax = max(burst.demandMax, demand)
            bursts[key] = burst
            quietKeysByRequest[requestID] = key
            member = true
        } else {
            bursts[key] = Burst(
                count: 1,
                firstAt: now,
                lastAt: now,
                demandMin: demand,
                demandMax: demand
            )
            member = false
        }
        lock.unlock()

        armFlush(key: key)
        return member
    }

    /// Called when a same-key request passes the gate: flushes the aggregated tail now.
    public func noteAdmitted(key: String) {
        flush(key: key)
    }

    /// LC trace suppression query: whether this request is a member of an active storm.
    public func isQuiet(requestID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return quietKeysByRequest[requestID] != nil
    }

    private func armFlush(key: String) {
        lock.lock()
        flushTasks[key]?.cancel()
        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.burstWindow * 1_000_000_000))
            self?.flush(key: key)
        }
        flushTasks[key] = task
        lock.unlock()
    }

    private func flush(key: String) {
        lock.lock()
        guard let burst = bursts[key] else {
            lock.unlock()
            return
        }
        bursts[key] = nil
        flushTasks[key]?.cancel()
        flushTasks[key] = nil
        quietKeysByRequest = quietKeysByRequest.filter { $0.value != key }
        lock.unlock()

        guard burst.count > 1 else { return }
        RuntimeTraceLogger.shared.trace(
            "[CONTEXT SAFETY REJECT] burstSuppressed key=\(key)" +
            " count=\(burst.count) suppressed=\(burst.count - 1)" +
            " spanMs=\(Int(burst.lastAt.timeIntervalSince(burst.firstAt) * 1000))" +
            " demand=\(burst.demandMin)..\(burst.demandMax)" +
            " action=require_L1_compaction"
        )
    }
}

private struct RequestIdentity: Sendable {
    let agentID: String?
    let sessionID: String?

    nonisolated init(agentID: String?, sessionID: String?) {
        self.agentID = agentID
        self.sessionID = sessionID
    }
}

/// Lifecycle aggregate snapshot: the runtime facts callers read instead of log text.
///
/// State is a runtime fact: any decision that needs "is a request in flight now" or
/// "which pipeline handled this cancellation" reads this snapshot, so callers (tests,
/// external tools) never parse the text of `native_mlx_trace.log`. The log serves
/// post-hoc evidence only, never judgement.
public struct LifecycleSnapshot: Sendable, Equatable {
    /// Requests currently registered per state; RELEASED is evicted past the cap.
    public let byState: [String: Int]
    /// Cumulative transition counts keyed `queued→running`; fallbacks keyed `forced`.
    public let transitions: [String: Int]
    /// Total requests registered by this process.
    public let registered: Int

    /// Queued or running, not yet closed — the sole test for generation in flight.
    public var inFlight: Int {
        (byState[RuntimeState.queued.rawValue] ?? 0)
            + (byState[RuntimeState.running.rawValue] ?? 0)
    }
}

public actor RuntimeLifecycleCoordinator {
    public static let shared = RuntimeLifecycleCoordinator()

    private var states: [String: RuntimeState] = [:]
    private var identities: [String: RequestIdentity] = [:]
    /// Per-request transition path, written once at `finish` and read in-process.
    /// Lives and dies with `states`: both are evicted together on RELEASED.
    private var paths: [String: [String]] = [:]
    private var transitionCounts: [String: Int] = [:]
    private var forcedCount = 0
    private var registeredCount = 0

    public init() {}

    /// Registers the request identity; must complete before the first transition.
    public func register(
        requestID: String,
        agentID: String? = nil,
        sessionID: String? = nil
    ) {
        guard states[requestID] == nil else {
            trace(requestID, event: "REGISTER_DUPLICATE")
            return
        }

        states[requestID] = .created
        identities[requestID] = RequestIdentity(
            agentID: agentID,
            sessionID: sessionID
        )
        registeredCount += 1
        trace(requestID, event: "REGISTER", to: RuntimeState.created.rawValue)
        publishSnapshot()
    }

    /// State-machine-checked transition: off-table transitions are INVALID and traced.
    @discardableResult
    public func transition(
        requestID: String,
        to target: RuntimeState
    ) throws -> RuntimeState {
        guard let current = states[requestID] else {
            trace(requestID, event: "TRANSITION_UNKNOWN", to: target.rawValue)
            throw RuntError.generationFailed(
                "Lifecycle: unknown request identity \(requestID), cannot transition to \(target.rawValue)"
            )
        }

        guard RuntimeTransitionRule.isValid(from: current, to: target) else {
            trace(requestID, event: "INVALID_TRANSITION", from: current.rawValue, to: target.rawValue)
            throw RuntError.generationFailed(
                "Invalid lifecycle transition from \(current.rawValue) to \(target.rawValue) for request \(requestID)"
            )
        }

        states[requestID] = target
        paths[requestID, default: [current.rawValue]].append(target.rawValue)
        bump("\(current.rawValue)→\(target.rawValue)")
        trace(requestID, event: "STATE_TRANSITION", from: current.rawValue, to: target.rawValue)
        publishSnapshot()
        return target
    }

    /// Single termination entry: completion, cancel, error, disconnect all funnel here.
    /// Success → COMPLETING→COMPLETED→RELEASING→RELEASED; failure/cancel →
    /// CANCELLING→DRAINING→RELEASING→RELEASED. Repeated finish/release must not crash.
    public func finish(
        requestID: String,
        success: Bool,
        reason: String
    ) {
        guard let current = states[requestID] else {
            trace(requestID, event: "FINISH_UNKNOWN", reason: reason)
            return
        }

        guard current != .released else {
            trace(requestID, event: "FINISH_DUPLICATE", reason: reason)
            return
        }

        let path: [RuntimeState] = success
            ? (current == .completed
               ? [.releasing, .released]
               : [.completing, .completed, .releasing, .released])
            : [.cancelling, .draining, .releasing, .released]

        // The tail is logged in one shot: the transition table already guarantees
        // per-hop correctness, so hops carry no independent signal. A single RELEASED
        // line with `path=`; rejected off-table transitions still warn separately.
        var hops: [String] = [current.rawValue]
        for step in path {
            let from = states[requestID] ?? .released
            if !RuntimeTransitionRule.isValid(from: from, to: step) {
                // A table rejection must not wedge; live Runtime converges to RELEASED.
                forcedCount += 1
                trace(requestID, event: "FORCE_RELEASED", from: from.rawValue, reason: "unexpected table rejection")
            }
            states[requestID] = step
            hops.append(step.rawValue)
            bump("\(from.rawValue)→\(step.rawValue)")
        }
        paths[requestID] = hops
        trace(requestID, event: "RELEASED", reason: reason, path: hops.joined(separator: "→"))

        evictReleasedIfNeeded()
        publishSnapshot()
    }

    /// Observation point: the NativeMLX task reports when it actually finishes.
    /// Arriving after RELEASED ⇒ release preceded task teardown (cancel); traced.
    public func noteRequestTaskEnded(requestID: String) {
        guard let current = states[requestID] else {
            trace(requestID, event: "TASK_ENDED_UNKNOWN")
            return
        }

        if current == .released {
            trace(requestID, event: "INVARIANT_TASK_ENDED_AFTER_RELEASE")
        } else {
            trace(requestID, event: "TASK_ENDED", to: current.rawValue)
        }
    }

    public func state(of requestID: String) -> RuntimeState? {
        states[requestID]
    }

    /// Transition path walked by this request, start included; readable until eviction.
    public func path(of requestID: String) -> [String] {
        paths[requestID] ?? []
    }

    /// In-process aggregate snapshot: sole source for in-flight state and cancel path.
    public func snapshot() -> LifecycleSnapshot {
        var byState: [String: Int] = [:]
        for state in states.values {
            byState[state.rawValue, default: 0] += 1
        }
        var transitions = transitionCounts
        if forcedCount > 0 { transitions["forced"] = forcedCount }
        return LifecycleSnapshot(
            byState: byState,
            transitions: transitions,
            registered: registeredCount
        )
    }

    private func bump(_ key: String) {
        transitionCounts[key, default: 0] += 1
    }

    /// Structured state export: cross-process consumers read JSON, never trace text.
    private func publishSnapshot() {
        RuntimeStateReporter.shared.report(snapshot())
    }

    /// Bounds growth: RELEASED entries are audit-only and evicted past the cap.
    private func evictReleasedIfNeeded() {
        guard states.count > 512 else { return }

        for (id, state) in states where state == .released {
            states.removeValue(forKey: id)
            identities.removeValue(forKey: id)
            paths.removeValue(forKey: id)
        }
    }

    private func trace(
        _ requestID: String,
        event: String,
        from: String? = nil,
        to: String? = nil,
        reason: String? = nil,
        path: String? = nil
    ) {
        // Storm members: REJECT lives in the head entry and burstSuppressed tail;
        // member teardown lines are suppressed. Teardown is a single RELEASED line, so
        // this is the only suppression point. Off-table, FORCE_RELEASED, INVALID_* and
        // *_UNKNOWN events do not match and are never suppressed.
        if event == "RELEASED" {
            if RejectBurstTracker.shared.isQuiet(requestID: requestID) {
                return
            }
        }

        // Normal path keeps only two anchors: QUEUED→RUNNING (the in-flight marker;
        // execution_bench preflight and in-flight detection match on " to=RUNNING")
        // and RELEASED (reason + path). Suppressed: REGISTER, CREATED→QUEUED,
        // RUNNING→COMPLETING, CREATED→COMPLETING, and each teardown hop; their
        // signatures still surface on regression — a dropped QUEUED shows up as
        // from=CREATED to=RUNNING. Off-table, cancel, FORCE_RELEASED never suppressed.
        if event == "REGISTER" {
            return
        }
        if event == "STATE_TRANSITION",
           from == "COMPLETING", to == "COMPLETED" {
            return
        }
        if event == "STATE_TRANSITION",
           from == "COMPLETED", to == "RELEASING" {
            return
        }
        if event == "STATE_TRANSITION",
           from == "RELEASING", to == "RELEASED" {
            return
        }
        if event == "STATE_TRANSITION",
           from == "CREATED", to == "QUEUED" {
            return
        }
        if event == "STATE_TRANSITION",
           from == "CREATED", to == "COMPLETING" {
            return
        }
        if event == "STATE_TRANSITION",
           from == "RUNNING", to == "COMPLETING" {
            return
        }

        let identity = identities[requestID]

        var parts = ["[LC]", event, "r=\(Self.shortID(requestID))"]
        if let session = identity?.sessionID {
            parts.append("s=\(Self.shortID(session))")
        }
        if let from {
            parts.append("from=\(from)")
        }
        if let to {
            parts.append("to=\(to)")
        }
        if let reason {
            parts.append("reason=\(reason)")
        }
        if let path {
            parts.append("path=\(path)")
        }

        // Intermediate hops are implied by the final state; keep QUEUED→RUNNING,
        // every RELEASED (with its reason/path) and all failures at the default
        // level, and push the bookkeeping hops to the verbose tier.
        let line = parts.joined(separator: " ")
        if event == "STATE_TRANSITION",
           let to, ["COMPLETING", "COMPLETED", "RELEASING"].contains(to) {
            RuntimeTraceLogger.shared.traceVerbose(line)
        } else {
            RuntimeTraceLogger.shared.trace(line)
        }
    }

    /// Short id has one source of truth (`RuntimeTraceLogger.short`): widening it
    /// there keeps the trace side and this side in agreement.
    private static func shortID(_ id: String) -> String {
        RuntimeTraceLogger.short(id)
    }

    /// Startup self-check: runs in Release too, so it must not rely on `assert`.
    public static func demoSelfCheck() {
        Task {
            let coordinator = RuntimeLifecycleCoordinator()
            var failures: [String] = []

            func check(_ condition: Bool, _ name: String) {
                if !condition {
                    failures.append(name)
                }
            }

            // 1. Normal completion reaches RELEASED
            await coordinator.register(requestID: "selfcheck-ok")
            var happyOK = true
            for step: RuntimeState in [.queued, .running, .completing, .completed, .releasing, .released] {
                let result = try? await coordinator.transition(requestID: "selfcheck-ok", to: step)
                if result == nil {
                    happyOK = false
                }
            }
            check(happyOK, "happy path")

            // 2. Cancel converges to RELEASED; repeat finish is idempotent, no trap
            await coordinator.register(requestID: "selfcheck-cancel")
            await coordinator.finish(requestID: "selfcheck-cancel", success: false, reason: "selfcheck-cancel")
            await coordinator.finish(requestID: "selfcheck-cancel", success: false, reason: "selfcheck-duplicate")
            check(await coordinator.state(of: "selfcheck-cancel") == .released, "cancel converges + idempotent")

            // 3. Invariant 6: RELEASED is terminal; later transitions are rejected
            let terminal = (try? await coordinator.transition(requestID: "selfcheck-ok", to: .running)) == nil
            check(terminal, "RELEASED is terminal")

            // 4. Transitions from an unknown identity are rejected (single identity)
            let unknown = (try? await coordinator.transition(requestID: "selfcheck-missing", to: .queued)) == nil
            check(unknown, "unknown identity rejected")

            RuntimeTraceLogger.shared.trace(
                failures.isEmpty
                    ? "[LIFECYCLE] self-check passed (4/4)"
                    : "[LIFECYCLE] self-check FAILED: \(failures.joined(separator: ", "))"
            )
        }
    }
}
