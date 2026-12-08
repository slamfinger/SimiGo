import Foundation
import MLX
import MLXLMCommon
import SimiGo2Experimental
import SimiGoRuntimeContract

/// Prefix pool coordinator: cross-session content-addressed KV sharing
/// sits at the seam of the product's daily path.
///
/// Architecture terminology boundary: poolHit / poolBind / poolTokenHit prove
/// **Representation Reuse** — a cross-session existing prefix representation is
/// found and consumed without recomputation — not **Execution-State Fork**,
/// where parent and child bind the same Representation at a fork point.
/// The two terms must not be conflated: the Branch API's fork remains a
/// branch checkpoint fork. Shared-prefix economics is carried by the admission
/// layer; forkSessionBranch keeps checkpoint-fork semantics and never becomes
/// poolBind.
///
/// Ownership/lifecycle: after poolBind, in-memory KV belongs **exclusively** to
/// the consuming ChatSession (independent disk-materialized copy; the pool
/// never holds live memory); the pool owns only disk artifact + declaration
/// registration. Memory = session LRU / warmTokenBudget / session.clear;
/// registration = pool LRU (logical-token + physical-byte budgets; exceeding
/// either evicts and deletes the disk artifact, leaving live sessions untouched).
/// ExecutionBindingRegistry: deleteSessionBranch detaches; forkSessionBranch
/// registers only the child binding, never supersedes the parent.
///
/// Semantics: logical sessions consume physical KV by content, not by
/// session identity. Three-step chain, reconciled at every step:
///   admission  stored boundary hash == chain hash from incoming stream (pool core)
///   load       sidecar declaration == entry declaration (adapter; mismatch
///              deletes the entry and throws loudly — never resumes silently)
///   export     turn end registers processed stream + KV snapshot as new boundary
///
/// Priority: same-session live reuse (the cacheEff=1.00 healthy path) always
/// comes first; the pool catches only cold rebuilds after key change/restart.
nonisolated final class NativeMLXPrefixPool: @unchecked Sendable {
    static let shared = NativeMLXPrefixPool()

    private let lock = NSLock()
    private var store: PrefixSnapshotStore?
    private var rescanned = false
    /// FORK-3 step-9 wiring: the REAL holder of Execution↔Representation
    /// bindings on the daily path. Process-lifetime by design — bindings are
    /// execution-scoped runtime state; the pool store persists, the registry
    /// does not (a restored session re-binds on its poolBind).
    let bindings = ExecutionBindingRegistry()

    // MARK: - Structured pool ledger

    /// Structured record of pool events: the `[MLX] poolHit/poolBind/...` text
    /// lines are human-facing evidence; acceptance must assert which boundary
    /// exported/hit/aborted this turn by reading these typed records, not by
    /// parsing log text. Log format and denoising can change; verdicts cannot.
    enum PoolEventKind: String, Sendable {
        case export
        case exportFailed
        case tokenExport
        case tokenExportFailed
        case bind
        case bindFailed
        case hit
        case tokenHit
        case tokenHitRejected
        case capture
        case captureSkip
        case captureRejected
        case captureRefused
        case captureFailed
    }

    struct PoolEvent: Sendable {
        let seq: Int
        let at: Date
        let kind: PoolEventKind
        /// Session traceKey (such as `child/main`); `-` when there is no session.
        let session: String
        /// Boundary token count (export/capture/tokenHit); 0 for message-level events.
        let tokens: Int
        /// Message count covered by a message-level event; 0 for token-level events.
        let messages: Int
        /// Failure reason / supplemental note; empty on the success path.
        let detail: String
    }

    private var poolEvents: [PoolEvent] = []
    private var poolEventSeq = 0
    /// Keep only recent entries: acceptance cares about this turn, not long-term history.
    private static let poolEventWindow = 128

    /// Record a pool event. Caller holds `lock` or holds none (see `note`).
    private func appendLocked(_ event: PoolEvent) {
        poolEvents.append(event)
        if poolEvents.count > Self.poolEventWindow {
            poolEvents.removeFirst(poolEvents.count - Self.poolEventWindow)
        }
    }

    /// Record a pool event (takes the lock itself).
    func note(
        _ kind: PoolEventKind, session: String = "-", tokens: Int = 0,
        messages: Int = 0, detail: String = ""
    ) {
        lock.lock()
        poolEventSeq += 1
        appendLocked(
            PoolEvent(
                seq: poolEventSeq, at: Date(), kind: kind, session: session,
                tokens: tokens, messages: messages, detail: detail))
        lock.unlock()
    }

    /// Current cursor. Events that happen later have a greater `seq`.
    func eventCursor() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return poolEventSeq
    }

    /// Events after the cursor (within the window), in occurrence order.
    func events(after cursor: Int) -> [PoolEvent] {
        lock.lock()
        defer { lock.unlock() }
        return poolEvents.filter { $0.seq > cursor }
    }

    /// Testing/acceptance: clears the in-memory archive; the pool's persistent state lives on disk and stays untouched.
    func resetEventLedger() {
        lock.lock()
        poolEvents.removeAll()
        poolEventSeq = 0
        lock.unlock()
    }

    /// Deterministic Ref derivation for a pool boundary (R-I1): the entry's
    /// own chain hash is the content claim; message-level boundaries use the
    /// message-chain position as boundLength so the exporting parent and the
    /// binding child derive the IDENTICAL Ref from the same entry.
    static func representationRef(
        namespace: PrefixPoolNamespace, boundaryHash: UInt64, boundLength: Int,
        contentDigest: String
    ) -> RepresentationRef {
        RepresentationRef(
            kind: .prefixSnapshot,
            modelIdentity: namespace.modelID,
            kvLayoutIdentity: namespace.kvFingerprint,
            renderIdentity: "chat-daily",
            contentHash: boundaryHash,
            boundLength: boundLength,
            contentDigest: contentDigest)
    }
    /// Token-boundary deduplication is derived from the authoritative pool
    /// registration at export time. A local shadow set would outlive LRU/byte
    /// eviction and suppress a later re-export after the artifact had vanished.
    /// Error signature of the last token-boundary export failure: one capability
    /// state reports its first aggregate failure once; the signature re-arms when
    /// the error set changes or a success flips the capability state. The
    /// negative-capability cache reuses this signature.
    private var exportFailureSignature: String?

    /// The namespace is for PHYSICAL KV compatibility only. Producer/model identity
    /// remains provenance for semantic Information-Space result reuse; it is added
    /// here solely because a KV tensor cannot cross weight or tokenizer content.
    /// An unnamed engine has no safe physical namespace and therefore gets no pool.
    static func namespace(
        modelID: String, kvFingerprint: String?, thinkingDisabled: Bool,
        engineIdentity: SettlementIdentityBinding.Identity
    ) -> PrefixPoolNamespace? {
        guard engineIdentity.isSpecified else { return nil }
        let physicalIdentity = SettlementIdentityBinding.digest(
            engineIdentity.model + "\u{1f}" + engineIdentity.tokenizer)
        return PrefixPoolNamespace(
            modelID: modelID,
            kvFingerprint: (kvFingerprint ?? "none")
                + "|think:" + (thinkingDisabled ? "0" : "1")
                + "|physical:" + physicalIdentity)
    }

    func makeStore() -> PrefixSnapshotStore {
        lock.lock()
        defer { lock.unlock() }
        if let store { return store }
        let root = RuntimeCachePaths.prefixPoolRoot
        let store = PrefixSnapshotStore(
            root: root, pool: ExecutionStatePrefixPool(
                tokenBudget: RuntimeTuning.prefixPoolTokenBudget,
                physicalByteBudget: RuntimeTuning.prefixPoolPhysicalByteBudget))
        self.store = store
        // Restart warm: disk boundaries are re-registered into the pool. Registration
        // is declarative — admission recomputes over the incoming message stream, so a
        // bad declaration can only miss.
        if let count = try? store.rescan() {
            RuntimeTraceLogger.shared.trace("[MLX] poolRescan entries=\(count)")
        }
        return store
    }

    /// Pre-rebuild pool lookup; hit spans tokenCount/PrefixMessageChain.wordsPerMessage
    func admit(
        modelID: String, kvFingerprint: String?, thinkingDisabled: Bool,
        engineIdentity: SettlementIdentityBinding.Identity,
        incoming: [(role: String, content: String)]
    ) -> PrefixAdmission? {
        guard RuntimeTuning.prefixPoolEnabled,
            let namespace = Self.namespace(
                modelID: modelID, kvFingerprint: kvFingerprint,
                thinkingDisabled: thinkingDisabled, engineIdentity: engineIdentity)
        else { return nil }
        let store = makeStore()
        let result = store.pool.admit(
            namespace: namespace, promptTokens: PrefixMessageChain.stream(incoming),
            domain: .messageSequence)
        if result != nil {
            note(.hit, messages: result!.entry.tokenCount / PrefixMessageChain.wordsPerMessage)
            RuntimeTraceLogger.shared.trace(
                "[MLX] poolHit messages=\(result!.entry.tokenCount / PrefixMessageChain.wordsPerMessage)")
        }
        return result
    }

    /// Hit loading: adapter reconciles the sidecar; failure throws, entry self-heals.
    func load(_ admission: PrefixAdmission) async throws -> PromptCacheSnapshot {
        try await makeStore().load(admission)
    }

    /// Installs the token-level prefix lookup hook; called once at model load.
    ///
    /// Order: memory pool first, disk pool fallback; each answers a different question:
    ///   memory pool = continuation of the same unfinished execution: the prefix
    ///     boundary the engine proved at a cancelled turn, adopted only on verbatim
    ///     ES identity match (see `PrefixMemoryPool`);
    ///   disk pool = settled cross-execution reuse: pool reconciliation (token chain)
    ///     → sidecar reconciliation → snapshot load; any failure self-heals to nil.
    /// The hook is a physical token-prefix cache lookup, not an ES/IS binding restore:
    /// it never calls `checkBindAuthority`, and a hit means only that the physical
    /// prefix cache matched — no continuation binding authority, and never sole
    /// evidence for a governed artifact restore (physical identity isolation and
    /// prefix-match conditions still apply). ES/IS semantic binding stays with the
    /// message-level admission/binding path (see `NativeMLX`). With both pools off
    /// the hook stays nil ⇒ upstream `.prefillAll` prefills in full, byte-identical.
    ///
    /// Fingerprint of the namespace-binding base config; sessions with non-base
    /// kvSettings are never exported or captured; cross-plan mis-install impossible.
    func installHook(
        modelID: String, kvFingerprint: String?, thinkingDisabled: Bool,
        engineIdentity: SettlementIdentityBinding.Identity
    ) {
        // The memory pool's governed adopt path reads this identity at bind time;
        // it is the same re-derived model+tokenizer identity the disk bind site is
        // handed per call, recorded once for the resident model.
        PrefixMemoryPool.shared.setEngineIdentity(engineIdentity)
        let diskEnabled = RuntimeTuning.prefixPoolEnabled
        guard diskEnabled || RuntimeTuning.prefixMemoryPoolEnabled else { return }
        guard let namespace = Self.namespace(
            modelID: modelID, kvFingerprint: kvFingerprint,
            thinkingDisabled: thinkingDisabled, engineIdentity: engineIdentity)
        else {
            lock.withLock { installedNamespace = nil }
            ChatSession.crossSessionPrefixLookup = nil
            RuntimeTraceLogger.shared.trace("[MLX] prefixPoolDisabled reason=physicalIdentityAbsent")
            return
        }
        lock.withLock { installedNamespace = namespace }
        ChatSession.crossSessionPrefixLookup = { [weak self] promptTokenIds in
            guard let self else { return nil }
            if let hit = PrefixMemoryPool.shared.adopt(
                promptTokenIds: promptTokenIds, namespace: namespace)
            {
                return (hit.snapshot, hit.matchedTokenCount)
            }
            guard diskEnabled,
                let admission = self.makeStore().pool.admit(
                    namespace: namespace, promptTokens: promptTokenIds)
            else { return nil }
            do {
                let snapshot = try self.makeStore().loadSync(admission)
                self.note(.tokenHit, tokens: admission.entry.tokenCount)
                RuntimeTraceLogger.shared.trace(
                    "[MLX] poolTokenHit tokens=\(admission.entry.tokenCount)")
                return (snapshot, admission.entry.tokenCount)
            } catch {
                self.note(.tokenHitRejected, detail: String(describing: error))
                RuntimeTraceLogger.shared.trace(
                    "[MLX] poolTokenHitRejected err=\(String(describing: error))")
                return nil
            }
        }
    }

    /// Base-config namespace at install time; capture accepts only equal sessions.
    private var installedNamespace: PrefixPoolNamespace?

    /// Boundary capture at the cancel point; only the engine's own proof may enter.
    ///
    /// Must be called before eviction (`session.clear()`).
    /// `interruptedPrefixBoundary()` throws a typed error when it cannot prove a
    /// boundary; here the reason is only recorded as one `memPoolCaptureRefused`
    /// line — objects still in the physical cache are never recovery evidence.
    /// Returns the token count actually booked (0 = none booked) for the caller.
    func captureInterruptedPrefix(
        _ session: ChatSession,
        modelID: String, kvFingerprint: String?, thinkingDisabled: Bool,
        engineIdentity: SettlementIdentityBinding.Identity,
        esStateID: String?, traceKey: String
    ) async -> Int {
        guard RuntimeTuning.prefixMemoryPoolEnabled,
            let namespace = Self.namespace(
                modelID: modelID, kvFingerprint: kvFingerprint,
                thinkingDisabled: thinkingDisabled, engineIdentity: engineIdentity)
        else { return 0 }
        guard lock.withLock({ installedNamespace }) == namespace else {
            note(.captureSkip, session: traceKey, detail: "notBaseNamespace")
            RuntimeTraceLogger.shared.trace(
                "[MLX] memPoolCaptureSkip session=\(traceKey) reason=notBaseNamespace")
            return 0
        }
        do {
            let boundary = try await session.interruptedPrefixBoundary()
            // installHook may swap the namespace while the boundary is being
            // proven. Booking under the one captured before the await would put
            // this runtime's entry where the next model looks for its own.
            guard lock.withLock({ installedNamespace }) == namespace else {
                note(.captureSkip, session: traceKey, detail: "namespaceReplaced")
                RuntimeTraceLogger.shared.trace(
                    "[MLX] memPoolCaptureSkip session=\(traceKey) reason=namespaceReplaced")
                return 0
            }
            guard let entry = PrefixMemoryPool.shared.capture(
                boundary, namespace: namespace, esStateID: esStateID)
            else {
                note(.captureRejected, session: traceKey, tokens: boundary.tokenCount)
                RuntimeTraceLogger.shared.trace(
                    "[MLX] memPoolCaptureRejected session=\(traceKey)"
                        + " tokens=\(boundary.tokenCount) bytes=\(boundary.bytes)")
                return 0
            }
            note(
                .capture, session: traceKey, tokens: boundary.tokenCount,
                detail: esStateID ?? "-")
            RuntimeTraceLogger.shared.trace(
                "[MLX] memPoolCapture session=\(traceKey) tokens=\(boundary.tokenCount)"
                    + " bytes=\(boundary.bytes)"
                    + " layers=\(boundary.attentionLayerCount)a/\(boundary.recurrentLayerCount)r"
                    + " es=\(esStateID.map { String($0.suffix(12)) } ?? "-")")
            return entry.tokenCount
        } catch let error as ChatSession.InterruptedPrefixBoundaryError {
            // Not recoverable: log the reason, never fake a PASS, keep the eviction.
            note(.captureRefused, session: traceKey, detail: error.description)
            RuntimeTraceLogger.shared.trace(
                "[MLX] memPoolCaptureRefused session=\(traceKey) reason=\(error.description)")
            return 0
        } catch {
            note(.captureFailed, session: traceKey, detail: String(describing: error))
            RuntimeTraceLogger.shared.trace(
                "[MLX] memPoolCaptureFailed session=\(traceKey) err=\(String(describing: error))")
            return 0
        }
    }

    /// Turn-end token-boundary export: full set plus a 2048 grid, best-effort;
    /// boundaries already exported are never rewritten.
    func exportTokenBoundaries(
        modelID: String, kvFingerprint: String?, thinkingDisabled: Bool,
        engineIdentity: SettlementIdentityBinding.Identity,
        tokenIds: [Int], session: ChatSession
    ) async {
        guard RuntimeTuning.prefixPoolEnabled, tokenIds.count > 2048,
            let namespace = Self.namespace(
                modelID: modelID, kvFingerprint: kvFingerprint,
                thinkingDisabled: thinkingDisabled, engineIdentity: engineIdentity)
        else { return }
        let store = makeStore()
        var boundaries: [Int] = [tokenIds.count]
        var grid = 2048
        while grid < tokenIds.count {
            boundaries.append(grid)
            grid += 2048
        }
        // One cumulative pass computes chain hashes for every prefix position; each
        // boundary then reads its value from the table. Slicing and re-hashing per
        // boundary is quadratic in depth and repays the full cost every turn on a
        // stable session, so slices are built only for not-yet-exported boundaries
        // (the input to store.export). cumulative[i] = hash(tokens[0...i]) equals
        // PrefixChain.hash(tokens[0..<count]) for each boundary
        // (PrefixBoundaryHashEquivalenceTests locks the equivalence); dedup keys,
        // grid, pool semantics and telemetry are unchanged.
        let cumulative = PrefixChain.cumulative(tokenIds)
        // Failures aggregate: per-boundary errors accumulate; at turn end the error-set
        // signature decides whether a single line is emitted, so the same capability
        // state is not re-reported and a changed signature or success re-arms it.
        var failedCounts: [Int] = []
        var failedErrs: Set<String> = []
        for count in boundaries {
            let hash = cumulative[count - 1]
            let slice = Array(tokenIds[..<count])
            let contentDigest = PrefixChain.contentDigest(slice, domain: .tokenIDs)
            // The pool is the source of truth: only skip a boundary while its
            // exact registration is still resident. Eviction, replacement or
            // fail-closed artifact removal therefore makes it exportable again.
            guard !store.pool.contains(
                namespace: namespace, tokenCount: count, boundaryHash: hash,
                domain: .tokenIDs, contentDigest: contentDigest)
            else { continue }
            do {
                _ = try await store.export(
                    namespace: namespace, tokens: slice, domain: .tokenIDs
                ) { url in
                    try await session.savePrefixSnapshot(to: url, upTo: count)
                }
                note(.tokenExport, tokens: count)
                RuntimeTraceLogger.shared.trace(
                    "[MLX] poolTokenExport tokens=\(count)")
            } catch {
                failedCounts.append(count)
                failedErrs.insert(String(describing: error))
            }
        }
        if failedCounts.isEmpty {
            lock.withLock { exportFailureSignature = nil }
        } else {
            let signature = failedErrs.sorted().joined(separator: " | ")
            let alreadyReported = lock.withLock {
                let alreadyReported = exportFailureSignature == signature
                exportFailureSignature = signature
                return alreadyReported
            }
            if !alreadyReported {
                note(
                    .tokenExportFailed, tokens: failedCounts.min() ?? 0,
                    detail: signature)
                // first/last ascend by boundary value: boundaries starts with the full
                // set, but attempt order is not ascending — never infer order from it.
                RuntimeTraceLogger.shared.trace(
                    "[MLX] poolTokenExportFailed count=\(failedCounts.count)"
                        + " first=\(failedCounts.min() ?? 0) last=\(failedCounts.max() ?? 0)"
                        + " err=\(failedErrs.sorted().first ?? "-")"
                        + (failedErrs.count > 1 ? " errs=\(failedErrs.count)" : ""))
            }
        }
    }
    func export(
        modelID: String, kvFingerprint: String?, thinkingDisabled: Bool,
        engineIdentity: SettlementIdentityBinding.Identity,
        executionID: String, branchID: String?,
        history: [(role: String, content: String)],
        save: @escaping (URL) async throws -> Void
    ) async -> PrefixPoolEntry? {
        guard RuntimeTuning.prefixPoolEnabled,
            let namespace = Self.namespace(
                modelID: modelID, kvFingerprint: kvFingerprint,
                thinkingDisabled: thinkingDisabled, engineIdentity: engineIdentity)
        else { return nil }
        let store = makeStore()
        do {
            let entry = try await store.export(
                namespace: namespace, tokens: PrefixMessageChain.stream(history),
                domain: .messageSequence, write: save)
            let ref = Self.representationRef(
                namespace: namespace, boundaryHash: entry.boundaryHash,
                boundLength: entry.tokenCount, contentDigest: entry.contentDigest)
            // Each bind call increments generation monotonically; `bindingGen` is
            // meaningful only at restore (poolBind) and fork sites, so turn-end
            // rebind rows must not carry it. Binding state lives in the registry.
            _ = bindings.bind(
                executionID: executionID, runtimeAddress: "live:\(executionID)", ref: ref)
            // Write side: register this round's exported representation per logical
            // branch for settlement, which runs after generate returns. This export is
            // awaited, so settlement reads only this round. The registration declares
            // content: model, KV fingerprint, boundary length, chain hash; digest only.
            if let branchID {
                rememberRepresentation(
                    SettlementKVBinding.Representation(
                        modelID: namespace.modelID,
                        kvFingerprint: namespace.kvFingerprint,
                        tokenCount: entry.tokenCount,
                        boundaryHash: entry.boundaryHash,
                        contentDigest: entry.contentDigest),
                    forBranch: branchID)
            }
            RuntimeTraceLogger.shared.trace(
                "[MLX] poolExport messages=\(entry.tokenCount / PrefixMessageChain.wordsPerMessage) "
                    + "refHash=\(String(entry.boundaryHash, radix: 16))")
            note(
                .export, session: branchID ?? "-", tokens: entry.tokenCount,
                messages: entry.tokenCount / PrefixMessageChain.wordsPerMessage,
                detail: String(entry.boundaryHash, radix: 16))
            return entry
        } catch {
            note(.exportFailed, session: branchID ?? "-", detail: String(describing: error))
            RuntimeTraceLogger.shared.trace(
                "[MLX] poolExportFailed err=\(String(describing: error))")
            return nil
        }
    }

    // MARK: - A-2: IS-authorised KV reuse

    private static let representationRecordLimit = 64
    private var exportedRepresentations: [(branchID: String, value: SettlementKVBinding.Representation)] = []

    /// The prefix representation this process exported for one logical branch —
    /// i.e. the content claim a settlement is allowed to make on its behalf.
    /// A branch that exported nothing (pool disabled, export failed, or the
    /// artifact evicted before settlement) yields nil, and the settlement then
    /// records no KV binding: the safe default, because a later continuation has
    /// nothing authorised to reuse.
    func representation(forBranch branchID: String) -> SettlementKVBinding.Representation? {
        lock.withLock {
            exportedRepresentations.last(where: { $0.branchID == branchID })?.value
        }
    }

    private func rememberRepresentation(
        _ value: SettlementKVBinding.Representation, forBranch branchID: String
    ) {
        lock.withLock {
            exportedRepresentations.removeAll(where: { $0.branchID == branchID })
            exportedRepresentations.append((branchID, value))
            if exportedRepresentations.count > Self.representationRecordLimit {
                exportedRepresentations.removeFirst(
                    exportedRepresentations.count - Self.representationRecordLimit)
            }
        }
    }

    /// A-2 fail-closed gate at the bind site.
    ///
    /// A governed continuation may load pooled prefix state only when the IS
    /// settlement it was admitted against recorded THIS entry as its prefix
    /// boundary. The recorded rows are digests, so the comparison re-derives the
    /// pool entry's own content claim (namespace + token count + chain hash) and
    /// matches it against them — a stale entry, a different prefix of the same
    /// length, or a different model/KV layout all fail.
    ///
    /// `.notGoverned` keeps the pre-A-2 daily path byte-for-byte: only requests
    /// that ran a continuation admission appear in the authority map.
    enum BindAuthority: Equatable {
        case notGoverned
        case allowed
        case rejected(reason: String)

        var permitsBind: Bool {
            if case .rejected = self { return false }
            return true
        }

        var rejectionReason: String? {
            if case .rejected(let reason) = self { return reason }
            return nil
        }
    }

    /// Pure decision half of the gate: the gate lookup against the namespace +
    /// the boundary the engine is ABOUT TO consume. Split out so the real
    /// security boundary (digest comparison) is testable without a live pool
    /// entry or a disk artifact — the entry's own claim is what gets checked,
    /// never a caller's assurance that a matching artifact exists.
    ///
    /// `engineIdentity` is THIS runtime's re-derived model + tokenizer identity
    /// (content digests). A governed KV restore is a PHYSICAL representation
    /// reuse, so it is gated on an exact identity match against the producer rows
    /// the settlement recorded — a different model or tokenizer cannot directly
    /// restore the artifact and falls back to cold prefill. This is the one place
    /// producer identity is a gate; semantic value reuse stays provenance-only.
    static func bindVerdict(
        _ lookup: ISKVBindAuthority.Lookup,
        namespace: PrefixPoolNamespace,
        tokenCount: Int, boundaryHash: UInt64, contentDigest: String,
        engineIdentity: SettlementIdentityBinding.Identity
    ) -> BindAuthority {
        switch lookup {
        case .notGoverned:
            return .notGoverned
        case .verdict(.unauthorized(let reason)):
            return .rejected(reason: reason)
        case .verdict(.authorized(let recorded)):
            let consumer = SettlementKVBinding.Representation(
                modelID: namespace.modelID,
                kvFingerprint: namespace.kvFingerprint,
                tokenCount: tokenCount,
                boundaryHash: boundaryHash,
                contentDigest: contentDigest)
            let verdict = SettlementKVBinding.evaluate(
                recorded: recorded, consumer: consumer)
            guard verdict.status == .ok else {
                return .rejected(reason: verdict.code ?? "kv_binding_blocked")
            }
            // KV layout / namespace / prefix boundary matched. Now the physical
            // identity gate: model + tokenizer content digests must match exactly.
            let identity = SettlementIdentityBinding.evaluate(
                recorded: recorded, consumer: engineIdentity)
            guard identity.status == .ok else {
                return .rejected(reason: identity.code ?? "kv_identity_blocked")
            }
            return .allowed
        }
    }

    /// One read-only read of this round's ES authority, taken once in generate's
    /// scope and fed to both disk admission and memory adoption. The bind site uses
    /// the consuming `consume`; a second query after it must return `.notGoverned`
    /// (a self-granted pass), so memory must consume this snapshot, not re-query.
    /// Read-only without consuming preserves disk-path consume timing exactly.
    func peekBindAuthority(esStateID: String) -> ISKVBindAuthority.Lookup {
        ISKVBindAuthority.shared.peek(esStateID: esStateID)
    }

    func checkBindAuthority(
        esStateID: String,
        modelID: String, kvFingerprint: String?, thinkingDisabled: Bool,
        entry: PrefixPoolEntry,
        engineIdentity: SettlementIdentityBinding.Identity
    ) -> BindAuthority {
        guard let namespace = Self.namespace(
            modelID: modelID, kvFingerprint: kvFingerprint,
            thinkingDisabled: thinkingDisabled, engineIdentity: engineIdentity)
        else { return .rejected(reason: "kv_identity_absent") }
        return Self.bindVerdict(
            ISKVBindAuthority.shared.consume(esStateID: esStateID),
            namespace: namespace,
            tokenCount: entry.tokenCount,
            boundaryHash: entry.boundaryHash,
            contentDigest: entry.contentDigest,
            engineIdentity: engineIdentity)
    }

    /// Truncate the snapshot's KV layers to the claimed boundary: the artifact is a
    /// candidate; claimed boundLength defines the usable boundary; causal KV makes
    /// rows [0..<T] exactly the shared prefix. Unsafe to slice (not KVCacheSimple /
    /// carries model state) → nil rejects it, falling back to the exact cold path.
    static func truncatedSnapshot(
        _ snapshot: PromptCacheSnapshot, to tokenCount: Int
    ) -> PromptCacheSnapshot? {
        guard snapshot.state == nil, tokenCount > 0 else { return nil }
        var layers: [any KVCache] = []
        for layer in snapshot.cache {
            guard let simple = layer as? KVCacheSimple else { return nil }
            let state = simple.state
            guard let first = state.first, first.dim(2) >= tokenCount else {
                return nil
            }
            let copy = KVCacheSimple()
            copy.state = state.map { $0[.ellipsis, ..<tokenCount, 0...] }
            layers.append(copy)
        }
        return PromptCacheSnapshot(
            cache: layers, metadata: snapshot.metadata, state: nil)
    }
}
