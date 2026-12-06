import XCTest
@testable import SimiGo

/// #90 phase one (test layer): criteria for cross-request live-session adoption, and the
/// accounting/derivation of the live-session residency byte cap. All pure functions and
/// synthetic config.json: no model load, no ES/IS, no real window. Real readings are phase two.
final class SessionAdoptionTests: XCTestCase {

    private func candidate(
        key: String = "openai/s-request:aaa/history",
        historyCount: Int = 4,
        isStrictPrefix: Bool = true,
        kvFingerprint: String? = nil,
        thinkingDisabled: Bool? = false,
        inFlightRequestId: String? = nil,
        agentId: String? = "default",
        lastActivity: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> SessionAdoption.Candidate {
        SessionAdoption.Candidate(
            key: key,
            historyCount: historyCount,
            historyIsStrictPrefixOfIncoming: isStrictPrefix,
            kvFingerprint: kvFingerprint,
            thinkingDisabled: thinkingDisabled,
            inFlightRequestId: inFlightRequestId,
            agentId: agentId,
            lastActivity: lastActivity
        )
    }

    private func request(
        incomingCount: Int = 5,
        kvFingerprint: String? = nil,
        thinkingDisabled: Bool = false,
        agentId: String = "default"
    ) -> SessionAdoption.Request {
        SessionAdoption.Request(
            incomingCount: incomingCount,
            kvFingerprint: kvFingerprint,
            thinkingDisabled: thinkingDisabled,
            agentId: agentId
        )
    }

    // MARK: - Adoption criteria

    func testStrictPrefixAppendIsAdoptable() {
        let chosen = SessionAdoption.choose([candidate()], for: request())
        XCTAssertEqual(chosen?.key, "openai/s-request:aaa/history")
    }

    func testEqualLengthTranscriptIsRejected() {
        // Strict append requires incoming to be strictly longer; equal length means no new
        // messages this turn (or a replay), not a continuable branch.
        XCTAssertNil(SessionAdoption.choose(
            [candidate(historyCount: 5)], for: request(incomingCount: 5)))
    }

    func testLongerButNotPrefixIsRejected() {
        // History mid-section rewritten → generated region untrustworthy → cold path.
        XCTAssertNil(SessionAdoption.choose(
            [candidate(historyCount: 4, isStrictPrefix: false)],
            for: request(incomingCount: 8)))
    }

    func testKVFingerprintMismatchIsRejected() {
        XCTAssertNil(SessionAdoption.choose(
            [candidate(kvFingerprint: "turboquant")], for: request(kvFingerprint: nil)))
        XCTAssertNil(SessionAdoption.choose(
            [candidate(kvFingerprint: nil)], for: request(kvFingerprint: "turboquant")))
        XCTAssertEqual(
            SessionAdoption.choose(
                [candidate(kvFingerprint: "same")], for: request(kvFingerprint: "same"))?
                .key,
            "openai/s-request:aaa/history",
            "显式同名指纹是兼容态")
    }

    func testBothUnrecordedFingerprintsMatch() {
        // nil == nil: both sides take the base config (default kv), so the same execution config.
        XCTAssertNotNil(SessionAdoption.choose([candidate()], for: request()))
    }

    func testThinkingConfigurationMustMatch() {
        XCTAssertNil(SessionAdoption.choose(
            [candidate(thinkingDisabled: true)], for: request(thinkingDisabled: false)))
        XCTAssertNotNil(SessionAdoption.choose(
            [candidate(thinkingDisabled: true)], for: request(thinkingDisabled: true)))
    }

    func testUnrecordedThinkingConfigurationIsNeverAdoptable() {
        // Unknown ≠ compatible: a legacy record that omits this dimension cannot lend it.
        XCTAssertNil(SessionAdoption.choose(
            [candidate(thinkingDisabled: nil)], for: request(thinkingDisabled: false)))
        XCTAssertNil(SessionAdoption.choose(
            [candidate(thinkingDisabled: nil)], for: request(thinkingDisabled: true)))
    }

    func testInFlightShardIsNeverAnAdoptionCandidate() {
        XCTAssertNil(SessionAdoption.choose(
            [candidate(inFlightRequestId: "req-running")], for: request()))
    }

    func testChoosesMostRecentlyActiveEligibleShard() {
        let older = candidate(
            key: "openai/s-request:old/history",
            lastActivity: Date(timeIntervalSince1970: 1))
        let newer = candidate(
            key: "openai/s-request:new/history",
            lastActivity: Date(timeIntervalSince1970: 2))
        let busy = candidate(
            key: "openai/s-request:busy/history",
            inFlightRequestId: "req-x",
            lastActivity: Date(timeIntervalSince1970: 3))
        XCTAssertEqual(
            SessionAdoption.choose([older, newer, busy], for: request())?.key,
            "openai/s-request:new/history",
            "在合格候选里取最近活跃；在途者即便最新也不选")
    }

    func testNoCandidatesMeansNoAdoption() {
        XCTAssertNil(SessionAdoption.choose([], for: request()))
    }

    func testEligibleKeepsEveryQualifyingShardForAudit() {
        let eligible = SessionAdoption.eligibleCandidates(
            [
                candidate(key: "ok-a"),
                candidate(key: "ok-b", historyCount: 1),
                candidate(key: "too-long", historyCount: 9),
                candidate(key: "busy", inFlightRequestId: "r"),
            ],
            for: request()
        )
        XCTAssertEqual(eligible.map(\.key), ["ok-a", "ok-b"])
    }

    /// Observable criteria for "must be cold": every reason code in `sessionAdoptMiss reasons=`
    /// must map to exactly one criterion and share the same logic as `eligibleCandidates` — else
    /// the E2E "inspected, none eligible" assertion could fork from the real adoption logic.
    func testEligibilityExposesOneReasonPerCandidate() {
        let cases: [(SessionAdoption.Candidate, SessionAdoption.Eligibility)] = [
            (candidate(key: "no-agent", agentId: nil), .unknownAgent),
            (candidate(key: "other-agent", agentId: "agent-b"), .differentAgent),
            (candidate(key: "busy", inFlightRequestId: "r"), .inFlight),
            (candidate(key: "no-thinking", thinkingDisabled: nil), .unknownThinking),
            (candidate(key: "thinking", thinkingDisabled: true), .thinkingMismatch),
            (candidate(key: "fp", kvFingerprint: "turboquant"), .fingerprintMismatch),
            (candidate(key: "long", historyCount: 5), .notShorter),
            (candidate(key: "fork", isStrictPrefix: false), .notStrictPrefix),
            (candidate(key: "ok"), .eligible),
        ]
        for (candidate, expected) in cases {
            XCTAssertEqual(
                SessionAdoption.eligibility(candidate, for: request()), expected,
                candidate.key)
        }
        XCTAssertEqual(
            cases.compactMap { $0.1.reason },
            [
                "unknownAgent", "differentAgent", "inFlight", "unknownThinking",
                "thinkingMismatch", "fpMismatch", "notShorter", "notPrefix",
            ])
        XCTAssertEqual(
            SessionAdoption.eligibleCandidates(cases.map(\.0), for: request()).map(\.key),
            ["ok"], "eligibility 与 eligibleCandidates 必须是同一条判据")
    }

    func testAdoptionPrefixComparisonRunsOnlyAfterCheapEligibilityGates() {
        let req = request()
        var comparisons = 0

        let wrongAgent = candidate(agentId: "other-agent")
        XCTAssertFalse(SessionAdoptionPrefixCheck.isStrictPrefixRequired(
            wrongAgent, for: req
        ) {
            comparisons += 1
            return true
        })
        XCTAssertEqual(comparisons, 0, "agent mismatch must not walk transcript history")

        let inFlight = candidate(inFlightRequestId: "running")
        XCTAssertFalse(SessionAdoptionPrefixCheck.isStrictPrefixRequired(
            inFlight, for: req
        ) {
            comparisons += 1
            return true
        })
        XCTAssertEqual(comparisons, 0, "in-flight candidates must not walk transcript history")

        let tooLong = candidate(historyCount: 5)
        XCTAssertFalse(SessionAdoptionPrefixCheck.isStrictPrefixRequired(
            tooLong, for: req
        ) {
            comparisons += 1
            return true
        })
        XCTAssertEqual(comparisons, 0, "non-shorter history must not be compared")

        // Same shape the production caller feeds the gate: the prefix flag is the
        // false placeholder, so only the remaining cheap gates decide.
        let metadataEligible = candidate(isStrictPrefix: false)
        XCTAssertTrue(SessionAdoptionPrefixCheck.isStrictPrefixRequired(
            metadataEligible, for: req
        ) {
            comparisons += 1
            return true
        })
        XCTAssertEqual(comparisons, 1, "compatible candidates still require exact prefix proof")

        XCTAssertFalse(SessionAdoptionPrefixCheck.isStrictPrefixRequired(
            metadataEligible, for: req
        ) {
            comparisons += 1
            return false
        })
        XCTAssertEqual(comparisons, 2, "a real prefix mismatch remains a rejection")
    }

    // MARK: - Residency byte accounting

    /// Use the real production model's (qwen3_5_moe, 40 layers = 10 full + 30 linear) geometry to
    /// assert the formula: attention 20 480 B/token, state 64 389 120 B/session. Cross-checked
    /// against a real cache array — one production snapshot of the same shape and T
    /// (`~/.simigo/prefix-pool/44eaa202ce92e06d/e4890e3f1b45e353-12.safetensors`, tensor
    /// section measured 271 278 080 B), byte-identical to the reading below.
    func testResidencyMatchesProductionGeometry() throws {
        let modelDir = try makeModelDirectory(config: [
            "model_type": "qwen3_5_moe_text",
            "num_hidden_layers": 40,
            "hidden_size": 2048,
            "num_key_value_heads": 2,
            "head_dim": 256,
            "num_attention_heads": 16,
            "full_attention_interval": 4,
            "linear_num_key_heads": 16,
            "linear_num_value_heads": 32,
            "linear_key_head_dim": 128,
            "linear_value_head_dim": 128,
            "linear_conv_kernel_dim": 4,
            "torch_dtype": "bfloat16",
            "mamba_ssm_dtype": "float32",
        ])
        let residency = try XCTUnwrap(LiveSessionResidency.resolve(modelPath: modelDir))
        XCTAssertEqual(residency.bytesPerToken, 20_480)
        XCTAssertEqual(residency.fixedBytesPerSession, 64_389_120)
        XCTAssertEqual(residency.estimatedBytes(processedTokens: 10_102), 271_278_080,
                       "与同一 T 的真实缓存数组逐字节相等")
        XCTAssertEqual(residency.estimatedBytes(processedTokens: 0),
                       residency.fixedBytesPerSession,
                       "固定状态与上下文长度无关")
        XCTAssertEqual(residency.estimatedBytes(processedTokens: -5),
                       residency.fixedBytesPerSession,
                       "负 token 读数不得放大口径")
    }

    func testResidencyUsesLayerTypesWhenPresent() throws {
        let modelDir = try makeModelDirectory(config: [
            "num_hidden_layers": 4,
            "layer_types": ["full_attention", "linear_attention",
                            "full_attention", "linear_attention"],
            "num_key_value_heads": 8,
            "head_dim": 128,
            "hidden_size": 1024,
            "linear_num_key_heads": 16,
            "linear_num_value_heads": 32,
            "linear_key_head_dim": 128,
            "linear_value_head_dim": 128,
            "linear_conv_kernel_dim": 4,
            "torch_dtype": "bfloat16",
            "mamba_ssm_dtype": "float32",
        ])
        let residency = try XCTUnwrap(LiveSessionResidency.resolve(modelPath: modelDir))
        // 2 attention layers × (K,V) × 8 heads × 128 × 2B
        XCTAssertEqual(residency.bytesPerToken, 2 * 2 * 8 * 128 * 2)
        // 2 state layers × (conv state 3×8192×bf16 + recurrent state 32×128×128×f32)
        XCTAssertEqual(residency.fixedBytesPerSession, 2 * (49_152 + 2_097_152))
    }

    func testPureAttentionModelHasNoFixedState() throws {
        let modelDir = try makeModelDirectory(config: [
            "num_hidden_layers": 48,
            "num_key_value_heads": 8,
            "head_dim": 128,
            "hidden_size": 4096,
            "torch_dtype": "bfloat16",
        ])
        let residency = try XCTUnwrap(LiveSessionResidency.resolve(modelPath: modelDir))
        XCTAssertEqual(residency.bytesPerToken, 48 * 2 * 8 * 128 * 2)
        XCTAssertEqual(residency.fixedBytesPerSession, 0)
    }

    func testCompositeVLMReadsGeometryFromTextConfig() throws {
        let modelDir = try makeModelDirectory(config: [
            "model_type": "qwen3_5_moe",
            "text_config": [
                "num_hidden_layers": 40,
                "num_key_value_heads": 2,
                "head_dim": 256,
                "hidden_size": 2048,
                "full_attention_interval": 4,
                "linear_num_key_heads": 16,
                "linear_num_value_heads": 32,
                "linear_key_head_dim": 128,
                "linear_value_head_dim": 128,
                "linear_conv_kernel_dim": 4,
                "torch_dtype": "bfloat16",
                "mamba_ssm_dtype": "float32",
            ],
        ])
        let residency = try XCTUnwrap(LiveSessionResidency.resolve(modelPath: modelDir))
        XCTAssertEqual(residency.bytesPerToken, 20_480)
        XCTAssertEqual(residency.fixedBytesPerSession, 64_389_120)
    }

    func testMissingGeometryReturnsNilRatherThanAGuess() throws {
        // Stateful layer without GDN fields: skip the byte dimension rather than evict on a guess.
        let modelDir = try makeModelDirectory(config: [
            "num_hidden_layers": 40,
            "num_key_value_heads": 2,
            "head_dim": 256,
            "full_attention_interval": 4,
            "torch_dtype": "bfloat16",
        ])
        XCTAssertNil(LiveSessionResidency.resolve(modelPath: modelDir))
        XCTAssertNil(LiveSessionResidency.resolve(
            modelPath: NSTemporaryDirectory() + "no-such-model-dir-\(UUID().uuidString)"))
    }

    func testHeadDimFallsBackToHiddenOverHeads() throws {
        let modelDir = try makeModelDirectory(config: [
            "num_hidden_layers": 4,
            "num_key_value_heads": 2,
            "num_attention_heads": 8,
            "hidden_size": 1024,
            "torch_dtype": "float16",
        ])
        let residency = try XCTUnwrap(LiveSessionResidency.resolve(modelPath: modelDir))
        XCTAssertEqual(residency.bytesPerToken, 4 * 2 * 2 * (1024 / 8) * 2)
        XCTAssertEqual(residency.fixedBytesPerSession, 0)
    }

    // MARK: - Cap derivation

    func testCeilingIsThePhysicalFormOfTheTwoExistingBudgets() {
        let residency = LiveSessionResidency(bytesPerToken: 20_480, fixedBytesPerSession: 64_389_120)
        let ceiling = LiveSessionResidency.byteBudget(
            residency: residency, override: nil)
        XCTAssertEqual(
            ceiling,
            64_389_120 * RuntimeTuning.sessionLimit
                + 20_480 * RuntimeTuning.warmTokenBudget)
        // Sanity check: the worst case of the existing two budgets (sessionLimit sessions, each
        // warmTokenBudget/sessionLimit tokens) should not trigger the byte cap.
        let worstCaseWithinBudget = residency.estimatedBytes(
            processedTokens: RuntimeTuning.warmTokenBudget / RuntimeTuning.sessionLimit)
            * RuntimeTuning.sessionLimit
        XCTAssertLessThanOrEqual(worstCaseWithinBudget, ceiling)
    }

    func testExplicitOverrideWinsWhenPositive() {
        let residency = LiveSessionResidency(bytesPerToken: 100, fixedBytesPerSession: 200)
        XCTAssertEqual(
            LiveSessionResidency.byteBudget(residency: residency, override: 123_456), 123_456)
        // 0/negative is not "cap at 0" (evicts every turn); fall back to the derived value.
        XCTAssertEqual(
            LiveSessionResidency.byteBudget(residency: residency, override: 0),
            200 * RuntimeTuning.sessionLimit + 100 * RuntimeTuning.warmTokenBudget)
        XCTAssertEqual(
            LiveSessionResidency.byteBudget(residency: residency, override: -1),
            200 * RuntimeTuning.sessionLimit + 100 * RuntimeTuning.warmTokenBudget)
    }

    func testProductionCeilingIsBoundedNotUnbounded() {
        let residency = LiveSessionResidency(bytesPerToken: 20_480, fixedBytesPerSession: 64_389_120)
        let ceiling = LiveSessionResidency.byteBudget(residency: residency, override: nil)
        // Production model (35B-A3B GDN): the cap must be an explainable finite value, clearly
        // below the MLX total memory limit (22 GiB) — live residency must not eat the budget.
        XCTAssertGreaterThan(ceiling, 0)
        XCTAssertLessThan(ceiling, RuntimeTuning.mlxMemoryLimitBytes)
        XCTAssertEqual(ceiling, 2_563_112_960)
        XCTAssertEqual(
            Double(ceiling) / Double(RuntimeTuning.gibibyte), 2.39, accuracy: 0.01,
            "8×固定态 + 100k token×20480 B = 2.39 GiB，全部来自既有常数")
    }

    // MARK: - Cap triggering (eviction choice)

    private func resident(_ key: String, _ tokens: Int, inFlight: Bool = false) -> ResidencyGovernor.Resident {
        let residency = LiveSessionResidency(bytesPerToken: 20_480, fixedBytesPerSession: 64_389_120)
        return ResidencyGovernor.Resident(
            key: key,
            bytes: residency.estimatedBytes(processedTokens: tokens),
            isInFlight: inFlight
        )
    }

    func testCeilingNotExceededReleasesNothing() {
        let residency = LiveSessionResidency(bytesPerToken: 20_480, fixedBytesPerSession: 64_389_120)
        let ceiling = LiveSessionResidency.byteBudget(residency: residency, override: nil)
        let plan = ResidencyGovernor.evictionPlan(
            [resident("a", 5_000), resident("b", 5_000)],
            protectedBytes: residency.estimatedBytes(processedTokens: 5_000),
            ceiling: ceiling
        )
        XCTAssertFalse(plan.fired, "三个小会话远在既有预算内，不得逐出")
    }

    func testCeilingExceededReleasesLeastRecentlyUsedFirst() {
        let residency = LiveSessionResidency(bytesPerToken: 20_480, fixedBytesPerSession: 64_389_120)
        let ceiling = LiveSessionResidency.byteBudget(residency: residency, override: nil)
        // Each 20k-token session = 64 389 120 + 20 000×20 480 = 473 989 120 B.
        // 12 candidates + this turn's 1 = 6 161 858 560 B; to fit back under the 2 563 112 960 B
        // cap at most 5 can stay ⇒ must release the first 8 by LRU.
        let residents = (0..<12).map { resident("s\($0)", 20_000) }
        let plan = ResidencyGovernor.evictionPlan(
            residents,
            protectedBytes: residency.estimatedBytes(processedTokens: 20_000),
            ceiling: ceiling
        )
        XCTAssertEqual(plan.victims, ["s0", "s1", "s2", "s3", "s4", "s5", "s6", "s7"],
                       "按传入的 LRU 顺序释放，回到上限即停手")
        XCTAssertEqual(plan.warmBytesAfter, 5 * 473_989_120)
        XCTAssertLessThanOrEqual(plan.warmBytesAfter, ceiling)
    }

    func testInFlightShardsAreNeverSelectedEvenWhenOverCeiling() {
        let residency = LiveSessionResidency(bytesPerToken: 20_480, fixedBytesPerSession: 64_389_120)
        let ceiling = LiveSessionResidency.byteBudget(residency: residency, override: nil)
        let residents = [
            resident("busy-a", 20_000, inFlight: true),
            resident("idle", 20_000),
            resident("busy-b", 20_000, inFlight: true),
        ]
        let plan = ResidencyGovernor.evictionPlan(
            residents,
            protectedBytes: residency.estimatedBytes(processedTokens: 120_000),
            ceiling: ceiling
        )
        XCTAssertEqual(plan.victims, ["idle"], "在途分片与淘汰隔离")
        XCTAssertGreaterThan(plan.warmBytesAfter, ceiling,
                             "只剩在途者时接受超上限，而不是打掉正在跑的请求")
    }

    func testProtectedShardAloneOverCeilingDoesNotEvictAnything() {
        let residency = LiveSessionResidency(bytesPerToken: 20_480, fixedBytesPerSession: 64_389_120)
        let ceiling = LiveSessionResidency.byteBudget(residency: residency, override: nil)
        let plan = ResidencyGovernor.evictionPlan(
            [],
            protectedBytes: residency.estimatedBytes(processedTokens: 130_000),
            ceiling: ceiling
        )
        XCTAssertFalse(plan.fired, "本轮会话自身超上限时无从逐出，下一轮再按 LRU 结算")
        XCTAssertGreaterThan(plan.warmBytesAfter, ceiling)
    }

    // MARK: - Active protection (owner 2026-11-23: first compute does not evict)

    /// A digest round-trip request lands between two user turns: this turn's key is the digest
    /// shard, the main session is not in flight. The most recently active "other" session = the
    /// main shard, which must be exempt — else each digest admission evicts it when the main
    /// shard is over budget (re-checked 11:51/12:01: two evictions → t19–21 all cold).
    func testActiveProtectionExemptsMostRecentOtherSession() {
        let now = Date()
        let entries = [
            (key: "main-shard", lastActivity: now.addingTimeInterval(-60)),
            (key: "digest-shard", lastActivity: now),
            (key: "idle-old", lastActivity: now.addingTimeInterval(-3600)),
        ]
        XCTAssertEqual(
            SessionEvictionSelection.activeProtectedKey(entries, keeping: "digest-shard"),
            "main-shard",
            "digest 请求为本轮时，刚活跃的主会话必须豁免")
        XCTAssertEqual(
            SessionEvictionSelection.activeProtectedKey(entries, keeping: "main-shard"),
            "digest-shard",
            "用户轮为本轮时主分片已由 keeping 保护，保护位落到次近活跃者")
        XCTAssertNil(
            SessionEvictionSelection.activeProtectedKey(
                [(key: "only", lastActivity: now)], keeping: "only"),
            "无其他会话时无保护对象，超限软容忍")
        XCTAssertNil(SessionEvictionSelection.activeProtectedKey([], keeping: "any"))
    }

    func testDifferentAgentScopeIsNeverAdoptable() {
        // Isolation ruling: different agents never borrow live shards, even if criteria allow.
        XCTAssertNil(SessionAdoption.choose(
            [candidate(agentId: "agent-a")], for: request(agentId: "agent-b")))
        // Unregistered scope = unknown; unknown is not compatible.
        XCTAssertNil(SessionAdoption.choose(
            [candidate(agentId: nil)], for: request(agentId: "default")))
        XCTAssertNotNil(SessionAdoption.choose(
            [candidate(agentId: "agent-a")], for: request(agentId: "agent-a")))
    }

    // MARK: - Adoption scope (between request-level identities only)

    func testAdoptionScopeIsRequestScopedIdentityOnly() throws {
        // When the client sends no session, HTTPServer.makeRequestScopedSessionId mints
        // `<ns>-request:<uuid>` (HTTPServer.swift:2650), a new identity every turn: adoption is
        // allowed only between such identities.
        let minted = try AgentExecutionKey(
            agentId: nil, sessionId: "openai-request:\(UUID().uuidString.lowercased())",
            logicalBranchId: "main")
        XCTAssertTrue(AgentExecutionKey.isRequestScopedSession(minted.storageKey))

        // Two real session windows with stable sessionIds must not lend each other representations
        // (#90 ruling D: cross-session sharing is #92/W2′, not enabled in this window).
        let stable = try AgentExecutionKey(
            agentId: nil, sessionId: "chat-session-42", logicalBranchId: "main")
        XCTAssertFalse(AgentExecutionKey.isRequestScopedSession(stable.storageKey))

        // The criterion is `-request:` (minted shape with a colon), not "name contains request".
        let lookalike = try AgentExecutionKey(
            agentId: nil, sessionId: "user-request-7", logicalBranchId: "main")
        XCTAssertFalse(AgentExecutionKey.isRequestScopedSession(lookalike.storageKey))
    }

    // MARK: - Cancel eviction (#90 C + #134 conditional eviction)

    func testZeroEventCancelOfFreshShardWithoutEvidenceEvictsIt() {
        // Existing semantics kept: created this turn, cancelled before producing any stream
        // event, and no preservation evidence (empty ledger) → poison shard, evict.
        let decision = CancelEviction.decide(
            rawEventCount: 0, reusedSameSession: false, adoptedForeignShard: false,
            retainedLedgerTokens: 0, cacheProcessedTokens: 0)
        XCTAssertEqual(decision, .evictFreshShard)
        XCTAssertEqual(CancelEviction.freshShardMarker, "poisonedSessionEvict",
                       "观测契约不变：标记与既有一致")
    }

    func testProvenRetainedPrefixKeepsMemorySessionResident() {
        // #134: upstream proved the cancelled prefix usable (ledger non-empty, byte-equal to the
        // physical cache count) ⇒ no conviction on zero output; keep it, log separately.
        let decision = CancelEviction.decide(
            rawEventCount: 0, reusedSameSession: false, adoptedForeignShard: false,
            retainedLedgerTokens: 4_096, cacheProcessedTokens: 4_096)
        XCTAssertEqual(decision, .retainProvenPrefix)
    }

    func testLedgerAheadOfPhysicalCacheIsNotProvenRetention() {
        // Ledger larger than cache ⇒ count consistency fails; this prefix has no physical backing.
        XCTAssertEqual(
            CancelEviction.decide(
                rawEventCount: 0, reusedSameSession: false, adoptedForeignShard: false,
                retainedLedgerTokens: 4_096, cacheProcessedTokens: 4_095),
            .evictFreshShard)
    }

    func testCacheProgressWithoutLedgerIsNotProvenRetention() {
        // Cache progressed but ledger empty = residue upstream never proved (exactly the 2026-09-17
        // hang shape) ⇒ evict as before. Zero output is no conviction, but no proof, no stay.
        XCTAssertEqual(
            CancelEviction.decide(
                rawEventCount: 0, reusedSameSession: false, adoptedForeignShard: false,
                retainedLedgerTokens: 0, cacheProcessedTokens: 4_096),
            .evictFreshShard)
        // Read failure (probe records -1) is likewise treated as "no evidence".
        XCTAssertEqual(
            CancelEviction.decide(
                rawEventCount: 0, reusedSameSession: false, adoptedForeignShard: false,
                retainedLedgerTokens: 4_096, cacheProcessedTokens: -1),
            .evictFreshShard)
    }

    func testAdoptedShardIsEvictedOnCancelRegardlessOfEvents() {
        // #90 C: a borrower cannot vouch for someone else's representation ⇒ a mid-run cancel
        // (events > 0) is evicted too, regardless of the zero-event condition.
        XCTAssertEqual(
            CancelEviction.decide(
                rawEventCount: 0, reusedSameSession: true, adoptedForeignShard: true,
                retainedLedgerTokens: 0, cacheProcessedTokens: 0),
            .evictAdoptedShard)
        XCTAssertEqual(
            CancelEviction.decide(
                rawEventCount: 137, reusedSameSession: true, adoptedForeignShard: true,
                retainedLedgerTokens: 0, cacheProcessedTokens: 0),
            .evictAdoptedShard)
        XCTAssertEqual(CancelEviction.adoptedShardMarker, "adoptedCancelEvict")
    }

    func testRetentionEvidenceDoesNotOverrideAdoptionOwnership() {
        // An adopted shard is evicted even with consistent counts: survival criteria must not
        // override ownership criteria (#90 C ruling outranks #134's keep-alive condition).
        XCTAssertEqual(
            CancelEviction.decide(
                rawEventCount: 0, reusedSameSession: true, adoptedForeignShard: true,
                retainedLedgerTokens: 4_096, cacheProcessedTokens: 4_096),
            .evictAdoptedShard)
    }

    func testSameSessionReuseCancelKeepsShardResident() {
        // A reuse turn on the same identity, or a new turn that already produced events: behaviour
        // as before #90; eviction surface not widened (keep-alive only for new + zero events).
        XCTAssertEqual(CancelEviction.decide(
            rawEventCount: 0, reusedSameSession: true, adoptedForeignShard: false,
            retainedLedgerTokens: 0, cacheProcessedTokens: 0), .keepResident)
        XCTAssertEqual(CancelEviction.decide(
            rawEventCount: 42, reusedSameSession: false, adoptedForeignShard: false,
            retainedLedgerTokens: 4_096, cacheProcessedTokens: 4_096), .keepResident)
    }

    // MARK: - A-lever cross-request donor criteria (TrimForkDonor)

    func testDonorAcceptsMetadataPassWithShorterIncoming() {
        // qoder shape: incoming=2 < history=4 → notShorter (history-less clients rewrite fully
        // each turn), metadata all pass + first message equal → donor, hand to engine token-LCP.
        XCTAssertTrue(TrimForkDonor.isDonorEligible(
            candidate(historyCount: 4, isStrictPrefix: false),
            for: request(incomingCount: 2), firstMessageMatches: true))
    }

    func testDonorAcceptsRewrittenPrefix() {
        // Mid-section rewrite → notStrictPrefix, metadata all pass → donor (trim/rebuild is the
        // engine's call; the donor gate does not rule on prefixes).
        XCTAssertTrue(TrimForkDonor.isDonorEligible(
            candidate(historyCount: 4, isStrictPrefix: false),
            for: request(incomingCount: 5), firstMessageMatches: true))
    }

    func testDonorRejectsFirstMessageMismatch() {
        // Different clients' system shards never lend (isolation beats reuse gain).
        XCTAssertFalse(TrimForkDonor.isDonorEligible(
            candidate(historyCount: 4, isStrictPrefix: false),
            for: request(incomingCount: 2), firstMessageMatches: false))
    }

    func testDonorRejectsMetadataIncompatibility() {
        let r = request(incomingCount: 2)
        XCTAssertFalse(TrimForkDonor.isDonorEligible(
            candidate(historyCount: 4, isStrictPrefix: false),
            for: request(incomingCount: 2, agentId: "other"),
            firstMessageMatches: true))
        XCTAssertFalse(TrimForkDonor.isDonorEligible(
            candidate(historyCount: 4, isStrictPrefix: false, inFlightRequestId: "x"),
            for: r, firstMessageMatches: true))
        XCTAssertFalse(TrimForkDonor.isDonorEligible(
            candidate(historyCount: 4, isStrictPrefix: false, kvFingerprint: "other"),
            for: r, firstMessageMatches: true))
        XCTAssertFalse(TrimForkDonor.isDonorEligible(
            candidate(historyCount: 4, isStrictPrefix: false, thinkingDisabled: true),
            for: r, firstMessageMatches: true))
        XCTAssertFalse(TrimForkDonor.isDonorEligible(
            candidate(historyCount: 4, isStrictPrefix: false, agentId: nil),
            for: r, firstMessageMatches: true))
        XCTAssertFalse(TrimForkDonor.isDonorEligible(
            candidate(historyCount: 4, isStrictPrefix: false, thinkingDisabled: nil),
            for: r, firstMessageMatches: true))
    }

    // MARK: - helpers

    private func makeModelDirectory(config: [String: Any]) throws -> String {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("simigo-residency-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let data = try JSONSerialization.data(withJSONObject: config)
        try data.write(to: dir.appendingPathComponent("config.json"))
        return dir.path
    }

}

/// Model-free regression coverage for every LRU eviction dimension.
final class SessionEvictionSelectionTests: XCTestCase {

    private struct Candidate: Equatable {
        let key: String
        let inFlight: Bool
    }

    func testLRUSelectionSkipsInFlightAndPreservesOriginalOrder() {
        var candidates = [
            Candidate(key: "busy-old", inFlight: true),
            Candidate(key: "idle-old", inFlight: false),
            Candidate(key: "busy-new", inFlight: true),
            Candidate(key: "idle-new", inFlight: false),
        ]

        XCTAssertEqual(
            SessionEvictionSelection.takeNextUnprotected(
                &candidates, isInFlight: { $0.inFlight })?.key,
            "idle-old")
        XCTAssertEqual(
            SessionEvictionSelection.takeNextUnprotected(
                &candidates, isInFlight: { $0.inFlight })?.key,
            "idle-new")
        XCTAssertEqual(candidates, [
            Candidate(key: "busy-old", inFlight: true),
            Candidate(key: "busy-new", inFlight: true),
        ])
    }

    func testLRUSelectionStopsWhenOnlyInFlightCandidatesRemain() {
        var candidates = [
            Candidate(key: "busy-a", inFlight: true),
            Candidate(key: "busy-b", inFlight: true),
        ]
        XCTAssertNil(
            SessionEvictionSelection.takeNextUnprotected(
                &candidates, isInFlight: { $0.inFlight }))
        XCTAssertEqual(candidates.count, 2)
    }

    func testFinalRemovalMustRecheckCurrentInFlightState() {
        XCTAssertTrue(SessionEvictionSelection.isEvictable(inFlightRequestId: nil))
        XCTAssertFalse(
            SessionEvictionSelection.isEvictable(inFlightRequestId: "request-running"))
    }
}


/// Model-free regression coverage for lifecycle operation lease ownership.
final class SessionOperationLeaseTests: XCTestCase {

    func testOnlyUnownedSessionCanBeClaimed() {
        XCTAssertTrue(SessionOperationLease.canAcquire(currentOwner: nil))
        XCTAssertFalse(SessionOperationLease.canAcquire(currentOwner: "request-running"))
        XCTAssertFalse(SessionOperationLease.canAcquire(currentOwner: "fork-operation"))
    }

    func testReleaseOnlyClearsTheMatchingOperationOwner() {
        XCTAssertNil(SessionOperationLease.releasing(
            currentOwner: "save-operation", operationID: "save-operation"))
        XCTAssertEqual(
            SessionOperationLease.releasing(
                currentOwner: "newer-generation", operationID: "stale-save"),
            "newer-generation")
        XCTAssertNil(SessionOperationLease.releasing(
            currentOwner: nil, operationID: "already-released"))
    }
}


private actor SessionGateTestLatch {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var isOpen: Bool { opened }

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        guard !opened else { return }
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private enum SessionGateTestError: Error {
    case expected
}

final class SessionGenerationGateQuiescenceTests: XCTestCase {

    func testQuiescenceDrainsKeyedAndUnkeyedOperationsThenReopens() async throws {
        let gate = SessionGenerationGate()
        let keyedKey = try AgentExecutionKey(
            agentId: "gate-test", sessionId: "keyed", logicalBranchId: "main")
        let laterKey = try AgentExecutionKey(
            agentId: "gate-test", sessionId: "later", logicalBranchId: "main")
        let keyedStarted = SessionGateTestLatch()
        let keyedRelease = SessionGateTestLatch()
        let readerStarted = SessionGateTestLatch()
        let readerRelease = SessionGateTestLatch()
        let drainFinished = SessionGateTestLatch()

        let keyedTask = Task {
            try await gate.withExclusive(keyedKey) {
                await keyedStarted.open()
                await keyedRelease.wait()
                return 11
            }
        }
        let readerTask = Task {
            try await gate.withUnkeyedOperation {
                await readerStarted.open()
                await readerRelease.wait()
                return 22
            }
        }
        await keyedStarted.wait()
        await readerStarted.wait()

        await gate.beginQuiescence()
        do {
            _ = try await gate.withExclusive(laterKey) { 33 }
            XCTFail("new operations must be rejected during quiescence")
        } catch is CancellationError {
            // Expected.
        }

        let drainTask = Task {
            await gate.awaitDrain()
            await drainFinished.open()
        }
        let drainedTooEarly = await drainFinished.isOpen
        XCTAssertFalse(drainedTooEarly)

        await keyedRelease.open()
        let keyedResult = try await keyedTask.value
        XCTAssertEqual(keyedResult, 11)
        let drainedWithReaderActive = await drainFinished.isOpen
        XCTAssertFalse(drainedWithReaderActive)

        await readerRelease.open()
        let readerResult = try await readerTask.value
        XCTAssertEqual(readerResult, 22)
        await drainTask.value
        let didDrain = await drainFinished.isOpen
        XCTAssertTrue(didDrain)

        await gate.endQuiescence()
        let reopenedKeyedResult = try await gate.withExclusive(laterKey) { 44 }
        XCTAssertEqual(reopenedKeyedResult, 44)
        let reopenedReaderResult = try await gate.withUnkeyedOperation { 55 }
        XCTAssertEqual(reopenedReaderResult, 55)
    }

    private func waitForQueuedWaiter(
        _ gate: SessionGenerationGate,
        key: AgentExecutionKey
    ) async -> Bool {
        // Bounded polling gives the actor/executor time to schedule the waiter,
        // while ensuring a regression reports a failure instead of hanging the test.
        for _ in 0..<300 {
            if await gate.queuedWaiterCount(for: key) > 0 {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await gate.queuedWaiterCount(for: key) > 0
    }

    func testQuiescenceDrainsPreviouslyQueuedSingleKeyOperation() async throws {
        let gate = SessionGenerationGate()
        let key = try AgentExecutionKey(
            agentId: "gate-test", sessionId: "queued-single", logicalBranchId: "main")
        let started = SessionGateTestLatch()
        let release = SessionGateTestLatch()

        let holder = Task {
            try await gate.withExclusive(key) {
                await started.open()
                await release.wait()
            }
        }
        await started.wait()
        let queued = Task { () -> Bool in
            do {
                return try await gate.withExclusive(key) { true }
            } catch {
                return false
            }
        }
        let didQueue = await waitForQueuedWaiter(gate, key: key)
        let waiters = await gate.queuedWaiterCount(for: key)

        await gate.beginQuiescence()
        await release.open()
        let queuedSucceeded = await queued.value
        try await holder.value
        await gate.awaitDrain()
        await gate.endQuiescence()

        XCTAssertTrue(didQueue, "queued operation did not reach the gate before quiescence")
        XCTAssertEqual(waiters, 1)
        XCTAssertTrue(queuedSucceeded, "pre-admitted operation must finish during quiescence")
        let reopened = try await gate.withExclusive(key) { true }
        XCTAssertTrue(reopened)
    }

    func testQuiescenceFinishesAdmittedMultiKeyTransactionWaitingForSecondKey() async throws {
        let gate = SessionGenerationGate()
        let first = try AgentExecutionKey(
            agentId: "gate-test", sessionId: "queued-multi", logicalBranchId: "a")
        let second = try AgentExecutionKey(
            agentId: "gate-test", sessionId: "queued-multi", logicalBranchId: "b")
        let ordered = [first, second].sorted { $0.storageKey < $1.storageKey }
        let heldKey = ordered[1]
        let holderStarted = SessionGateTestLatch()
        let releaseHolder = SessionGateTestLatch()

        let holder = Task {
            try await gate.withExclusive(heldKey) {
                await holderStarted.open()
                await releaseHolder.wait()
            }
        }
        await holderStarted.wait()

        let transaction = Task { () -> Bool in
            do {
                return try await gate.withExclusive(ordered) { true }
            } catch {
                return false
            }
        }
        let didQueue = await waitForQueuedWaiter(gate, key: heldKey)
        let waiters = await gate.queuedWaiterCount(for: heldKey)

        // A waiter on ordered[1] proves the transaction already owns ordered[0].
        // The barrier must drain this partially acquired transaction as a unit.
        await gate.beginQuiescence()
        await releaseHolder.open()
        let transactionSucceeded = await transaction.value
        try await holder.value
        await gate.awaitDrain()
        await gate.endQuiescence()

        XCTAssertTrue(didQueue, "multi-key transaction never queued for its second key")
        XCTAssertEqual(waiters, 1)
        XCTAssertTrue(transactionSucceeded, "admitted multi-key transaction was cancelled by quiescence")
        let reopened = try await gate.withExclusive(ordered) { true }
        XCTAssertTrue(reopened)
    }

    func testShutdownDrainsPreviouslyAdmittedMultiKeyTransaction() async throws {
        let gate = SessionGenerationGate()
        let first = try AgentExecutionKey(
            agentId: "gate-test", sessionId: "shutdown-multi", logicalBranchId: "a")
        let second = try AgentExecutionKey(
            agentId: "gate-test", sessionId: "shutdown-multi", logicalBranchId: "b")
        let ordered = [first, second].sorted { $0.storageKey < $1.storageKey }
        let heldKey = ordered[1]
        let holderStarted = SessionGateTestLatch()
        let releaseHolder = SessionGateTestLatch()

        let holder = Task {
            try await gate.withExclusive(heldKey) {
                await holderStarted.open()
                await releaseHolder.wait()
            }
        }
        await holderStarted.wait()

        let transaction = Task { () -> Bool in
            do {
                return try await gate.withExclusive(ordered) { true }
            } catch {
                return false
            }
        }
        let didQueue = await waitForQueuedWaiter(gate, key: heldKey)
        let waiters = await gate.queuedWaiterCount(for: heldKey)

        await gate.beginShutdown()
        do {
            _ = try await gate.withExclusive(try AgentExecutionKey(
                agentId: "gate-test", sessionId: "shutdown-new", logicalBranchId: "main"
            )) { true }
            XCTFail("shutdown must reject new transactions")
        } catch is CancellationError {
            // Expected.
        }

        await releaseHolder.open()
        let transactionSucceeded = await transaction.value
        try await holder.value
        await gate.awaitDrain()

        XCTAssertTrue(didQueue, "multi-key transaction never queued before shutdown")
        XCTAssertEqual(waiters, 1)
        XCTAssertTrue(transactionSucceeded, "shutdown cancelled an already-admitted transaction")
    }

    func testQuiescenceReopensAdmissionWhenLifecycleOperationThrows() async throws {
        let gate = SessionGenerationGate()
        let key = try AgentExecutionKey(
            agentId: "gate-test", sessionId: "after-error", logicalBranchId: "main")

        do {
            let _: Int = try await gate.withQuiescence {
                throw SessionGateTestError.expected
            }
            XCTFail("expected lifecycle operation error")
        } catch is SessionGateTestError {
            // Expected: withQuiescence must reopen the barrier on every exit.
        }

        let value = try await gate.withExclusive(key) { 66 }
        XCTAssertEqual(value, 66)
    }
}


final class SessionGenerationAdmissionTests: XCTestCase {

    func testSuspendedRuntimeCanAdmitRequestForAutomaticResume() {
        // isRunning stays true while suspended; ensureLoaded() owns the resume.
        XCTAssertTrue(SessionGenerationAdmission.allows(
            isRunning: true, isSuspending: false))
    }

    func testSuspendingAndStoppedRuntimeRejectNewGeneration() {
        XCTAssertFalse(SessionGenerationAdmission.allows(
            isRunning: true, isSuspending: true))
        XCTAssertFalse(SessionGenerationAdmission.allows(
            isRunning: false, isSuspending: false))
    }
}


/// Global MLX buffers are retained for ordinary count-only LRU, but reclaimed
/// when either independently measured pressure dimension requires it.
final class SessionEvictionCacheReclaimTests: XCTestCase {

    func testCountOnlyEvictionRetainsGlobalMLXCache() {
        XCTAssertFalse(SessionEvictionCacheReclaim.shouldPurgeGlobalCache(
            swapPressure: false, residencyPressure: false))
    }

    func testSwapPressureTriggersGlobalCacheReclaim() {
        XCTAssertTrue(SessionEvictionCacheReclaim.shouldPurgeGlobalCache(
            swapPressure: true, residencyPressure: false))
    }

    func testResidencyBudgetPressureTriggersGlobalCacheReclaim() {
        XCTAssertTrue(SessionEvictionCacheReclaim.shouldPurgeGlobalCache(
            swapPressure: false, residencyPressure: true))
    }

    func testEitherPressureDimensionIsSufficient() {
        XCTAssertTrue(SessionEvictionCacheReclaim.shouldPurgeGlobalCache(
            swapPressure: true, residencyPressure: true))
    }

    func testPressureReasonIsAbsentWithoutPressure() {
        XCTAssertNil(SessionEvictionCacheReclaim.pressureReason(
            swapPressure: false, residencyPressure: false))
    }

    func testPressureReasonIdentifiesTheTriggerAndPrefersSwap() {
        XCTAssertEqual(SessionEvictionCacheReclaim.pressureReason(
            swapPressure: true, residencyPressure: false), "swap_pressure")
        XCTAssertEqual(SessionEvictionCacheReclaim.pressureReason(
            swapPressure: false, residencyPressure: true), "residency_pressure")
        XCTAssertEqual(SessionEvictionCacheReclaim.pressureReason(
            swapPressure: true, residencyPressure: true), "swap_pressure")
    }
}


/// Pressure-aware early suspend (owner plan B): the keep-warm window collapses
/// to the pressure window only while the OS reports warning/critical pressure.
final class SessionPressureSuspendTests: XCTestCase {

    func testNormalPressureKeepsTheBaseWindow() {
        XCTAssertEqual(
            NativeMLX.suspendIdleThreshold(base: 240, pressureLevel: 1), 240)
        XCTAssertEqual(
            NativeMLX.suspendIdleThreshold(base: 120, pressureLevel: 0), 120)
    }

    func testWarningAndCriticalPressureShrinkTheWindow() {
        XCTAssertEqual(
            NativeMLX.suspendIdleThreshold(base: 240, pressureLevel: 2),
            RuntimeTuning.pressureSuspendIdleSeconds)
        XCTAssertEqual(
            NativeMLX.suspendIdleThreshold(base: 120, pressureLevel: 4),
            RuntimeTuning.pressureSuspendIdleSeconds)
    }

    func testPressureNeverExtendsAShorterWindow() {
        XCTAssertEqual(
            NativeMLX.suspendIdleThreshold(base: 10, pressureLevel: 4), 10)
    }
}
