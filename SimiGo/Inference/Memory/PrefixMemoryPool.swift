import Foundation
import Dispatch
import MLX
import MLXLMCommon
import SimiGo2Experimental
import SimiGoRuntimeContract

/// In-process carrier for the provable prefix boundary of a cancelled turn.
///
/// Division of labour with the disk pool: the disk pool serves reuse across
/// settled executions and keeps its message-level gate (`checkBindAuthority`
/// plus the IS settlement digest check). The token-level hook
/// (`crossSessionPrefixLookup`) is a physical prefix lookup and grants no bind
/// authority. This pool serves only the continuation of the *same* unfinished
/// execution: after a long first prefill is cut off by a client timeout, the
/// retry does not recompute from zero the span the engine already proved it
/// holds.
///
/// Three invariants:
///
/// 1. The boundary can only be proven by the engine. Entries come solely from
///    `ChatSession.interruptedPrefixBoundary()`, which derives the boundary from
///    the agreed offset across attention layers and cross-checks it against the
///    rendered token prefix and the GDN recurrence state, throwing on any
///    disagreement. `prefill.progress` never enters: it reports where the driver
///    intends to arrive, not what the cache holds.
/// 2. The source representation must not be corrupted by a consumer. The pool
///    holds the snapshot the engine cloned at the cancellation point and always
///    hands out an independently cloned copy
///    (`InterruptedPrefixBoundary.clonedForAdoption()`). Re-verification splits
///    by layer family: attention layers are the position authority and must
///    match the boundary in both offset and row count — and because
///    `KVCacheSimple.copy()` does not carry the offset, the copy's offset is
///    written back and read again to confirm. Recurrent layers (`MambaCache`)
///    record no row count; their offset is a carried field, not position
///    evidence, and asserting the boundary on them would reject every 10a/30r
///    production model. The consumer then re-checks with its own live topology
///    (`ChatSession.snapshotRepresentsPrefix`); seeding happens only when both
///    gates pass.
/// 3. ES continuation authority neither migrates nor disappears. An entry
///    carries the ES identity captured with it (`executionKey.logicalBranchId`,
///    nil on ungoverned daily paths). Adoption requires the current turn's ES
///    identity to equal the entry's exactly — nil matches only nil. A different
///    identity, model identity, KV fingerprint or prefix content misses and
///    falls back to cold prefill.
///
/// Lifetime is the process. Unloading the model (`suspendIfIdle` releasing the
/// weights) and ending the logical session both clear the pool. LRU eviction
/// within budget has no effect on semantic correctness: the next request simply
/// recomputes.
nonisolated final class PrefixMemoryPool: @unchecked Sendable {
    static let shared = PrefixMemoryPool()

    struct Entry {
        let key: String
        let modelID: String
        let kvFingerprint: String
        let tokenCount: Int
        let boundaryHash: UInt64
        let contentDigest: String
        let bytes: Int
        /// ES identity captured with this representation; nil on ungoverned
        /// daily paths.
        let esStateID: String?
        let capturedAt: Date
        var lastUsedAt: Date
        /// Source representation and the topology proving it. Read-only; the
        /// consumer clones it again on adoption.
        let boundary: ChatSession.InterruptedPrefixBoundary
    }

    struct Stats {
        let entries: Int
        let tokens: Int
        let bytes: Int
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var tokenTotal = 0
    private var byteTotal = 0

    /// ES continuation authority for this turn: written by the product path
    /// before generation starts and read by the hook inside the `.prefillAll`
    /// policy boundary. Generation is serialised across sessions
    /// (`RuntimeTuning.serializeGeneration`), so concurrent turns cannot
    /// collide.
    ///
    /// `authority` is the IS settlement authority the protocol layer registered
    /// for this ES identity and consumed at this turn's bind. `.notGoverned`
    /// means an ordinary turn (no governed continuation) and passes on exact
    /// identity equality. Once the turn is under governed continuation, memory
    /// adoption must pass the *same* digest comparison as the disk pool:
    /// moving into memory must not let settled reuse go unchecked.
    private var adoptionContext: String?
    private var adoptionAuthority = ISKVBindAuthority.Lookup.notGoverned
    /// This resident model's re-derived identity, recorded at hook install. The
    /// governed adopt path gates physical KV restore on it matching the producer
    /// rows the settlement recorded; `.absent` fails closed (no restore).
    private var engineIdentity = SettlementIdentityBinding.Identity.absent

    // MARK: - Authority context

    func setAdoptionContext(
        _ esStateID: String?, authority: ISKVBindAuthority.Lookup = .notGoverned
    ) {
        lock.withLock {
            adoptionContext = esStateID
            adoptionAuthority = authority
        }
    }

    func setEngineIdentity(_ identity: SettlementIdentityBinding.Identity) {
        lock.withLock { engineIdentity = identity }
    }

    // MARK: - Capture

    /// Register an engine-proven boundary as a source representation. Returns nil
    /// only for a disabled switch or an entry that does not fit the budget. An
    /// unprovable boundary never reaches here; the caller has already thrown.
    func capture(
        _ boundary: ChatSession.InterruptedPrefixBoundary,
        namespace: PrefixPoolNamespace,
        esStateID: String?
    ) -> Entry? {
        guard RuntimeTuning.prefixMemoryPoolEnabled else { return nil }
        let cumulative = PrefixChain.cumulative(boundary.tokens)
        let hash = cumulative.last ?? 0
        let contentDigest = PrefixChain.contentDigest(boundary.tokens, domain: .tokenIDs)
        let key = SettlementKVBinding.Representation(
            modelID: namespace.modelID,
            kvFingerprint: namespace.kvFingerprint,
            tokenCount: boundary.tokenCount,
            boundaryHash: hash,
            contentDigest: contentDigest).poolKey
        let now = Date()
        let entry = Entry(
            key: key,
            modelID: namespace.modelID,
            kvFingerprint: namespace.kvFingerprint,
            tokenCount: boundary.tokenCount,
            boundaryHash: hash,
            contentDigest: contentDigest,
            bytes: boundary.bytes,
            esStateID: esStateID,
            capturedAt: now,
            lastUsedAt: now,
            boundary: boundary)
        return lock.withLock {
            if let existing = entries[key] {
                // The same boundary cancelled twice: keep the earlier capture
                // time and refresh the use time. The snapshot declares the same
                // content hash, so replacing it buys nothing.
                entries[key] = Entry(
                    key: existing.key, modelID: existing.modelID,
                    kvFingerprint: existing.kvFingerprint,
                    tokenCount: existing.tokenCount, boundaryHash: existing.boundaryHash,
                    contentDigest: existing.contentDigest,
                    bytes: existing.bytes, esStateID: esStateID,
                    capturedAt: existing.capturedAt, lastUsedAt: now,
                    boundary: existing.boundary)
                return existing
            }
            guard boundary.bytes > 0, boundary.bytes <= RuntimeTuning.prefixMemoryPoolByteBudget
            else { return nil }
            entries[key] = entry
            tokenTotal += entry.tokenCount
            byteTotal += entry.bytes
            enforceBudgetLocked()
            return entry
        }
    }

    // MARK: - Adoption

    /// Return the entry matching on longest content prefix and ES identity, as an
    /// independent copy, with the boundary length. Every miss falls back to cold
    /// prefill: no entry, wrong namespace, wrong identity, boundary hash
    /// mismatch (the prefix diverged), ES authority rejection, or a copy that
    /// fails self-verification.
    func adopt(
        promptTokenIds: [Int],
        namespace: PrefixPoolNamespace
    ) -> (snapshot: PromptCacheSnapshot, matchedTokenCount: Int)? {
        guard RuntimeTuning.prefixMemoryPoolEnabled, !promptTokenIds.isEmpty else { return nil }
        // Candidate and authority are taken under one lock: the authority used
        // for adoption must be the same turn context that filtered the identity,
        // with no window between the two reads.
        let gate: (context: String?, authority: ISKVBindAuthority.Lookup) = lock.withLock {
            (adoptionContext, adoptionAuthority)
        }
        guard let candidate = passingCandidate(
            promptTokenIds: promptTokenIds, namespace: namespace,
            context: gate.context, authority: gate.authority, source: "adopt"
        ) else { return nil }
        let probeOn = RuntimeTuning.cloneCostProbeEnabled
        let probeStart = probeOn ? DispatchTime.now().uptimeNanoseconds : 0
        let probeFootprintBefore = probeOn ? RuntimeTuning.footprintBytes() : 0
        let clone: PromptCacheSnapshot
        do {
            clone = try candidate.boundary.clonedForAdoption()
        } catch let error as ChatSession.InterruptedPrefixBoundaryError {
            // A failed re-verification is not adopted: pay a cold prefill again
            // rather than book row counts we cannot account for as done.
            RuntimeTraceLogger.shared.trace(
                "[MLX] memPoolCloneRejected tokens=\(candidate.tokenCount)"
                    + " key=\(candidate.key.suffix(12)) reason=\(error.description)")
            return nil
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[MLX] memPoolCloneRejected tokens=\(candidate.tokenCount)"
                    + " key=\(candidate.key.suffix(12)) err=\(String(describing: error))")
            return nil
        }
        if probeOn {
            // The clone is a view and the materialisation happens on the first
            // update. The probe forces evaluation of the cloned arrays to measure
            // that materialisation directly; semantics are unchanged, the work
            // that would happen anyway just moves to the adoption point.
            let cloneDone = DispatchTime.now().uptimeNanoseconds
            let cloneFootprint = RuntimeTuning.footprintBytes()
            let arrays = clone.cache.flatMap { $0.state }
            let evalStart = DispatchTime.now().uptimeNanoseconds
            MLX.eval(arrays)
            let evalDone = DispatchTime.now().uptimeNanoseconds
            let materializedFootprint = RuntimeTuning.footprintBytes()
            Self.recordCloneCostProbe(
                candidate: candidate,
                cloneNanos: cloneDone - probeStart,
                cloneFootprintDelta: Int64(cloneFootprint) - Int64(probeFootprintBefore),
                materializeNanos: evalDone - evalStart,
                materializeFootprintDelta: Int64(materializedFootprint) - Int64(cloneFootprint))
        }
        lock.withLock {
            if var current = entries[candidate.key] {
                current.lastUsedAt = Date()
                entries[candidate.key] = current
            }
        }
        // A hit is what the retry's prefill gets to skip: it pays only
        // `promptTokens - matched`.
        RuntimeTraceLogger.shared.trace(
            "[MLX] memPoolHit matchedTokens=\(candidate.tokenCount)"
                + " promptTokens=\(promptTokenIds.count)"
                + " bytes=\(candidate.bytes)"
                + " layers=\(candidate.boundary.attentionLayerCount)a/"
                + "\(candidate.boundary.recurrentLayerCount)r"
                + " es=\(candidate.esStateID.map { String($0.suffix(12)) } ?? "-")")
        return (clone, candidate.tokenCount)
    }

    /// Read-only probe for the budget gate. It walks exactly the adoption gate
    /// (namespace, exact ES identity, chain-hash reconciliation, `bindVerdict`
    /// authority) but clones nothing, does not refresh `lastUsedAt` and writes
    /// nothing on the adoption side. The returned boundary length lets the gate
    /// estimate the *remaining prefill work* instead of rejecting with 503
    /// against tokens the engine has already proven it holds.
    ///
    /// Failing any check returns nil, meaning estimate as a full cold prefill: a
    /// candidate's existence is never a reuse permit, and the gate must not let a
    /// doomed attempt through on "it will probably hit".
    func provenMatchTokenCount(
        promptTokenIds: [Int],
        namespace: PrefixPoolNamespace,
        esStateID: String?,
        authority: ISKVBindAuthority.Lookup
    ) -> Int? {
        guard RuntimeTuning.prefixMemoryPoolEnabled, !promptTokenIds.isEmpty else { return nil }
        return passingCandidate(
            promptTokenIds: promptTokenIds, namespace: namespace,
            context: esStateID, authority: authority, source: "budget"
        )?.tokenCount
    }

    /// The filter both entry points share. `source` only separates the gate's
    /// probe readings from real adoption readings; the decision logic is
    /// identical on both sides.
    private func passingCandidate(
        promptTokenIds: [Int],
        namespace: PrefixPoolNamespace,
        context esStateID: String?,
        authority: ISKVBindAuthority.Lookup,
        source: String
    ) -> Entry? {
        let (candidates, identity) = lock.withLock {
            (entries.values
                .filter {
                    $0.modelID == namespace.modelID
                        && $0.kvFingerprint == namespace.kvFingerprint
                        && $0.tokenCount < promptTokenIds.count
                        && $0.esStateID == esStateID
                }
                .sorted { $0.tokenCount > $1.tokenCount },
             engineIdentity)
        }
        guard !candidates.isEmpty else { return nil }
        // Compute every chain hash in one pass: cumulative[i] == hash(tokens[0...i]).
        let cumulative = PrefixChain.cumulative(promptTokenIds)
        var bindRejected = false
        for candidate in candidates {
            guard cumulative.indices.contains(candidate.tokenCount - 1),
                cumulative[candidate.tokenCount - 1] == candidate.boundaryHash,
                PrefixChain.contentDigest(
                    Array(promptTokenIds.prefix(candidate.tokenCount)), domain: .tokenIDs
                ) == candidate.contentDigest
            else { continue }
            // After the content boundary matches, ES authority still decides —
            // the same `bindVerdict` the disk pool calls. An ungoverned turn
            // passes on identity equality; a governed continuation whose
            // boundary was never settled is rejected. A physical representation
            // is never a reuse permit, and moving to a memory pool does not
            // relax that.
            let bind = NativeMLXPrefixPool.bindVerdict(
                authority, namespace: namespace,
                tokenCount: candidate.tokenCount, boundaryHash: candidate.boundaryHash,
                contentDigest: candidate.contentDigest,
                engineIdentity: identity)
            guard bind.permitsBind else {
                bindRejected = true
                RuntimeTraceLogger.shared.trace(
                    "[MLX] memPoolBindRejected reason=\(bind.rejectionReason ?? "kv_binding_blocked")"
                        + " tokens=\(candidate.tokenCount) key=\(candidate.key.suffix(12))"
                        + " es=\(candidate.esStateID.map { String($0.suffix(12)) } ?? "-")"
                        + " src=\(source)")
                continue
            }
            return candidate
        }
        // A candidate exists but the boundary hash differs: the prefix content
        // diverged before this span. Do not adopt, fall back to cold prefill.
        // ES authority rejections are already recorded as `memPoolBindRejected`
        // and are not reported as hash divergence.
        if !bindRejected {
            RuntimeTraceLogger.shared.trace(
                "[MLX] memPoolHashReject candidates=\(candidates.count)"
                    + " longest=\(candidates.first?.tokenCount ?? 0)"
                    + " promptTokens=\(promptTokenIds.count)"
                    + " src=\(source)")
        }
        return nil
    }

    // MARK: - Eviction

    /// Model unload or isolation window closed: the whole pool drops to zero.
    /// Entry, token and byte readings go to the trace so the post-unload zero can
    /// be observed directly.
    @discardableResult
    func purge(reason: String) -> Stats {
        let snapshot: Stats = lock.withLock {
            let stats = Stats(entries: entries.count, tokens: tokenTotal, bytes: byteTotal)
            entries.removeAll(keepingCapacity: false)
            tokenTotal = 0
            byteTotal = 0
            return stats
        }
        RuntimeTraceLogger.shared.trace(
            "[MLX] memPoolPurge reason=\(reason) entries=\(snapshot.entries)"
                + " tokens=\(snapshot.tokens) bytes=\(snapshot.bytes)")
        return snapshot
    }

    /// The logical session truly ended: drop only the representations registered
    /// under that execution identity.
    func purge(esStateID: String?) -> Int {
        guard let esStateID else { return 0 }
        let removed = lock.withLock {
            let keys = entries.compactMap { $0.value.esStateID == esStateID ? $0.key : nil }
            for key in keys {
                if let entry = entries.removeValue(forKey: key) {
                    tokenTotal -= entry.tokenCount
                    byteTotal -= entry.bytes
                }
            }
            return keys.count
        }
        if removed > 0 {
            RuntimeTraceLogger.shared.trace(
                "[MLX] memPoolPurgeBranch entries=\(removed) es=\(esStateID.suffix(12))")
        }
        return removed
    }

    var stats: Stats {
        lock.withLock { Stats(entries: entries.count, tokens: tokenTotal, bytes: byteTotal) }
    }

    // MARK: - Clone cost probe

    private static let cloneCostProbeWriteLock = NSLock()

    /// Clone and materialise cost of one adoption: one trace line plus a JSONL
    /// append. Called only when `RuntimeTuning.cloneCostProbeEnabled` is set.
    private static func recordCloneCostProbe(
        candidate: Entry,
        cloneNanos: UInt64,
        cloneFootprintDelta: Int64,
        materializeNanos: UInt64,
        materializeFootprintDelta: Int64
    ) {
        let cloneMs = Double(cloneNanos) / 1_000_000
        let materializeMs = Double(materializeNanos) / 1_000_000
        RuntimeTraceLogger.shared.trace(
            "[MLX] cloneCostProbe cloneMs=\(String(format: "%.3f", cloneMs))"
                + " materializeMs=\(String(format: "%.1f", materializeMs))"
                + " cloneFpDeltaMB=\(cloneFootprintDelta / 1_048_576)"
                + " materializeFpDeltaMB=\(materializeFootprintDelta / 1_048_576)"
                + " bytes=\(candidate.bytes) matchedTokens=\(candidate.tokenCount)"
                + " es=\(candidate.esStateID.map { String($0.suffix(12)) } ?? "-")")
        let root: URL
        if let home = ProcessInfo.processInfo.environment["SIMIGO_HOME"], !home.isEmpty {
            root = URL(fileURLWithPath: home, isDirectory: true)
        } else {
            root = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".simigo", isDirectory: true)
        }
        let dir = root.appendingPathComponent("clone_cost_probe", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let record: [String: Any] = [
            "at": ISO8601DateFormatter().string(from: Date()),
            "snapshotBytes": candidate.bytes,
            "matchedTokens": candidate.tokenCount,
            "cloneMs": (cloneMs * 1000).rounded() / 1000,
            "cloneFootprintDeltaBytes": cloneFootprintDelta,
            "materializeMs": (materializeMs * 1000).rounded() / 1000,
            "materializeFootprintDeltaBytes": materializeFootprintDelta,
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: record, options: [.sortedKeys]),
            let line = String(data: data, encoding: .utf8)
        else { return }
        let url = dir.appendingPathComponent("readings.jsonl")
        cloneCostProbeWriteLock.withLock {
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data((line + "\n").utf8))
            } else {
                try? Data((line + "\n").utf8).write(to: url)
            }
        }
    }

    private func enforceBudgetLocked() {
        let tokenBudget = RuntimeTuning.prefixMemoryPoolTokenBudget
        let byteBudget = RuntimeTuning.prefixMemoryPoolByteBudget
        while entries.count > 1, tokenTotal > tokenBudget || byteTotal > byteBudget {
            let oldest = entries.values.min(by: { $0.lastUsedAt < $1.lastUsedAt })
            guard let victim = oldest, let held = entries.removeValue(forKey: victim.key) else {
                break
            }
            tokenTotal -= held.tokenCount
            byteTotal -= held.bytes
            RuntimeTraceLogger.shared.trace(
                "[MLX] memPoolEvict tokens=\(held.tokenCount) bytes=\(held.bytes)"
                    + " es=\(held.esStateID.map { String($0.suffix(12)) } ?? "-")")
        }
    }
}
