import Foundation
import CryptoKit
import LOCALBCore
import Synchronization
import MLX
import MLXLMCommon
import MLXLLM
import MLXHuggingFace
import MLXVLM
import Tokenizers
import SimiGoRuntimeContract
import SimiGo2Experimental

/// Session KV-cache persistence, the read-only Execution State projection and
/// the Branch Fork protocol, moved verbatim from NativeMLX.swift to keep the
/// generation file navigable. Pure file move; no logic changes.
extension NativeMLX {
    // MARK: - Session KV Cache Persistence (upstream saveCache/loadPromptCacheSnapshot)

    /// Persists the current session's upstream KV cache snapshot for a logical branch
    /// to disk and writes the message-level transcript sidecar (`<name>.meta.json`).
    /// Cache format is owned by upstream saveCache; SimiGo must not redefine it.
    ///
    /// Holds gate: generation requests for the same Key wait until saving completes.
    /// Returns cache file URL; sidecar is `<name>.meta.json` in the same directory.
    @discardableResult
    public func saveSessionCache(
        agentId: String? = nil,
        sessionId: String,
        logicalBranchId: String = "main",
        to directory: URL
    ) async throws -> URL {
        let key = try AgentExecutionKey.resolve(
            agentId: agentId,
            sessionId: sessionId,
            logicalBranchId: logicalBranchId
        )
        // Snapshot the current gate before checking runtime resources. If Stop
        // races this call, it either closes this captured gate and drains us,
        // or has already replaced it after clearing the container (so preflight fails).
        let gate = gateHolder.withLock { $0 }
        guard let container = state.withLock({ $0.modelContainer }) else {
            throw RuntError.notLoaded
        }
        _ = container

        let generationKey = try generationGateKey(for: key)
        let operationID = "save-\(UUID().uuidString.lowercased())"
        return try await gate.withExclusive(generationKey) {
            let mapKey = resolveSessionMapKey(for: key.storageKey)
            guard let managed = state.withLock({ $0.sessions[mapKey] }) else {
                throw RuntError.generationFailed(
                    "no live session for \(key.storageKey); nothing to save"
                )
            }
            try claimSessionOperation(managed, mapKey: mapKey, operationID: operationID)
            defer {
                releaseSessionOperation(managed, mapKey: mapKey, operationID: operationID)
            }
            let url = try await performSave(
                key: key.storageKey, traceKey: key.traceKey, container: container,
                managed: managed, directory: directory, modelPath: modelPath)
            managed.checkpointDirty = false
            return url
        }
    }

    /// Checkpoint core without the gate; saveSessionCache wraps it with the gate.
    /// roll-forward calls it directly under generate's gate so re-entering the
    /// gate cannot deadlock.
    /// Streams SHA-256 over a file in O(chunk) memory: checkpoint content
    /// identity must never pull a multi-GiB representation into RAM, and this
    /// lifecycle-boundary operation must stay out of the generation hot path.
    nonisolated static func sha256HexOfFile(at url: URL, chunkBytes: Int = 4 << 20) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: chunkBytes)
            guard let chunk, !chunk.isEmpty else { break }
            let data = chunk
            autoreleasepool {
                hasher.update(data: data)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    func performSave(
        key: String, traceKey: String, container: ModelContainer,
        managed: ManagedSession, directory: URL, modelPath: String
    ) async throws -> URL {
        guard RuntimeTuning.branchCheckpointsEnabled else {
            throw RuntError.generationFailed(
                "branch checkpoints are disabled (SIMIGO_BRANCH_CHECKPOINTS=0)")
        }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)

        let baseName = Self.cacheFileName(for: key)
        // The suffix must be .safetensors: upstream mlx IO dispatches on pathExtension,
        // and .cachesnapshot throws unknownExtension.
        let cacheURL = directory.appendingPathComponent(baseName + ".safetensors")
        let metaURL = directory.appendingPathComponent(baseName + ".meta.json")

        // No generation means no cache to save; upstream throws noCacheAvailable.
        try await managed.session.saveCache(to: cacheURL)

        // The vendor cache is written separately from the sidecar. Bind the
        // pair with a generation id + content hash so any crash/failure between
        // the two writes becomes an invalid checkpoint instead of a mixed pair.
        //
        // Upstream saveCache(to:) writes the file but returns no digest, so this layer
        // recomputes the digest from the persisted bytes: identical file bytes yield
        // an identical sha256, preserving checkpoint semantics.
        let cacheSHA256 = try Self.sha256HexOfFile(at: cacheURL)
        let checkpointGeneration = UUID().uuidString.lowercased()

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let metadata = SessionCacheMetadata(
            storageKey: key,
            modelId: modelName(from: modelPath),
            savedAt: Date(),
            history: managed.historyJSON,
            kvFingerprint: managed.kvFingerprint,
            checkpointGeneration: checkpointGeneration,
            cacheSHA256: cacheSHA256,
            forkPoint: managed.pendingForkPoint
        )
        try encoder.encode(metadata).write(to: metaURL, options: .atomic)

        traceLogger.trace(
            "[MLX] cacheSave session=\(traceKey) history=\(managed.historyJSON.count)"
        )
        return cacheURL
    }

    /// Restores upstream KV cache snapshot + transcript sidecar from disk, registers it
    /// as the logical branch's current session (replacing any same-name session); it uses
    /// fragment-continuation: full client history, delta-only upload, warm first token.
    ///
    /// Rejects model mismatch: cache and weights must share the same source.
    public func loadSessionCache(
        agentId: String? = nil,
        sessionId: String,
        logicalBranchId: String = "main",
        config: ModelConfig? = nil,
        from directory: URL
    ) async throws -> SessionCacheMetadata {
        let key = try AgentExecutionKey.resolve(
            agentId: agentId,
            sessionId: sessionId,
            logicalBranchId: logicalBranchId
        )
        // Keep gate and resource preflight in lifecycle order: an operation
        // must not pair a pre-Stop container snapshot with the post-Stop gate.
        let gate = gateHolder.withLock { $0 }
        guard let container = state.withLock({ $0.modelContainer }) else {
            throw RuntError.notLoaded
        }

        let generationKey = try generationGateKey(for: key)
        let output = try await gate.withExclusive(generationKey) {
            // Resolve both the client shard and its identity snapshot only
            // AFTER owning the same gate that excludes generation/fork/delete.
            let mapKey = resolveSessionMapKey(for: key.storageKey)
            let existing = state.withLock { $0.sessions[mapKey] }

            let loaded = try await performLoad(
                key: key.storageKey, traceKey: key.traceKey, container: container,
                config: config, baseConfig: baseConfig, directory: directory,
                modelPath: modelPath)
            try state.withLock {
                let current = $0.sessions[mapKey]
                if let existing {
                    guard current === existing else {
                        throw RuntError.generationFailed(
                            "session replaced during checkpoint load: \(key.storageKey)")
                    }
                } else {
                    guard current == nil else {
                        throw RuntError.generationFailed(
                            "session appeared during checkpoint load: \(key.storageKey)")
                    }
                }
                loaded.managed.executionKey = key
                $0.sessions[mapKey] = loaded.managed
                $0.lastActivity = Date()
            }
            return loaded
        }
        return output.metadata
    }

    /// Checkpoint restore core without gate; loadSessionCache wraps it with the gate.
    /// roll-forward calls it directly under generate's gate; it does not write sessions
    /// pool; caller picks replacement; roll-forward does identity-guarded atomic swap.
    /// generateUsingChatSession).
    func performLoad(
        key: String, traceKey: String, container: ModelContainer,
        config: ModelConfig?, baseConfig: ModelConfig, directory: URL,
        modelPath: String
    ) async throws -> (managed: ManagedSession, metadata: SessionCacheMetadata) {
        guard RuntimeTuning.branchCheckpointsEnabled else {
            throw RuntError.generationFailed(
                "branch checkpoints are disabled (SIMIGO_BRANCH_CHECKPOINTS=0); "
                + "restore from persisted KV is unavailable by design")
        }
        let expLoadStart = Date() // cacheLoadMs: permanent diagnostic for restore and hedge-load cost
        let baseName = Self.cacheFileName(for: key)
        let cacheURL = directory.appendingPathComponent(baseName + ".safetensors")
        let metaURL = directory.appendingPathComponent(baseName + ".meta.json")

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let metadata = try decoder.decode(
            SessionCacheMetadata.self, from: try Data(contentsOf: metaURL))

        // Fail closed for pre-generation or mixed checkpoints. The generation
        // id is the sidecar commit identity; the cache hash proves that the
        // sidecar describes the exact .safetensors bytes on disk.
        guard let checkpointGeneration = metadata.checkpointGeneration,
              !checkpointGeneration.isEmpty,
              let expectedCacheSHA256 = metadata.cacheSHA256,
              !expectedCacheSHA256.isEmpty else {
            throw RuntError.generationFailed(
                "session checkpoint has no generation/hash commit proof"
            )
        }
        let actualCacheSHA256 = try Self.sha256HexOfFile(at: cacheURL)
        guard actualCacheSHA256 == expectedCacheSHA256 else {
            throw RuntError.generationFailed(
                "session checkpoint generation mismatch: generation=\(checkpointGeneration)"
            )
        }

        let currentModelId = modelName(from: modelPath)
        guard metadata.modelId == currentModelId else {
            throw RuntError.generationFailed(
                "session cache model mismatch: saved=\(metadata.modelId) current=\(currentModelId)"
            )
        }

        let effective = config ?? baseConfig
        let thinkingDisabled = effective.disableThinking || baseConfig.disableThinking
        let sessionParams: GenerateParameters = try {
            var params = GenerateParameters(
                maxTokens: effective.maxTokens > 0 ? effective.maxTokens : baseConfig.maxTokens,
                maxKVSize: RuntimeTuning.maxKVSize,
                temperature: effective.temperature,
                topP: effective.topP,
                topK: effective.topK,
                minP: effective.minP,
                repetitionPenalty: effective.repeatPenalty,
                presencePenalty: effective.presencePenalty
            )
            params.kvCache = try Self.makeKVCacheConfiguration(effective.kvCache)
            return params
        }()

        let snapshot = try loadPromptCacheSnapshot(url: cacheURL, materializeArrays: true)
        let restoredHistory = Self.makeChatMessages(metadata.history)
        let session = ChatSession(
            container,
            instructions: nil,
            cache: snapshot.cache,
            state: snapshot.state,
            history: restoredHistory,
            generateParameters: sessionParams,
            additionalContext: thinkingDisabled ? ["enable_thinking": false] : nil
        )
        // Restored sessions must carry checkpoint's KV fingerprint; otherwise next-turn
        // reuse sees nil ≠ fingerprint, causing reuseMiss and full rebuild.
        let restored = ManagedSession(
            session: session,
            history: restoredHistory,
            historyJSON: metadata.history,
            kvFingerprint: metadata.kvFingerprint,
            isRestoredSnapshot: true,
            thinkingDisabled: thinkingDisabled
        )
        traceLogger.trace(
            "[MLX] cacheLoad session=\(traceKey) history=\(metadata.history.count)"
            + " cacheLoadMs=\(Int(Date().timeIntervalSince(expLoadStart) * 1000))"
        )
        return (restored, metadata)
    }

    func integrationSnapshot() -> (activeRequests: Int, activeGenerations: Int, sessions: Int) {
        state.withLock {
            ($0.activeRequestTasks.count, $0.activeRequestTasks.count, $0.sessions.count)
        }
    }

    /// Regression witness only. Return a strong reference so ObjectIdentifier
    /// reuse cannot make a removed session look like its replacement.
    func integrationSessionWitness(
        agentId: String? = nil,
        sessionId: String,
        logicalBranchId: String
    ) -> AnyObject? {
        guard let key = try? AgentExecutionKey.resolve(
            agentId: agentId,
            sessionId: sessionId,
            logicalBranchId: logicalBranchId
        ) else { return nil }
        let mapKey = resolveSessionMapKey(for: key.storageKey)
        return state.withLock {
            $0.sessions[mapKey].map { $0 as AnyObject }
        }
    }

    // MARK: - Execution State Projection (read-only)

    /// Read-only display projection of engine state for the Execution State window.
    /// Weak consistency (display only): sessions copied under state lock; lineage uses
    /// its own lock before the state lock. No common atomic boundary, so session count
    /// skews one tick from the lineage tail. Read-only, zero IO, zero behavior, never
    /// affects execution decisions. Same-time request↔session↔lineage binding needs a
    /// separate mechanism; two reads must not share one closure and pretend atomicity.
    func executionStateSnapshot() -> EngineExecutionStateSnapshot {
        let lineageSnapshot = lineage.snapshot
        return state.withLock { state in
            EngineExecutionStateSnapshot(
                isRunning: state.isRunning,
                pendingRequests: state.pendingRequestIds.count,
                activeGenerations: state.activeRequestTasks.count,
                sessions: state.sessions
                    .sorted { $0.value.lastActivity > $1.value.lastActivity }
                    .map { (mapKey, session) in
                        let displayMapKey: String
                        if let executionKey = session.executionKey {
                            let base = Self.baseSessionMapKey(
                                storageKey: executionKey.storageKey)
                            let shardSuffix = mapKey.hasPrefix(base + "#sp-")
                                ? String(mapKey.dropFirst(base.count)) : ""
                            displayMapKey = executionKey.storageKey + shardSuffix
                        } else {
                            displayMapKey = mapKey
                        }
                        return .init(
                            mapKey: mapKey,
                            label: EngineExecutionStateSnapshot.label(
                                mapKey: displayMapKey, executionKey: session.executionKey),
                            historyCount: session.history.count,
                            isRestoredSnapshot: session.isRestoredSnapshot,
                            checkpointDirty: session.checkpointDirty,
                            requestScoped: AgentExecutionKey.isRequestScopedSession(
                                session.executionKey?.storageKey ?? mapKey),
                            lastActivity: session.lastActivity)
                    },
                lineageRecords: lineageSnapshot.records,
                forks: lineageSnapshot.forks)
        }
    }

    private struct QuarantinedCheckpointFile: Sendable {
        let originalURL: URL
        let quarantineURL: URL
    }

    /// Atomically remove checkpoint files from their canonical restore names.
    /// Same-directory moves avoid copying multi-GiB safetensors files. If a
    /// later move fails, already-moved files are restored before the caller
    /// observes failure and before any in-memory branch state is changed.
    private func quarantineCheckpointFiles(
        storageKey: String, in store: URL
    ) throws -> [QuarantinedCheckpointFile] {
        guard RuntimeTuning.branchCheckpointsEnabled else { return [] }
        let fileManager = FileManager.default
        let baseName = Self.cacheFileName(for: storageKey)
        var moved: [QuarantinedCheckpointFile] = []
        for suffix in [".safetensors", ".meta.json"] {
            let original = store.appendingPathComponent(baseName + suffix)
            guard fileManager.fileExists(atPath: original.path) else { continue }
            let quarantine = store.appendingPathComponent(
                ".simigo-quarantine-\(UUID().uuidString.lowercased())-\(baseName)\(suffix).quarantine")
            do {
                try fileManager.moveItem(at: original, to: quarantine)
                moved.append(QuarantinedCheckpointFile(
                    originalURL: original, quarantineURL: quarantine))
            } catch {
                var rollbackFailures: [String] = []
                for item in moved.reversed() {
                    do {
                        try fileManager.moveItem(
                            at: item.quarantineURL, to: item.originalURL)
                    } catch {
                        rollbackFailures.append(
                            "\(item.originalURL.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                let rollback = rollbackFailures.isEmpty
                    ? "staged files restored"
                    : "rollback incomplete: \(rollbackFailures.joined(separator: "; "))"
                throw RuntError.generationFailed(
                    "checkpoint quarantine failed for \(storageKey): "
                        + "\(error.localizedDescription); \(rollback)")
            }
        }
        return moved
    }

    /// Quarantined names are never considered by branch listing or restore.
    /// Cleanup failures are explicitly traced rather than silently swallowed;
    /// they cannot resurrect a stale checkpoint because canonical names are
    /// already absent.
    private func discardQuarantinedFiles(
        _ files: [QuarantinedCheckpointFile], operation: String
    ) -> Int {
        var failures = 0
        for item in files {
            do {
                try FileManager.default.removeItem(at: item.quarantineURL)
            } catch {
                failures += 1
                traceLogger.trace(
                    "[MLX] checkpointQuarantineCleanupFailed operation=\(operation)"
                        + " file=\(item.quarantineURL.lastPathComponent)"
                        + " err=\(error.localizedDescription)")
            }
        }
        return failures
    }

    // MARK: - Branch Fork (production; docs/decisions/BRANCH_FORK_PROTOCOL_DRAFT.md)

    /// Branch checkpoint default storage: ~/.simigo/branch-checkpoints/.
    /// Disabled in normal operation. When persistence is off
    /// (`SIMIGO_BRANCH_CHECKPOINTS=0`) the directory must not be created — it
    /// must not exist at all, not be created and left unused.
    nonisolated public static func defaultBranchCheckpointStore() -> URL {
        let directory = RuntimeCachePaths.branchCheckpointsRoot
        if RuntimeTuning.branchCheckpointsEnabled {
            try? FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
        }
        return directory
    }

    nonisolated static func enforceCheckpointRetention(
        retaining activeKeys: Set<String>
    ) {
        guard RuntimeTuning.branchCheckpointsEnabled else { return }
        do {
            let result = try BranchCheckpointRetention.enforce(
                directory: defaultBranchCheckpointStore(),
                retainedKeys: activeKeys,
                byteBudget: RuntimeTuning.branchCheckpointByteBudget)
            // A routine sweep that evicts no orphan and stays within budget stays
            // silent; retention lines appear only on actual reclamation
            // (per-round retainedGiB drift is pure noise); failures still log.
            if result.removedOrphans > 0 || result.removedForBudget > 0 {
                RuntimeTraceLogger.shared.trace(
                    "[STORAGE] branchRetention retained=\(result.retainedReceipts)"
                        + " retainedGiB=\(String(format: "%.2f", Double(result.retainedBytes) / 1_073_741_824))"
                        + " orphans=\(result.removedOrphans)"
                        + " budgetRemoved=\(result.removedForBudget)"
                        + " freedGiB=\(String(format: "%.2f", Double(result.freedBytes) / 1_073_741_824))")
            }
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[STORAGE] branchRetentionFailed err=\(error.localizedDescription)")
        }
    }

    /// Fork `source`'s current execution state into logical branch `target`.
    ///
    /// Live-session forks use the official `ChatSession.fork()`: KV/draft cache
    /// arrays are shared with in-process copy-on-write on first write, so no
    /// disk round-trip (saveCache → GB-scale copy → separate deserialization).
    /// Isolation is pinned by `testInMemoryForkCopyOwnership`; the fork carries
    /// conversation and token ledger — the child is a first-class live session.
    ///
    /// Persistence: fork output is memory-only; the child's durable checkpoint
    /// comes from its first successful turn's per-turn write (checkpointDirty
    /// enters the pending-retry path); forkPoint is stamped into meta there.
    ///
    /// Overwrite: an existing `target` is overwritten (matching `loadSessionCache`)
    /// — the pick-winner promotion flow (pick winner → fork to main → DELETE rest).
    @discardableResult
    public func forkSessionBranch(
        agentId: String? = nil,
        sessionId: String,
        sourceBranch: String,
        targetBranch: String,
        in storeDirectory: URL? = nil
    ) async throws -> SessionCacheMetadata {
        guard sourceBranch != targetBranch else {
            throw RuntError.generationFailed(
                "fork source and target branch are identical: \(sourceBranch)")
        }
        let store = storeDirectory ?? Self.defaultBranchCheckpointStore()
        let sourceKey = try AgentExecutionKey(
            agentId: agentId, sessionId: sessionId, logicalBranchId: sourceBranch)
        let targetKey = try AgentExecutionKey(
            agentId: agentId, sessionId: sessionId, logicalBranchId: targetBranch)

        // One transaction covers every key that can mutate either checkpoint.
        // When generation serialization is enabled, include the exact global
        // generation key used by generate; otherwise source + target keys are
        // sufficient. Deterministic ordering prevents cross-key deadlock.
        let sourceGenerationKey = try generationGateKey(for: sourceKey)
        let targetGenerationKey = try generationGateKey(for: targetKey)
        let transactionKeys = RuntimeTuning.serializeGeneration
            ? [sourceGenerationKey, targetGenerationKey, sourceKey, targetKey]
            : [sourceKey, targetKey]
        let operationID = "fork-\(UUID().uuidString.lowercased())"
        // Capture the gate before checking model residency so Stop cannot
        // replace the gate between a successful preflight and transaction admission.
        let gate = gateHolder.withLock { $0 }
        guard state.withLock({ $0.modelContainer != nil }) else {
            throw RuntError.notLoaded
        }

        return try await gate.withExclusive(transactionKeys) {
            // The source and published child remain protected for the full
            // lifecycle operation. Local defer scopes release claims on every exit.
            var childLease: ManagedSession?
            var childLeaseMapKey: String?
            defer {
                if let childLease, let childLeaseMapKey {
                    releaseSessionOperation(
                        childLease, mapKey: childLeaseMapKey, operationID: operationID)
                }
            }

            // Session-table key alignment: fork is unaware of the system prompt;
            // the child inherits the source's shard suffix (same lineage/prompt).
            let sourceMapKey = resolveSessionMapKey(for: sourceKey.storageKey)
            guard let sourceManaged = state.withLock({
                $0.sessions[sourceMapKey]
            }) else {
                throw RuntError.generationFailed(
                    "no live source session for \(sourceKey.storageKey); cannot fork"
                )
            }
            try claimSessionOperation(
                sourceManaged, mapKey: sourceMapKey, operationID: operationID)
            defer {
                releaseSessionOperation(
                    sourceManaged, mapKey: sourceMapKey, operationID: operationID)
            }

            // In-process official fork: array sharing plus first-write copy — no
            // disk I/O and no serialization.
            let forkStartedAt = Date()
            let childSession = await sourceManaged.session.fork()
            let forkTokenCount = await childSession.cachedTokenIds().count
            let forkMs = Int(Date().timeIntervalSince(forkStartedAt) * 1000)

            // Overwrite (pick-winner): the old `target` session is cleared
            // to release its KV, and the stale checkpoint file is removed at once,
            // keeping "`target` checkpoint ⟺ `target` current lineage" — otherwise a
            // suspend between fork and first generation loads pre-fork state; the
            // child's durable pair is rewritten by its first successful turn.
            let sourceBaseMapKey = Self.baseSessionMapKey(storageKey: sourceKey.storageKey)
            let clientSuffix = sourceMapKey.hasPrefix(sourceBaseMapKey + "#sp-")
                ? String(sourceMapKey.dropFirst(sourceBaseMapKey.count))
                : ""
            let targetBaseMapKey = Self.baseSessionMapKey(storageKey: targetKey.storageKey)
            let targetMapKey = targetBaseMapKey + clientSuffix

            // Move the old durable pair out of its canonical restore names
            // before touching the live target. If staging fails, restore any
            // file already moved and leave the live branch untouched.
            let quarantinedCheckpointFiles: [QuarantinedCheckpointFile]
            do {
                quarantinedCheckpointFiles = try quarantineCheckpointFiles(
                    storageKey: targetKey.storageKey, in: store)
            } catch {
                await childSession.clear()
                throw error
            }

            // A logical branch can own several system-prompt shards. Re-fork
            // replaces the whole logical target, not only the shard inherited
            // from this particular source request. Encoded base keys make this
            // prefix exact even when a user branch contains '#sp-' itself.
            let oldTargets = state.withLock { state in
                let prefix = targetBaseMapKey + "#sp-"
                let keys = state.sessions.keys.filter {
                    $0 == targetBaseMapKey || $0.hasPrefix(prefix)
                }
                return keys.compactMap { state.sessions.removeValue(forKey: $0) }
            }
            for oldTarget in oldTargets {
                await oldTarget.session.clear()
            }
            _ = PrefixMemoryPool.shared.purge(esStateID: targetKey.storageKey)

            let child = ManagedSession(
                session: childSession,
                history: sourceManaged.history,
                historyJSON: sourceManaged.historyJSON,
                kvFingerprint: sourceManaged.kvFingerprint,
                isRestoredSnapshot: false,
                thinkingDisabled: sourceManaged.thinkingDisabled)
            child.executionKey = targetKey
            child.inFlightRequestId = operationID
            childLease = child
            childLeaseMapKey = targetMapKey
            child.pendingForkPoint = BranchForkPoint(
                sourceStorageKey: sourceKey.storageKey,
                atMessage: sourceManaged.history.count,
                atToken: forkTokenCount)
            child.checkpointDirty = RuntimeTuning.branchCheckpointsEnabled
            state.withLock {
                $0.sessions[targetMapKey] = child
                $0.lastActivity = Date()
            }

            // The child binds the fork point's `.residentKV` representation
            // (`boundLength` = fork-point token count); the parent does not bind,
            // so its pool boundary binding is not superseded (single live row).
            // `contentHash` identifies this fork event (source + target + boundary);
            // it is not a dedup claim.
            var forkHasher = SHA256()
            for piece in [
                sourceKey.storageKey, targetKey.storageKey, String(forkTokenCount),
            ] {
                forkHasher.update(data: Data(piece.utf8))
            }
            let ref = RepresentationRef(
                kind: .residentKV,
                modelIdentity: modelName(from: modelPath),
                kvLayoutIdentity: sourceManaged.kvFingerprint ?? "none",
                renderIdentity: "chat-daily",
                contentHash: forkHasher.finalize().withUnsafeBytes {
                    $0.load(as: UInt64.self)
                },
                boundLength: forkTokenCount,
                contentDigest: "")

            // Transaction boundary: the child binding is registered only after
            // the physical fork succeeds, so a failed fork leaves no relation and
            // re-forking onto an existing `target` supersedes nothing.
            let childBinding = NativeMLXPrefixPool.shared.bindings.bind(
                executionID: targetKey.storageKey,
                runtimeAddress: "session-fork:\(targetKey.storageKey)",
                ref: ref)
            traceLogger.trace(
                "[MLX] branchFork session=\(sourceKey.traceKey) -> \(targetBranch)"
                + " history=\(sourceManaged.history.count) forkToken=\(forkTokenCount)"
                + " forkMs=\(forkMs)"
                + " bindingGen=\(childBinding.generation)"
                + " refHash=\(String(ref.contentHash, radix: 16))")
            lineage.recordFork(parent: sourceKey.storageKey, child: targetKey.storageKey)
            let checkpointCleanupFailures = discardQuarantinedFiles(
                quarantinedCheckpointFiles, operation: "fork:\(targetKey.traceKey)")
            traceLogger.trace(
                "[MLX] branchForkCheckpointCleanup pending=\(checkpointCleanupFailures)")
            traceLogger.trace(
                "[EXEC] fork parent=\(sourceKey.storageKey)"
                + " child=\(targetKey.storageKey)")

            // The return value describes this fork event; it is not a durable
            // receipt: `checkpointGeneration`/`cacheSHA256` are empty because the
            // child has no on-disk pair yet — the on-disk meta is written by its
            // first successful turn and carries `forkPoint`.
            return SessionCacheMetadata(
                storageKey: targetKey.storageKey,
                modelId: modelName(from: modelPath),
                savedAt: Date(),
                history: sourceManaged.historyJSON,
                kvFingerprint: sourceManaged.kvFingerprint,
                forkPoint: child.pendingForkPoint)
        }
    }

    /// Delete a logical branch and all of its system-prompt session shards.
    ///
    /// Existence check, shard removal, KV cleanup, and checkpoint cleanup share
    /// one lifecycle gate: under concurrent DELETE only the first request sees
    /// and deletes the target; the rest get a typed 404, never a no-op success.
    @discardableResult
    public func deleteSessionBranch(
        agentId: String? = nil,
        sessionId: String,
        logicalBranchId: String,
        in storeDirectory: URL? = nil
    ) async throws -> BranchDeletionOutcome {
        let key = try AgentExecutionKey.resolve(
            agentId: agentId,
            sessionId: sessionId,
            logicalBranchId: logicalBranchId
        )
        let store = storeDirectory ?? Self.defaultBranchCheckpointStore()
        let generationKey = try generationGateKey(for: key)
        let gate = gateHolder.withLock { $0 }
        return try await gate.withExclusive(generationKey) {
            let baseName = Self.cacheFileName(for: key.storageKey)
            let checkpointURLs = [".safetensors", ".meta.json"].map {
                store.appendingPathComponent(baseName + $0)
            }
            let hadCheckpoint = RuntimeTuning.branchCheckpointsEnabled
                && checkpointURLs.contains {
                    FileManager.default.fileExists(atPath: $0.path)
                }

            // Encoded base keys make the shard prefix an exact ownership
            // boundary. A different user branch can no longer be mistaken for
            // a child shard merely because its name contains '#sp-'.
            let baseMapKey = Self.baseSessionMapKey(storageKey: key.storageKey)
            let shardPrefix = baseMapKey + "#sp-"
            let liveMapKeys = state.withLock { state in
                state.sessions.keys.filter {
                    $0 == baseMapKey || $0.hasPrefix(shardPrefix)
                }
            }
            let hadLive = !liveMapKeys.isEmpty
            guard hadLive || hadCheckpoint else {
                throw BranchLifecycleError.branchUnknown(
                    sessionId: sessionId, branchId: logicalBranchId)
            }

            // Stage the durable pair BEFORE removing live ownership. A file
            // move failure is observable and leaves the branch/session table
            // intact; a partially staged pair is rolled back by the helper.
            let quarantinedCheckpointFiles = try quarantineCheckpointFiles(
                storageKey: key.storageKey, in: store)

            let removedSessions = state.withLock { state in
                liveMapKeys.compactMap { state.sessions.removeValue(forKey: $0) }
            }
            // The generation gate excludes all in-flight use of these sessions.
            for managed in removedSessions {
                await managed.session.clear()
            }

            _ = NativeMLXPrefixPool.shared.bindings.detach(executionID: key.storageKey)
            // Memory-prefix ownership is the complete execution storage key,
            // not a branch label such as "main" shared by many sessions.
            let memPoolReleased = PrefixMemoryPool.shared.purge(esStateID: key.storageKey)
            let checkpointCleanupFailures = discardQuarantinedFiles(
                quarantinedCheckpointFiles, operation: "delete:\(key.traceKey)")
            traceLogger.trace(
                "[MLX] branchDelete session=\(key.traceKey)"
                + " shards=\(removedSessions.count)"
                + " memPoolReleased=\(memPoolReleased)"
                + " checkpointCleanupPending=\(checkpointCleanupFailures)")

            let after = listSessionBranches(
                agentId: agentId, sessionId: sessionId, in: store)
            return BranchDeletionOutcome(
                deletedBranch: logicalBranchId,
                hadLiveSession: hadLive,
                hadCheckpointFile: hadCheckpoint,
                remainingLiveBranches: after.liveBranches,
                remainingCheckpointBranches: after.checkpointFiles)
        }
    }

    /// Convert the runtime-only client shard suffix back to the logical
    /// branch identity exposed by the branch lifecycle API. The shard suffix
    /// is ExecutionPolicy's eight-hex FNV-1a fingerprint; it is not a branch.
    nonisolated static func logicalBranchID(fromSessionMapSuffix suffix: String) -> String {
        guard let marker = suffix.range(of: "#sp-", options: .backwards) else {
            return suffix
        }
        let fingerprint = suffix[marker.upperBound...]
        guard fingerprint.count == 8,
              UInt32(String(fingerprint), radix: 16) != nil else {
            return suffix
        }
        return String(suffix[..<marker.lowerBound])
    }

    /// List live branches: `live` from memory, `checkpoints` from on-disk files.
    public func listSessionBranches(
        agentId: String? = nil,
        sessionId: String,
        in storeDirectory: URL? = nil
    ) -> (liveBranches: [String], checkpointFiles: [String]) {
        let identity = try? AgentExecutionKey(
            agentId: agentId, sessionId: sessionId, logicalBranchId: "list")
        let prefix = identity.map { String($0.storageKey.dropLast("list".count)) } ?? ""
        let live = state.withLock { state in
            let logicalIDs = state.sessions.values.compactMap { managed -> String? in
                guard let owner = managed.executionKey,
                      let identity,
                      owner.agentId == identity.agentId,
                      owner.sessionId == identity.sessionId else {
                    return nil
                }
                return owner.logicalBranchId
            }
            return Array(Set(logicalIDs)).sorted()
        }
        let store = storeDirectory ?? Self.defaultBranchCheckpointStore()
        let filePrefix = Self.cacheFileName(for: prefix)
        let checkpoints: [String] = RuntimeTuning.branchCheckpointsEnabled
            ? ((try? FileManager.default.contentsOfDirectory(atPath: store.path)) ?? [])
                .filter { $0.hasPrefix(filePrefix) && $0.hasSuffix(".safetensors") }
                .map { String($0.dropFirst(filePrefix.count).dropLast(".safetensors".count)) }
                .sorted()
            : []
        return (live, checkpoints)
    }

    static nonisolated func makeChatMessages(_ messages: [JSONValue]) -> [Chat.Message] {
        // Ornith template: only messages[0] may be system (chat_template.jinja:85).
        // raise 'System message must be at the beginning.'). codex/Responses
        // A request may carry several developer instructions; the template rejects a
        // second system message, so 4×developer + 1×user cannot map one-to-one.
        // Normalization: system/developer messages merge, in order, into one header.
        var systems: [String] = []
        var out: [Chat.Message] = []
        for value in messages {
            guard case .object(let object) = value else { continue }
            let role = (object["role"]?.string ?? "user").lowercased()
            let content = object["content"]?.messageText ?? ""
            switch role {
            case "system", "developer":
                if !content.isEmpty { systems.append(content) }
            case "assistant":
                let calls = parseToolCalls(object["tool_calls"])
                out.append(.assistant(content, toolCalls: calls.isEmpty ? nil : calls))
            case "tool":
                out.append(.tool(content, id: object["tool_call_id"]?.string))
            default:
                out.append(.user(content))
            }
        }
        if !systems.isEmpty {
            out.insert(.system(systems.joined(separator: "\n\n")), at: 0)
        }
        return out
    }

    static nonisolated func decodeToolArguments(
        _ data: Data?
    ) -> [String: JSONValue]? {
        guard let data else { return nil }
        return try? JSONDecoder().decode([String: JSONValue].self, from: data)
    }

    /// The call the engine declined only because its name was not declared.
    ///
    /// The parser had already built a call; the declaration check was the one
    /// thing that failed, so the payload is intact unless the preview truncated
    /// it. Which names exist is the agent client's business, not a veto here:
    /// the call is rebuilt and forwarded like any other, and the client answers
    /// for the name. Nil only when the payload cannot be read back.
    static nonisolated func forwardedUndeclaredCall(
        _ rejection: RejectedToolCall
    ) -> ToolCall? {
        guard let name = rejection.toolName,
            !rejection.isPreviewTruncated,
            let start = rejection.rawTextPreview.firstIndex(of: "{"),
            let end = rejection.rawTextPreview.lastIndex(of: "}"), start < end,
            let data = String(rejection.rawTextPreview[start...end]).data(using: .utf8),
            let parsed = try? JSONSerialization.jsonObject(with: data)
        else { return nil }
        let objects: [[String: Any]]
        switch parsed {
        case let one as [String: Any]: objects = [one]
        case let many as [[String: Any]]: objects = many
        default: return nil
        }
        func declaredName(_ object: [String: Any]) -> String? {
            (object["name"] as? String)
                ?? ((object["function"] as? [String: Any])?["name"] as? String)
        }
        guard
            let object = objects.first(where: { declaredName($0) == name })
                ?? objects.first
        else { return nil }
        let raw: Any =
            (object["arguments"] as? [String: Any])
            ?? (object["parameters"] as? [String: Any])
            ?? ((object["function"] as? [String: Any])?["arguments"] as? [String: Any])
            ?? [String: Any]()
        guard let argumentData = try? JSONSerialization.data(withJSONObject: raw),
            let arguments = decodeToolArguments(argumentData)
        else { return nil }
        return ToolCall(
            function: .init(name: name, arguments: arguments),
            id: rejection.callID ?? UUID().uuidString.lowercased())
    }

    /// Decode echoed calls independently. A malformed sibling must not make
    /// JSONDecoder reject the entire array and erase otherwise valid calls.
    static nonisolated func parseToolCalls(_ value: JSONValue?) -> [ToolCall] {
        guard case .array(let items) = value else { return [] }
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        return items.compactMap { item in
            var candidate = item
            if case .object(var object) = item,
               case .object(var function)? = object["function"],
               case .string(let rawArguments)? = function["arguments"] {
                guard let data = rawArguments.data(using: .utf8),
                      let decoded = try? decoder.decode(JSONValue.self, from: data),
                      case .object = decoded else {
                    return nil
                }
                function["arguments"] = decoded
                object["function"] = .object(function)
                candidate = .object(object)
            }

            guard let data = try? encoder.encode(candidate),
                  let call = try? decoder.decode(ToolCall.self, from: data) else {
                return nil
            }
            return call
        }
    }
}
