import CryptoKit
import Foundation

/// Minimal runtime limits that delegate memory governance to MLX.
nonisolated enum RuntimeTuning {
    static let gibibyte = 1024 * 1024 * 1024

    /// MLX overall allocation limit.
    static let mlxMemoryLimitBytes = 22 * gibibyte

    /// MLX recyclable buffer cache limit.
    ///
    /// Cache is a bet that the next allocation has the same shape; across turns
    /// allocation sizes keep changing, so the bet rarely pays off, while up to 4 GiB
    /// of held live pages pushes weights into swap. 1 GiB holds one
    /// prefillStep=2048 intermediate buffer without starving the machine.
    static let mlxCacheLimitBytes = 1 * gibibyte

    /// Idle release threshold: when process footprint after a turn exceeds 3/5 of
    /// physical memory, return MLX cache and malloc free pages to the system; below
    /// it nothing is released, since a clear makes the next turn re-pay buffer
    /// allocation and only pays off when the machine is actually tight. On a 32 GB
    /// machine 3/5 = 19.3 GB, which a 20.6 GB model always crosses; on 64 GB never.
    static let idleReleaseFootprintBytes =
        ProcessInfo.processInfo.physicalMemory / 5 * 3

    /// Gate for turn-end release (research only).
    ///
    /// Default is no release, to keep KV reuse: releasing frees MLX cache but leaves
    /// process footprint unchanged, so it buys no headroom and costs the next turn
    /// a full re-allocation.
    /// Research arm: file `~/.simigo/turn_end_release`, read at every turn end.
    /// `1` forces release, `auto` selects on the footprint criterion, `0` or absent
    /// means no release.
    static func turnEndReleaseMode() -> String {
        let url = URL(
            fileURLWithPath: NSString(string: "~/.simigo/turn_end_release")
                .expandingTildeInPath)
        if let s = try? String(contentsOf: url, encoding: .utf8) {
            let v = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if v == "0" { return "off" }
            if v == "1" { return "force" }
            if v == "auto" { return "auto" }
        }
        if let v = ProcessInfo.processInfo.environment["SIMIGO_TURN_END_RELEASE"] {
            if v == "1" { return "force" }
            if v == "auto" { return "auto" }
        }
        return "off"
    }

    /// Responses store is protocol state, not inference memory.
    static let responsesStoreMaxCount = 64
    static let responsesStoreTTLSeconds: TimeInterval = 1800

    /// Cap on requests in flight into the generation window (concurrency 1/2/4).
    /// The level limits only how many requests are in flight, not the model runtime's
    /// concurrency bound: generation stays under the `serializeGeneration` global
    /// single-flight, so level 1 matches it and 2/4 only let further requests finish
    /// IS, budget, and identity prep and queue instead of blocking at the HTTP layer.
    static let requestConcurrencyLevel: Int = {
        guard let raw = ProcessInfo.processInfo.environment["SIMIGO_CONCURRENCY_LEVEL"],
              let level = Int(raw),
              [1, 2, 4].contains(level) else { return 1 }
        return level
    }()

    /// Global serialization of generation.
    ///
    /// Dynamically compiled architectures (GatedDeltaNet/SparseMoeBlock/decode
    /// segments wrapped in compile()) deadlock under concurrent generation: tasks
    /// first-compiling their own kernels at once block each other on the mlx-swift
    /// evalLock / CompiledFunction.lock / mlx compile mutex chain, leaving every
    /// generation thread with zero output and hung; a single serial request is fine.
    ///
    /// When on, all generation serializes across sessions (constant gate key); on a
    /// local single-user setup the GPU is serial anyway, so the cost is negligible.
    static let serializeGeneration = true

    /// Session LRU: cap on managed ChatSession count; evict LRU, `clear()` frees KV.
    static let sessionLimit = 8

    /// Admission: total KV token budget for warm sessions — the cap on the sum of
    /// `processedTokenCount` over all live sessions, evicting by LRU (official
    /// `clear()`) under swap pressure. With 5+ warm sessions of 18-65k tokens, memory
    /// falls into the swap crawl zone (40-110 tok/s), where a 39613-token rebuild
    /// cannot beat the client's ~10.5 min timeout and rebuild × timeout loops with
    /// no progress. 3 sessions ≈88k tok is the calibrated starting point (the tail
    /// is already degraded); tune against `[MLX] admission`.
    static let warmTokenBudget = 100_000

    /// Explicit override of the live-session residency byte cap. Default nil ⇒
    /// `LiveSessionResidency.byteBudget` derives it from the model config.json
    /// geometry plus the two existing budgets (`sessionLimit`, `warmTokenBudget`),
    /// adding no new constant; set only to pin the ceiling to concrete bytes.
    static let liveSessionByteBudgetOverrideBytes: Int? =
        ProcessInfo.processInfo.environment["SIMIGO_LIVE_SESSION_MAX_BYTES"]
            .flatMap(Int.init)

    /// Cross-session content-addressed KV sharing (`SIMIGO17_PREFIX_POOL` gate): a
    /// new session consults the shared pool before a cold rebuild and, on a hit,
    /// pays only the delta. Default off: persisted KV must not be a precondition for
    /// product operation. `SIMIGO_PREFIX_POOL=1` enables it explicitly, only as a
    /// performance-comparison or research mode.
    static let prefixPoolEnabled =
        ProcessInfo.processInfo.environment["SIMIGO_PREFIX_POOL"] == "1"

    /// Prefix-pool token budget (the accounting unit for in-pool LRU eviction;
    /// `tokenCount` counts message-stream elements — 2 per message).
    static let prefixPoolTokenBudget = 200_000

    /// In-memory prefix pool: continuation carrier for a cancelled turn's
    /// engine-provable prefix boundary — the standalone cache from
    /// `ChatSession.interruptedPrefixBoundary()`, keyed by (model identity, KV
    /// fingerprint, token boundary hash), adopted before cold prefill.
    ///
    /// Default on: the in-memory representation dies with the process or model
    /// unload and never touches disk, so it cannot become an ES/IS recovery
    /// precondition — the core invariant that KV cache is discardable holds
    /// automatically in the memory domain; `SIMIGO_PREFIX_MEMORY_POOL=0` disables.
    static let prefixMemoryPoolEnabled =
        ProcessInfo.processInfo.environment["SIMIGO_PREFIX_MEMORY_POOL"] != "0"

    /// Memory-pool token budget; overflow evicts by LRU, costing time only on the next
    /// cold prefill; it never affects semantic correctness.
    static let prefixMemoryPoolTokenBudget = Int(
        ProcessInfo.processInfo.environment["SIMIGO_PREFIX_MEMORY_POOL_MAX_TOKENS"]
            .flatMap(Int.init) ?? 200_000)

    /// Memory-pool byte budget: entries count by snapshot actual `nbytes`, not token
    /// estimates; GDN state-to-KV-row ratio varies with geometry, so estimates lie.
    static let prefixMemoryPoolByteBudget = Int(
        ProcessInfo.processInfo.environment["SIMIGO_PREFIX_MEMORY_POOL_MAX_BYTES"]
            .flatMap(Int.init) ?? 8 * gibibyte)

    /// Digest-grounded rolling compaction (research arm).
    /// `SIMIGO_DIGEST_COMPACTION_KEEP=N` (N>0) keeps the latest N covered digests in
    /// full and compacts older ones into one bounded brief message, capping the
    /// rendered prefix. Render-layer only, model-agnostic: GDN models rebuild a
    /// smaller prefix via the existing message gate (engine unchanged); token-LCP
    /// reuse for trimmable models is separate. Effective only when
    /// `SIMIGO_DIGEST_PREFIX_SUBSTITUTION=1`.
    /// Default is per backend architecture: sparse (`maxTrimCount==0`) and cloud API
    /// backends default to 2 (render-layer prompt compression, independent of KV);
    /// trimmable (`maxTrimCount>0`) defaults to 0: compaction shortens the reusable
    /// prefix; undeclared defaults to 0 with render-layer accounting. Env value wins;
    /// the flag must switch per test case, so no `static let` first-access cache.
    static var digestCompactionKeepRecentOverride: Int? {
        ProcessInfo.processInfo.environment["SIMIGO_DIGEST_COMPACTION_KEEP"]
            .flatMap(Int.init)
    }

    /// Final keep resolution: env explicit → backend declaration (sparse/cloud=2,
    /// trimmable=0) → undeclared=0 with render-layer accounting.
    static func digestCompactionKeepRecent(declared: Int?) -> Int {
        digestCompactionKeepRecentOverride ?? declared ?? 0
    }

    /// Compaction brief character budget: an initial-index length cap, not a content
    /// shortening target. The brief decides whether to look deeper; details live in
    /// digest and raw text. Budget splits evenly across same-topic turn groups.
    static var digestCompactionBudgetChars: Int {
        Int(ProcessInfo.processInfo.environment["SIMIGO_DIGEST_COMPACTION_BUDGET_CHARS"]
            .flatMap(Int.init) ?? 4000)
    }

    /// Turn-count checkpoint. Default 0 disables turn-triggered rebuild; the correct
    /// rebuild point is the moment the agent side compacts context, not an interval
    /// derived from cold-fill rate.
    static var digestCompactionTriggerTurns: Int {
        Int(ProcessInfo.processInfo.environment["SIMIGO_DIGEST_COMPACTION_TRIGGER_TURNS"]
            .flatMap(Int.init) ?? 0)
    }

    /// Character checkpoint = cold-rebuild point. Default ~200K follows model
    /// capability: rebuild alongside the agent's own context compaction, not more
    /// frequently. Boundaries between checkpoints are fixed and the raw tail is
    /// append-only, so the prefix stays stable; jump again past the threshold.
    /// <=0 disables the character trigger.
    static var digestCompactionTriggerChars: Int {
        Int(ProcessInfo.processInfo.environment["SIMIGO_DIGEST_COMPACTION_TRIGGER_CHARS"]
            .flatMap(Int.init) ?? 200_000)
    }

    /// A fold trades client bytes for a digest header once per settled turn and
    /// pays a fixed consumption contract once per request. Substitution alone
    /// does not know whether that trade is a gain: a one-turn exchange renders
    /// `READY.` (6 bytes) as 496 (contract + digest), buying fewer tokens with
    /// more. When the whole render is not a net saving the client's own bytes
    /// stay. Default on; `SIMIGO_DIGEST_FOLD_PAY_GATE=0` restores the
    /// unconditional fold for shapes whose fixtures assert the substitution.
    static var digestFoldPayGateEnabled: Bool {
        ProcessInfo.processInfo.environment["SIMIGO_DIGEST_FOLD_PAY_GATE"] != "0"
    }

    /// Below the first checkpoint the client's raw tail is append-only, which is
    /// the one shape the engine's message-prefix gate can reuse. Folding there
    /// rewrites one settled element per turn and breaks that prefix — the same
    /// rewrite the checkpoint design exists to amortise. Off by default: arming
    /// it changes what a live session sends, so it must be read on a real engine
    /// first (`cacheHitTokens` across turns). `SIMIGO_DIGEST_HOLD_PRE_CHECKPOINT=1`
    /// arms the arm; the 2026-12-01 per-turn fold stays the product default.
    static var digestHoldPreCheckpointEnabled: Bool {
        ProcessInfo.processInfo.environment["SIMIGO_DIGEST_HOLD_PRE_CHECKPOINT"] == "1"
    }

    /// No-anchor baseline (no client-array history matches): the IS index keeps this
    /// many per-turn digest texts and folds the rest into the brief. Independent
    /// of checkpoint interval; it is only the display window for recent turns.
    static var digestCompactionDenseRecent: Int {
        Int(ProcessInfo.processInfo.environment["SIMIGO_DIGEST_COMPACTION_DENSE_RECENT"]
            .flatMap(Int.init) ?? 8)
    }

    /// Legacy preserves the production bytes; other values are explicit
    /// research/rollout choices, never implicit defaults.
    static var digestCompactionTriggerPolicy: DigestPrefixCompaction.TriggerPolicy {
        guard let raw = ProcessInfo.processInfo.environment[
            "SIMIGO_DIGEST_COMPACTION_TRIGGER_POLICY"],
            let policy = DigestPrefixCompaction.TriggerPolicy(rawValue: raw)
        else { return .legacy }
        return policy
    }

    /// [EXPERIMENTAL] Must not be enabled in normal operation: an A/B research branch,
    /// not the product continuity path. Product behavior does not depend on the
    /// `~/.simigo/branch-checkpoints` directory; the code remains only for experiment
    /// review. Default off.
    ///
    /// branch-checkpoints is an optional cache: ES/IS are the sole authority for
    /// semantic continuity, so persistent KV must not become a recovery prerequisite.
    /// `SIMIGO_BRANCH_CHECKPOINTS=0` means no directory creation, no reads, no writes,
    /// and no restore from these files; suspend must not refuse because a dirty session
    /// cannot persist; unsettled in-flight generations are discarded, recovery uses
    /// settled ES/IS anchors plus re-execution. Default off; `=1` enables it explicitly
    /// for performance comparison or research experiments.
    static let branchCheckpointsEnabled =
        ProcessInfo.processInfo.environment["SIMIGO_BRANCH_CHECKPOINTS"] == "1"

    /// Fork-site representation refs derive from the content promise over the
    /// covering prefix message chain (`ForkPointAddress`); fork points use the
    /// digest-chain tail content hash. Same content prefix yields the same ref
    /// regardless of session/branch; refs do not mix source/target storageKey. Off
    /// preserves byte-identical behavior (ref is the fork event identity hash, not a
    /// content declaration). `SIMIGO_FORK_CONTENT_ADDRESSING=1` is research-only;
    /// normal operation must not enable it. Default off.
    static let forkContentAddressingEnabled =
        ProcessInfo.processInfo.environment["SIMIGO_FORK_CONTENT_ADDRESSING"] == "1"

    /// Clone-cost probe (research experiment, off by default).
    ///
    /// When enabled, adoption samples monotonic clock and footprint around
    /// `clonedForAdoption()` and forces eval of the clone to measure materialize;
    /// that eval occurs at first update anyway, so semantics/totals are unchanged.
    /// Readings go to `~/.simigo/clone_cost_probe/readings.jsonl` and trace.
    static let cloneCostProbeEnabled =
        ProcessInfo.processInfo.environment["SIMIGO_CLONE_COST_PROBE"] == "1"

    /// hedge-skip switch and threshold. Default off preserves the baseline path;
    /// the threshold is research-only and carries no product semantics.
    static let expHedgeSkipEnabled =
        ProcessInfo.processInfo.environment["SIMIGO_EXP_HEDGE_SKIP"] == "1"
    static let expHedgeSkipThreshold: Double =
        ProcessInfo.processInfo.environment["SIMIGO_EXP_HEDGE_SKIP_THRESHOLD"]
            .flatMap(Double.init) ?? 0.95

    /// On reuseMiss (replaced rewritten prefix), fork the warm session onto the
    /// rewritten transcript; the engine token-LCP policy trims to the common prefix,
    /// prefilling only the divergent tail. A trimmable cache yields a sub-second
    /// delta; GDN maxTrimCount=0 triggers an internal rebuild. Default off preserves
    /// the cold-rebuild path. `SIMIGO_TRIM_REUSE=1` enables it for research control
    /// only. This computed property reads env each time: research flags must be
    /// togglable per test, while a static let caches first access and pollutes across
    /// cases. Model family is not hardcoded; maxTrimCount is authoritative.
    static var trimReuseEnabled: Bool {
        ProcessInfo.processInfo.environment["SIMIGO_TRIM_REUSE"] == "1"
    }

    /// Request wall-clock budget, default 60,000 ms.
    /// A missing request header must not disable budget governance; `0` is only a
    /// local explicit off switch for operations and tests. This is the whole-request
    /// wall-clock budget, not the prefill budget: generation reserve is deducted by
    /// `RequestBudgetController.prefillBudgetMs`.
    static let requestBudgetMs: Int =
        ProcessInfo.processInfo.environment["SIMIGO_REQUEST_BUDGET_MS"]
            .flatMap(Int.init) ?? 60_000

    /// Physical cost cannot be derived from token or message counts, so
    /// persisted prefix snapshots are bounded by bytes as well as logic tokens;
    /// LRU is shared by both budgets.
    static let prefixPoolPhysicalByteBudget = Int(
        ProcessInfo.processInfo.environment["SIMIGO_PREFIX_POOL_MAX_BYTES"]
            .flatMap(Int.init) ?? 16 * gibibyte)

    /// Durable checkpoints are owned receipts, but retention still needs an
    /// explainable physical ceiling. Active keys are protected; the oldest valid
    /// durable receipts are released only after this budget.
    ///
    /// 16 GiB cap. Request-scoped one-shot sessions (*-request:UUID) do not
    /// persist, so the retained surface holds only real sessions' working set;
    /// enforcement evicts dead weight by LRU into the budget.
    static let branchCheckpointByteBudget = Int(
        ProcessInfo.processInfo.environment["SIMIGO_BRANCH_CHECKPOINT_MAX_BYTES"]
        .flatMap(Int.init) ?? 16 * gibibyte)

    /// Swap-pressure trigger threshold: a machine-wide signal that also counts other
    /// processes, so using it to trigger is conservatively correct. The eviction loop
    /// exits on in-process warm-token totals that can be re-measured immediately, not
    /// on swap, which falls back with lag. Unreadable swap (nil = unknown) does not
    /// trigger the memory dimension: unknown must not masquerade as pressure.
    static let swapPressureThresholdBytes: UInt64 = 2 * UInt64(gibibyte)

    /// Roll-forward: a ledger tail assistant with multi-key tool_calls restores the
    /// same-key checkpoint before the next turn, entering fragment-continuation.
    /// Raw cache has no ledger, so there is no comparison and no divergence tax.
    /// Cost is 0.16 s/turn vs 300-490 s divergence tax (~2000x). Switch false
    /// reverts to pure live-session behavior. Not production verified until real-
    /// client replay passes: fork-no-rewind always 0, fingerprints continuously
    /// reused after restore, and no detached session.
    ///
    /// Roll-forward: multi-key tool_calls in the ledger tail restore the same-key
    /// checkpoint before the next turn, entering fragment-continuation. Raw cache
    /// has no ledger, so no comparison and no divergence tax; switch false reverts
    /// to pure live-session behavior. With a live session, restored KV costs 4-6x
    /// more per eval step (12,141 tok / 128.8 s vs extend 441 tok / 2.8 s,
    /// cacheEff=0.99 after echo-shape normalization). Cross-restart value does not
    /// apply while the gate sits after reusedSession; default off, keeping code and
    /// checkpoints for future cross-restart recovery. Materialization adds only 48%
    /// and is depth-swamped; its API remains for reuse; tool turns use extend/fork.
    /// Required pin dc3ca61 includes the ring-wrap fix; 5ba0bc14 lacks it, so
    /// 60k+ over-window decode hangs—do not roll back; not production verified.
    static var rollforwardEnabled = false

    /// Conditional Restore keeps the rollforwardRisk shape gate and triggers restore
    /// only for small delta turns. Divergence sits in the last segment: for >40k
    /// contexts the common prefix is >=96.3% and the tail 1.2-1.9k, so
    /// checkpoint@ledgerEnd is state-at-P. Full rebuild is 170-248 tok/s vs restore
    /// 94-139 tok/s, so delta < 0.8x full makes restore win. A false trigger on an
    /// extend-hit turn costs ~2-4 s; a missed trigger costs 100-500 s. When
    /// rollforwardEnabled is on, pass unconditionally without the delta gate; this
    /// flag independently controls checkpoint persistence and conditional trigger.
    /// False reverts to pure extend. Gray validation in progress.
    static var conditionalRestoreEnabled = true

    /// Conditional Restore delta gate (rough tokens = added-message compact-JSON
    /// chars / 4): above it, hand back to extend. On large delta turns restore's
    /// per-token degradation (94-139 tok/s vs extend-hit 389-476) overtakes the
    /// rebuild-avoidance gain; 8192 is the expected-cost crossover at hit 0.5-0.8.
    static var conditionalRestoreMaxDeltaTokens = 8192

    /// Per-generation KV token limit (official maxKVSize); nil = ctx only.
    static var maxKVSize: Int? = nil

    /// Prefill step is selected by context size. On 121k cold prefill with 32GB and
    /// 19.3GB weights resident: 512 = 188 tok/s; 1024 = 399 early / 221 mid; 2048 =
    /// 510 early without concurrency but <48 after concurrent tasks (page thrash,
    /// swap 6G+); 4096 = 94. The bottleneck is memory capacity, not batch: small
    /// contexts use large steps to saturate bandwidth; large contexts downshift to
    /// preserve memory. The official API has no runtime step change (stepSize fixed,
    /// chunk plan precomputed), so this is a request-level ladder by session size.
    ///
    /// Uniform 2048 for small roll-forward delta prefill (~12.5k): compare 2048 vs
    /// 1024 on large-context delta segments. Memory pressure is green (swap 4.8G, no
    /// starvation), unlike the <48 tok/s page-thrash case; the ladder remains paused
    /// until this comparison closes.
    ///
    /// Ladder: <64k -> 2048, 64-96k -> 1024, >96k -> 512.
    ///
    /// The step shrinks with context because a large prefill chunk costs memory
    /// bandwidth that deep context cannot absorb: at 2048 the deep-context
    /// throughput collapses well below the 1024 baseline, while 512 keeps memory
    /// flat and beats 1024 on a 120K cold prefill by roughly a third. Swap staying
    /// green is not evidence for removing the deep-context guard.
    static func prefillStepSize(contextTokens: Int) -> Int? {
        switch contextTokens {
        case ..<64_000: return 2048
        case ..<96_000: return 1024
        default:
            // >96K step override. Priority: file ~/.simigo/prefill_step_exp (read on
            // every generation, so it can switch mid-run for interleaved comparison) >
            // startup env SIMIGO_PREFILL_STEP_EXP > production default 512. Invalid
            // values fall back to 512.
            if let step = expStepOverride() { return step }
            return 512
        }
    }

    /// Gate resolution: file > environment variable > nil (production semantics).
    /// The file is read per generation, so deleting it restores production semantics.
    static func expStepOverride() -> Int? {
        let url = URL(fileURLWithPath: NSString(string: "~/.simigo/prefill_step_exp").expandingTildeInPath)
        if let s = try? String(contentsOf: url, encoding: .utf8),
           let v = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)), v > 0 {
            return v
        }
        if let exp = ProcessInfo.processInfo.environment["SIMIGO_PREFILL_STEP_EXP"],
           let step = Int(exp), step > 0 {
            return step
        }
        return nil
    }

    #if DEBUG
    /// Test seam (nil by default, leaving production semantics unchanged): lifecycle
    /// race tests force the suspend idle threshold to 0 so "queue empty ⇒ suspendable"
    /// can be hammered deterministically. Isolated behind #if DEBUG: the symbol does
    /// not exist in Release, so production code referencing it fails to compile.
    static var suspendIdleTimeoutOverrideSeconds: TimeInterval? = nil
    #endif

    /// Conservative lower bound on prefill throughput (tok/s), selected by context
    /// tier — the tiers come from the same source as `prefillStepSize`.
    ///
    /// A single flat constant overestimates long contexts, and an overestimate only
    /// lengthens the yellow memory-pressure window. Which tier applies is decided
    /// by `prefillStepSize(contextTokens:)`.
    static func prefillThroughputFloor(contextTokens: Int) -> Double {
        switch contextTokens {
        case ..<64_000: return 450
        case ..<96_000: return 105
        default: return 32
        }
    }
    /// Lower and upper bound of the idle residency window. **It must not be shortened
    /// on this machine** while KV lifetime is owned by the upstream layer: unloading
    /// is `sessions.removeAll()`, which drops the KV too, and the next turn pays a
    /// full cold prefill (27,409 tokens in 58.3 s, 98.4 s worst case). The offline
    /// model exists for multi-turn document work — returning every few minutes to
    /// keep editing is the norm (median gap between real follow-ups in this library
    /// is 581 s). A longer window cannot cover that either, but shortening gives up
    /// the continuity outright, so the window stays at 240–360 s.
    ///
    /// KV lifetime and reuse belong to the upstream `mlx-swift-lm`
    /// (`KVCache`/`maxKVSize`/quantized cache); outside that we do only two things
    /// that do not compete for the same jurisdiction: never clear the cache every
    /// turn (see `turnEndReleaseMode`), and unload when there is no session, priced
    /// by reload cost (see `idleResidencyNoSessionSeconds`). Disk checkpointing is
    /// off by default and does not inform the window.
    static var idleResidencyFloorSeconds: TimeInterval = 240
    static var idleResidencyCapSeconds: TimeInterval = 360

    /// Early unload under memory pressure.
    ///
    /// The regular window is priced to preserve reuse, but under real system pressure
    /// (yellow/red) a 20 GB residency eats the machine's green band and pushes the
    /// cost of reuse onto every process. Pressure therefore collapses any window to
    /// this value (both the "loaded and idle" and "warm after inference" yellow
    /// states); with headroom the window is untouched, and it recovers on its own.
    static var pressureSuspendIdleSeconds: TimeInterval = 30
    /// Master switch: when off, suspend looks only at the regular window and ignores
    /// pressure entirely.
    static var pressureSuspendEnabled: Bool = true

    /// Residency window for a model that finished loading but was **never used**.
    ///
    /// In this state there is no session and no KV, so the only gain from keeping it
    /// resident is skipping one reload, and a reload costs 4.4–5.1 s — not the 58–98 s
    /// of a cold prefill. It must not share the 240–360 s window used when a hot KV
    /// exists: that trades four minutes of yellow for five seconds of reload. Two
    /// minutes is enough to type the first prompt; past that, unload.
    static var idleResidencyNoSessionSeconds: TimeInterval = 120

    /// Upper bound on the wait for memory to settle after an unload.
    static var memorySettleTimeoutSeconds: TimeInterval = 10

    /// Process physical footprint (phys_footprint) — the direct observable for MLX
    /// allocations and unified-memory pressure.
    static func footprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return info.phys_footprint
    }

    /// `vm.swapusage` returns a binary `xsw_usage` (sys/sysctl.h), not a string — the
    /// text a terminal shows is formatted by the sysctl(8) tool. It must be read as the
    /// struct: the first byte is 0x00, so a C-string read yields an empty string and
    /// always 0. The mirrored struct matches the layout sysctl(8) reads.
    private struct XswUsage {
        var total: UInt64 = 0
        var avail: UInt64 = 0
        var used: UInt64 = 0
        var pageSize: UInt32 = 0
        var encrypted: Int32 = 0
    }

    /// System swap in use (the xsu_used field). Returns nil when unreadable: unknown
    /// must not masquerade as 0.
    static func swapUsedBytes() -> UInt64? {
        var usage = XswUsage()
        var size = MemoryLayout<XswUsage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0,
              size == MemoryLayout<XswUsage>.size else {
            return nil
        }
        return usage.used
    }

    /// Unified Memory snapshot; caller injects MLX counters to keep this file MLX-free.
    static func memorySnapshotLine(
        activeBytes: Int, cacheBytes: Int, peakBytes: Int
    ) -> String {
        func mb(_ bytes: Int) -> String { String(format: "%.0fMB", Double(bytes) / 1048576.0) }
        let mlx = "active=\(mb(activeBytes)) cache=\(mb(cacheBytes)) peak=\(mb(peakBytes))"
        let footprint = "footprint=\(mb(Int(footprintBytes())))"
        let swap = swapUsedBytes().map { "swapUsed=\(mb(Int($0)))" } ?? "swapUsed=n/a"
        return mlx + " " + footprint + " " + swap
    }
}

nonisolated enum MessageSignatureDiagnostics {
    struct NormalizedMessage: Sendable {
        let role: String
        let content: String
        let hasTool: Bool
        var sourceStructureSHA256: String? = nil
    }

    static var enabled: Bool {
        ProcessInfo.processInfo.environment["SIMIGO_MESSAGE_SIGNATURE_DIAGNOSTICS"] == "1"
    }

    @TaskLocal static var chatRequestID: String?
    @TaskLocal private static var executionSessionID: String?
    @TaskLocal private static var stageTracker: DiagnosticStageTracker?

    static var currentExecutionSessionID: String? { executionSessionID }

    static func diagnosticSessionID(_ fallback: String?) -> String? {
        executionSessionID ?? fallback
    }

    static func scoped<Value>(
        requestID: String,
        sessionID: String,
        operation: () async throws -> Value
    ) async rethrows -> Value {
        let tracker = DiagnosticStageTracker(requestID: requestID, sessionID: sessionID)
        return try await $executionSessionID.withValue(sessionID) {
            try await $stageTracker.withValue(tracker) {
                defer { tracker.recordTerminalGaps() }
                return try await operation()
            }
        }
    }

    static func setTerminalReason(_ reason: String) {
        stageTracker?.setTerminalReason(reason)
    }

    static func isCurrentChatRequest(_ requestID: String) -> Bool {
        chatRequestID == requestID
    }

    #if DEBUG
    nonisolated(unsafe) static var sink: ((String) -> Void)?
    #endif

    static func fingerprint(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return SHA256.hash(data: Data(value.utf8)).prefix(6).map {
            String(format: "%02x", $0)
        }.joined()
    }

    static func record(
        stage: String,
        requestID: String,
        sessionID: String? = nil,
        messages: [JSONValue],
        previousMessages: [JSONValue]? = nil,
        tools: [JSONValue]? = nil,
        fields: [String: Any] = [:]
    ) {
        guard enabled, stageTracker?.begin(stage, requestID: requestID) != false else { return }
        let current = signatures(messages)
        let previous = previousMessages.map(signatures)
        var payload: [String: Any] = [
            "stage": stage,
            "request_id": requestID,
            "message_count": current.count,
            "message_sequence_sha256": sequenceSHA(current.map(\.structureSHA256)),
            "messages": current.enumerated().map { index, signature in
                var item = signature.payload
                item["index"] = index
                if let previous, index < previous.count {
                    item["changed"] = signature.structureSHA256 != previous[index].structureSHA256
                } else if previous != nil {
                    item["changed"] = true
                }
                return item
            },
        ]
        if let short = fingerprint(currentExecutionSessionID ?? sessionID) {
            payload["session_fingerprint"] = short
        }
        if let previous {
            let difference = firstDifference(previous, current)
            payload["first_difference_index"] = difference.map { $0 as Any } ?? NSNull()
        }
        if let tools {
            payload["tool_count"] = tools.count
            payload["tool_schema_sha256"] = sequenceSHA(tools.map { structureSHA($0) })
        }
        for (key, value) in fields { payload[key] = value }
        emit(payload)
    }

    static func recordNormalized(
        requestID: String,
        sessionID: String,
        messages: [NormalizedMessage],
        previousMessages: [JSONValue]? = nil,
        fields: [String: Any] = [:]
    ) {
        guard enabled, stageTracker?.begin("B5", requestID: requestID) != false else { return }
        let previous = previousMessages.map(signatures)
        var sequence = ""
        let payloadMessages: [[String: Any]] = messages.enumerated().map { index, message in
            let normalizedStructure = "\(message.role.utf8.count):\(message.role)"
                + "\(message.content.utf8.count):\(message.content)"
                + (message.hasTool ? "T" : "F")
            let structure = message.sourceStructureSHA256.map { normalizedStructure + $0 }
                ?? normalizedStructure
            sequence.append("\(index):\(structure.utf8.count):\(structure)")
            let contentSHA = sha256(message.content)
            var item: [String: Any] = [
                "index": index,
                "role": message.role,
                "content_bytes": message.content.utf8.count,
                "content_sha256": contentSHA,
                "structure_sha256": sha256(structure),
                "has_tool": message.hasTool,
            ]
            if let sourceSHA = message.sourceStructureSHA256 {
                item["source_structure_sha256"] = sourceSHA
            }
            if let previous, index < previous.count {
                item["changed"] = message.role != previous[index].role
                    || contentSHA != previous[index].contentSHA256
                    || message.hasTool != (previous[index].hasToolCalls || previous[index].isToolResult)
                    || message.sourceStructureSHA256 != previous[index].structureSHA256
            } else if previous != nil {
                item["changed"] = true
            }
            return item
        }
        var payload: [String: Any] = [
            "stage": "B5",
            "request_id": requestID,
            "session_fingerprint": fingerprint(currentExecutionSessionID ?? sessionID) ?? "missing",
            "message_count": messages.count,
            "message_sequence_sha256": sha256(sequence),
            "messages": payloadMessages,
        ]
        if let previous {
            var difference: Int?
            var sourceDifference: Int?
            for index in 0..<max(previous.count, messages.count) {
                if index >= previous.count || index >= messages.count {
                    difference = index
                    sourceDifference = index
                    break
                }
                let message = messages[index]
                let old = previous[index]
                if message.role != old.role
                    || sha256(message.content) != old.contentSHA256
                    || message.hasTool != (old.hasToolCalls || old.isToolResult) {
                    if difference == nil { difference = index }
                }
                if message.sourceStructureSHA256 != old.structureSHA256,
                   sourceDifference == nil {
                    sourceDifference = index
                }
            }
            payload["first_content_difference_index"] = difference.map { $0 as Any } ?? NSNull()
            payload["first_source_difference_index"] = sourceDifference.map { $0 as Any } ?? NSNull()
        }
        for (key, value) in fields { payload[key] = value }
        emit(payload)
    }

    static func recordMetrics(
        requestID: String,
        sessionID: String,
        promptTokens: Int?,
        cacheHitTokens: Int?,
        generationTokens: Int?,
        cacheTokensBefore: Int?,
        cacheEfficiency: Double?,
        reuseMode: String?,
        ttftSeconds: TimeInterval?,
        promptSeconds: TimeInterval?,
        deltaMessages: Int,
        reused: Bool,
        completion: String,
        forkCommonTokens: Int?,
        forkLedgerTokens: Int?,
        route: String,
        kvStrategy: String?
    ) {
        guard enabled, stageTracker?.begin("B6", requestID: requestID) != false else { return }
        var payload: [String: Any] = [
            "stage": "B6",
            "request_id": requestID,
            "session_fingerprint": fingerprint(currentExecutionSessionID ?? sessionID) ?? "missing",
            "delta_messages": deltaMessages,
            "reused_session": reused,
            "completion": completion,
            "route": route,
        ]
        payload["prompt_tokens"] = promptTokens.map { $0 as Any } ?? NSNull()
        payload["cache_hit_tokens"] = cacheHitTokens.map { $0 as Any } ?? NSNull()
        payload["generation_tokens"] = generationTokens.map { $0 as Any } ?? NSNull()
        payload["cache_tokens_before"] = cacheTokensBefore.map { $0 as Any } ?? NSNull()
        payload["cache_efficiency"] = cacheEfficiency.flatMap { $0.isFinite ? $0 as Any? : nil } ?? NSNull()
        payload["reuse_mode"] = reuseMode.map { $0 as Any } ?? NSNull()
        payload["ttft_seconds"] = ttftSeconds.flatMap { $0.isFinite ? $0 as Any? : nil } ?? NSNull()
        payload["prompt_seconds"] = promptSeconds.flatMap { $0.isFinite ? $0 as Any? : nil } ?? NSNull()
        payload["fork_common_tokens"] = forkCommonTokens.map { $0 as Any } ?? NSNull()
        payload["fork_ledger_tokens"] = forkLedgerTokens.map { $0 as Any } ?? NSNull()
        payload["kv_strategy"] = kvStrategy.map { $0 as Any } ?? NSNull()
        emit(payload)
    }

    static func recordMissing(
        stage: String,
        requestID: String,
        sessionID: String? = nil,
        reason: String,
        previousStage: String? = nil
    ) {
        guard enabled, stageTracker?.begin(stage, requestID: requestID) != false else { return }
        var payload: [String: Any] = [
            "stage": stage,
            "request_id": requestID,
            "missing": true,
            "reason": reason,
        ]
        if let short = fingerprint(currentExecutionSessionID ?? sessionID) {
            payload["session_fingerprint"] = short
        }
        if let previousStage { payload["previous_stage"] = previousStage }
        emit(payload)
    }

    private struct Signature {
        let role: String
        let contentBytes: Int
        let contentSHA256: String
        let structureSHA256: String
        let hasToolCalls: Bool
        let toolCallCount: Int
        let isToolResult: Bool
        let toolIdentitySHA256: String?

        var payload: [String: Any] {
            var value: [String: Any] = [
                "role": role,
                "content_bytes": contentBytes,
                "content_sha256": contentSHA256,
                "structure_sha256": structureSHA256,
                "has_tool_calls": hasToolCalls,
                "tool_call_count": toolCallCount,
                "is_tool_result": isToolResult,
            ]
            if let toolIdentitySHA256 { value["tool_identity_sha256"] = toolIdentitySHA256 }
            return value
        }
    }

    private static func signatures(_ messages: [JSONValue]) -> [Signature] {
        messages.map { message in
            let object = message.object ?? [:]
            let role = (object["role"]?.string ?? "user").lowercased()
            let content = object["content"]?.messageText ?? ""
            let calls: [JSONValue]
            if case .array(let values)? = object["tool_calls"] {
                calls = values
            } else {
                calls = []
            }
            var identities: [[String: String]] = []
            for call in calls {
                let callObject = call.object ?? [:]
                let function = callObject["function"]?.object ?? [:]
                identities.append([
                    "id": callObject["id"]?.string ?? "",
                    "name": function["name"]?.string ?? "",
                ])
            }
            if role == "tool" {
                identities.append([
                    "id": object["tool_call_id"]?.string ?? "",
                    "name": object["name"]?.string ?? "",
                ])
            }
            return Signature(
                role: role,
                contentBytes: content.utf8.count,
                contentSHA256: sha256(content),
                structureSHA256: structureSHA(message),
                hasToolCalls: !calls.isEmpty,
                toolCallCount: calls.count,
                isToolResult: role == "tool",
                toolIdentitySHA256: identities.isEmpty ? nil : sha256(canonical(identities)))
        }
    }

    private static func firstDifference(_ lhs: [Signature], _ rhs: [Signature]) -> Int? {
        for index in 0..<max(lhs.count, rhs.count) {
            if index >= lhs.count || index >= rhs.count { return index }
            if lhs[index].structureSHA256 != rhs[index].structureSHA256 { return index }
        }
        return nil
    }

    static func sourceStructureSHA(_ value: JSONValue) -> String {
        structureSHA(value)
    }

    private static func structureSHA(_ value: JSONValue) -> String {
        sha256(canonical(value.toAny()))
    }

    private static func sha256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func sequenceSHA(_ values: [String]) -> String {
        var sequence = ""
        for value in values {
            sequence.append("\(value.utf8.count):\(value)")
        }
        return sha256(sequence)
    }

    private static func canonical(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(
                withJSONObject: value, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "invalid-json" }
        return text
    }

    private static func emit(_ payload: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(
                withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        let line = "[MSG_SIG] \(json)"
        #if DEBUG
        if let sink { sink(line); return }
        #endif
        RuntimeTraceLogger.shared.trace(line)
    }

    private final class DiagnosticStageTracker: @unchecked Sendable {
        private let lock = NSLock()
        private let requestID: String
        private let sessionID: String
        private var stages: Set<String> = []
        private var terminalReason = "stage_not_reached"

        init(requestID: String, sessionID: String) {
            self.requestID = requestID
            self.sessionID = sessionID
        }

        func begin(_ stage: String, requestID: String) -> Bool {
            guard requestID == self.requestID else { return false }
            return lock.withLock { stages.insert(stage).inserted }
        }

        func setTerminalReason(_ reason: String) {
            lock.withLock { terminalReason = reason }
        }

        func recordTerminalGaps() {
            let outcome = lock.withLock { () -> ([(String, String)], String) in
                let previous = ["B0", "B1", "B2", "B3", "B4", "B5", "B6"]
                let gaps = previous.enumerated().compactMap { index, stage -> (String, String)? in
                    stages.contains(stage) ? nil : (stage, previous[max(0, index - 1)])
                }
                return (gaps, terminalReason)
            }
            for (stage, previousStage) in outcome.0 {
                MessageSignatureDiagnostics.recordMissing(
                    stage: stage, requestID: requestID, sessionID: sessionID,
                    reason: outcome.1, previousStage: previousStage)
            }
        }
    }
}
