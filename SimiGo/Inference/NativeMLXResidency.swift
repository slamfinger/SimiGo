import Foundation

/// Resident-byte accounting and cap for live sessions (engine `ChatSession` caches).
///
/// Counts the **in-memory cache arrays**, not disk snapshots: attention K/V
/// grows linearly in processed tokens; state-space layers (GDN/Mamba conv + recurrent)
/// are fixed per session, independent of context length, from `config.json` geometry.
///
/// Matches the real arrays byte-for-byte (40 layers = 10 full + 30 linear):
/// `~/.simigo/prefix-pool/44eaa202ce92e06d/e4890e3f1b45e353-12.safetensors`,
/// T = 10 102, tensor total 271 278 080 B, byte-for-byte equal to the per-term sum:
/// - Attention: `20 × (1, 2, T, 256) bf16` (one K and one V per layer) ⇒
///   `10×2×2×256×2 = 20 480 B/token`;
/// - Conv state: `30 × (1, 3, 8192) bf16 = 30 × 49 152 = 1 474 560 B`;
/// - Recurrent state: `30 × (1, 32, 128, 128) f32 = 30 × 2 097 152 = 62 914 560 B`;
///   the two sum to `64 389 120 B`, the fixed per-session amount.
/// dtype rules follow the fork implementation, not guesswork: `Qwen35.swift` conv state
/// `convState = zeros([B, convKernel-1, convDim], dtype: inputs.dtype)` uses
/// the **activation dtype** (bf16); recurrent state follows `mamba_ssm_dtype` (f32).
/// The disk side is cross-validation only, not a data source for this type.
///
/// Directionality: KV width uses the activation dtype; compression (affine/turboquant)
/// shrinks the real footprint, so this estimate is **high** — a conservative direction.
nonisolated struct LiveSessionResidency: Equatable, Sendable {
    /// Attention cache bytes per processed token (K+V across all attention layers).
    let bytesPerToken: Int
    /// Fixed per-session state cache bytes (conv/recurrent), independent of context length.
    let fixedBytesPerSession: Int

    func estimatedBytes(processedTokens: Int) -> Int {
        fixedBytesPerSession + max(0, processedTokens) * bytesPerToken
    }

    /// The bound is the physical form of the two existing budgets, with no new constants:
    /// `RuntimeTuning.sessionLimit` fixed states plus `warmTokenBudget` tokens of
    /// attention cache. An explicit env override takes precedence.
    static func byteBudget(
        residency: LiveSessionResidency,
        override: Int? = RuntimeTuning.liveSessionByteBudgetOverrideBytes
    ) -> Int {
        if let override, override > 0 { return override }
        return residency.fixedBytesPerSession * RuntimeTuning.sessionLimit
            + residency.bytesPerToken * RuntimeTuning.warmTokenBudget
    }

    /// Parsed from the model directory's `config.json`. Returns `nil` when the geometry
    /// fields cannot compute a part — a missing bound beats guessed geometry as measurement.
    static func resolve(modelPath: String) -> LiveSessionResidency? {
        guard let config = readModelConfig(modelPath: modelPath) else { return nil }
        // For composite VLMs the geometry fields live in `text_config` (Qwen35/Gemma4).
        let text = (config["text_config"] as? [String: Any]) ?? config

        guard let layers = intValue(text["num_hidden_layers"]), layers > 0 else { return nil }
        let stateLayers = stateSpaceLayerCount(text: text, layers: layers)
        let attentionLayers = layers - stateLayers
        guard attentionLayers >= 0 else { return nil }

        // Attention part: layers × (K,V) × kv_heads × head_dim × activation width.
        let activationBytes = dtypeBytes(text["torch_dtype"]) ?? 2
        let kvHeads = intValue(text["num_key_value_heads"])
            ?? intValue(text["num_attention_heads"])
        let hidden = intValue(text["hidden_size"])
        let headDim = intValue(text["head_dim"])
            ?? (intValue(text["num_attention_heads"]).flatMap { heads in
                hidden.map { $0 / max(1, heads) }
            })
        var bytesPerToken = 0
        if attentionLayers > 0 {
            guard let kvHeads, let headDim, kvHeads > 0, headDim > 0 else { return nil }
            bytesPerToken = attentionLayers * 2 * kvHeads * headDim * activationBytes
        }

        // State part: GDN conv state (convKernel-1, 2·k + v channels) uses activation dtype;
        // recurrent state (vHeads, kHeadDim, vHeadDim) uses mamba_ssm_dtype, per the fork.
        var fixedBytes = 0
        if stateLayers > 0 {
            guard
                let keyHeads = intValue(text["linear_num_key_heads"]),
                let valueHeads = intValue(text["linear_num_value_heads"]),
                let keyDim = intValue(text["linear_key_head_dim"]),
                let valueDim = intValue(text["linear_value_head_dim"]),
                let convKernel = intValue(text["linear_conv_kernel_dim"]),
                convKernel > 1, keyHeads > 0, valueHeads > 0, keyDim > 0, valueDim > 0
            else { return nil }
            let stateBytes = dtypeBytes(text["mamba_ssm_dtype"]) ?? 4
            let convChannels = 2 * keyHeads * keyDim + valueHeads * valueDim
            let conv = (convKernel - 1) * convChannels * activationBytes
            let recurrent = valueHeads * keyDim * valueDim * stateBytes
            fixedBytes = stateLayers * (conv + recurrent)
        }

        guard bytesPerToken > 0 || fixedBytes > 0 else { return nil }
        return LiveSessionResidency(
            bytesPerToken: bytesPerToken, fixedBytesPerSession: fixedBytes)
    }

    /// Layer types: `layer_types` first, then `full_attention_interval` (one full
    /// attention layer per N layers); otherwise pure attention (no fixed state).
    private static func stateSpaceLayerCount(text: [String: Any], layers: Int) -> Int {
        if let types = text["layer_types"] as? [String] {
            let recurrent: Set<String> = ["linear_attention", "mamba", "ssm", "recurrent"]
            return types.filter { recurrent.contains($0) }.count
        }
        if let interval = intValue(text["full_attention_interval"]), interval > 0 {
            return layers - (layers + interval - 1) / interval
        }
        return 0
    }

    private static func readModelConfig(modelPath: String) -> [String: Any]? {
        let url = URL(fileURLWithPath: modelPath).appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let n = value as? NSNumber { return n.intValue }
        return nil
    }

    /// dtype name → byte width. Unknown names return nil so the caller decides the default.
    private static func dtypeBytes(_ value: Any?) -> Int? {
        guard let name = value as? String else { return nil }
        switch name.lowercased() {
        case "float32", "fp32", "float": return 4
        case "bfloat16", "bf16", "float16", "fp16", "half": return 2
        case "float8_e4m3fn", "float8_e5m2": return 1
        default: return nil
        }
    }
}

/// Byte-cap eviction selection (pure function; falsifiable at the test layer).
///
/// Caller sorts by LRU and excludes shards in use this round (`keeping`); this function
/// only evicts by LRU until back under the cap. In-flight shards are never selected —
/// eviction stays isolated from running requests. If protected shards alone exceed the
/// cap, the loop stops when evictable shards run out: no running session is killed.
nonisolated enum ResidencyGovernor {
    struct Resident: Sendable {
        let key: String
        let bytes: Int
        let isInFlight: Bool
    }

    struct Plan: Sendable {
        /// Keys to evict, in LRU order.
        let victims: [String]
        /// Resident total after eviction (includes protected and still in-flight shards).
        let warmBytesAfter: Int
        var fired: Bool { !victims.isEmpty }
    }

    static func evictionPlan(
        _ residents: [Resident],
        protectedBytes: Int,
        ceiling: Int
    ) -> Plan {
        var warm = protectedBytes + residents.reduce(0) { $0 + $1.bytes }
        var victims: [String] = []
        for resident in residents {
            guard warm > ceiling else { break }
            guard !resident.isInFlight else { continue }
            warm -= resident.bytes
            victims.append(resident.key)
        }
        return Plan(victims: victims, warmBytesAfter: warm)
    }
}

/// Cross-request live-session adoption: criteria and selection (pure, test-falsifiable).
///
/// Clients rotate `sessionId` per turn (`HTTPServer` mints `openai-request:<uuid>`) yet
/// resend the same transcript; `storageKey` lookup misses, so each turn builds a shard
/// and pays a cold prefill. Adoption is engine-layer only; ES/IS rows unchanged.
nonisolated enum SessionAdoption {
    struct Candidate: Sendable {
        let key: String
        let historyCount: Int
        let historyIsStrictPrefixOfIncoming: Bool
        let kvFingerprint: String?
        /// `nil` = no recorded thinking config at creation ⇒ not adoptable (unknown).
        let thinkingDisabled: Bool?
        let inFlightRequestId: String?
        /// Scope identity the shard registered. `nil` = unregistered ⇒ not adoptable (unknown).
        let agentId: String?
        let lastActivity: Date
    }

    struct Request: Sendable {
        let incomingCount: Int
        let kvFingerprint: String?
        let thinkingDisabled: Bool
        let agentId: String
    }

    /// Result of one criterion. Non-`eligible` cases carry a readable rejection reason so
    /// the trace distinguishes `checked and none qualified` from `never checked`.
    enum Eligibility: Equatable, Sendable {
        case eligible
        /// Shard has no registered scope identity (unknown ⇒ incompatible).
        case unknownAgent
        case differentAgent
        case inFlight
        case unknownThinking
        case thinkingMismatch
        case fingerprintMismatch
        /// Existing ledger is at least as long as the inbound transcript (own replays count).
        case notShorter
        case notStrictPrefix

        /// Trace reason code; `eligible` has none.
        var reason: String? {
            switch self {
            case .eligible: return nil
            case .unknownAgent: return "unknownAgent"
            case .differentAgent: return "differentAgent"
            case .inFlight: return "inFlight"
            case .unknownThinking: return "unknownThinking"
            case .thinkingMismatch: return "thinkingMismatch"
            case .fingerprintMismatch: return "fpMismatch"
            case .notShorter: return "notShorter"
            case .notStrictPrefix: return "notPrefix"
            }
        }
    }

    /// Criterion order matches rejection-reason priority: scope first (isolation outranks
    /// reuse benefit; cross-session sharing is excluded), then in-flight, thinking
    /// config, KV fingerprint, length, strict prefix.
    static func eligibility(_ candidate: Candidate, for request: Request) -> Eligibility {
        guard let candidateAgent = candidate.agentId else { return .unknownAgent }
        guard candidateAgent == request.agentId else { return .differentAgent }
        guard candidate.inFlightRequestId == nil else { return .inFlight }
        guard let candidateThinking = candidate.thinkingDisabled else { return .unknownThinking }
        guard candidateThinking == request.thinkingDisabled else { return .thinkingMismatch }
        guard candidate.kvFingerprint == request.kvFingerprint else { return .fingerprintMismatch }
        guard candidate.historyCount < request.incomingCount else { return .notShorter }
        guard candidate.historyIsStrictPrefixOfIncoming else { return .notStrictPrefix }
        return .eligible
    }

    /// Adoption requires every criterion to pass; among qualifying candidates the most
    /// recently active wins. `nil` = no live shard to continue, so the cold path runs.
    static func eligibleCandidates(_ candidates: [Candidate], for request: Request) -> [Candidate] {
        candidates.filter { eligibility($0, for: request) == .eligible }
    }

    static func choose(_ candidates: [Candidate], for request: Request) -> Candidate? {
        eligibleCandidates(candidates, for: request)
            .max { $0.lastActivity < $1.lastActivity }
    }
}

/// Cross-request fallback donor criteria (pure function; falsifiable at the test layer).
///
/// After a message-level adoption miss (notShorter), the metadata gate must hold
/// and the first message (client system shard) must match verbatim before
/// token-LCP decides trim/rebuild. SessionAdoption's metadata verdict is reused:
/// prefix placeholder false, notShorter/notStrictPrefix mean all length/prefix
/// checks passed; other verdicts are metadata mismatch and rejected; the
/// first-message gate stops cross-client shard borrowing (isolation outranks reuse).
enum TrimForkDonor {
    static func isDonorEligible(
        _ candidate: SessionAdoption.Candidate,
        for request: SessionAdoption.Request,
        firstMessageMatches: Bool
    ) -> Bool {
        guard firstMessageMatches else { return false }
        switch SessionAdoption.eligibility(candidate, for: request) {
        case .notShorter, .notStrictPrefix: return true
        default: return false
        }
    }
}

/// Which shard to evict on cancellation (pure function, falsifiable in tests).
///
/// Cancellation must not produce a valid commit (invariant 10) governs the ledger;
/// whether the shard is evicted too is separate. The two eviction reasons are
/// semantically distinct and must not be merged:
/// - Shard created this round: zero events then interrupted ⇒ execution state suspect;
///   leaving it in the table hangs later hits; criterion: zero events + not reuse.
/// - Shard adopted this round: the borrower cannot vouch for another's representation,
///   so evict regardless of where cancellation lands ⇒ do **not** check the zero-event
///   condition; the next round prefers a cold prefill. Same-session reuse rounds
///   (`reuse` true and not adoption) are unchanged; eviction scope is not expanded.
///
/// Zero output alone is not grounds for eviction. On cancelled rounds upstream
/// `ChatSession.record()` leaves a provable prefill prefix in the shard (trim to
/// `retainedTokenCount`, ledger rebased to a same-length token array), which this
/// layer's `clear()` would discard. The "created + zero events" branch first asks
/// for positive evidence: ledger non-empty **and** equal to the physical cache's
/// `processedTokenCount` ⇒ keep the in-memory session; empty or unequal ⇒ evict.
/// Trusts only upstream-proven shapes; reuse still needs ES/IS settlement and binding.
nonisolated enum CancelEviction {
    /// Observation contract: markers for the two eviction lines. Callers reference
    /// these constants directly and tests assert on them ⇒ strings cannot diverge
    /// from the product path (`poisonedSessionEvict` is part of that contract).
    static let freshShardMarker = "poisonedSessionEvict"
    static let adoptedShardMarker = "adoptedCancelEvict"

    enum Decision: Equatable, Sendable {
        /// Keep resident.
        case keepResident
        /// Retain: the cancelled prefix is proven usable (accounted, resident; cache kept).
        case retainProvenPrefix
        /// Evict the shard created this round and its alias entries.
        case evictFreshShard
        /// Evict the shard adopted this round and its alias entries.
        case evictAdoptedShard
    }

    static func decide(
        rawEventCount: Int,
        reusedSameSession: Bool,
        adoptedForeignShard: Bool,
        retainedLedgerTokens: Int,
        cacheProcessedTokens: Int
    ) -> Decision {
        if adoptedForeignShard { return .evictAdoptedShard }
        if rawEventCount == 0, !reusedSameSession {
            let proven = retainedLedgerTokens > 0
                && retainedLedgerTokens == cacheProcessedTokens
            return proven ? .retainProvenPrefix : .evictFreshShard
        }
        return .keepResident
    }
}
