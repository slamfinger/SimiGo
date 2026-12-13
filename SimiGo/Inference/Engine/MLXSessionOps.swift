import Foundation
import Crypto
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

/// The read-only Execution State projection and the in-process Branch Fork
/// protocol, moved out of NativeMLX.swift to keep the generation file
/// navigable.
extension NativeMLX {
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
                            requestScoped: AgentExecutionKey.isRequestScopedSession(
                                session.executionKey?.storageKey ?? mapKey),
                            lastActivity: session.lastActivity)
                    },
                lineageRecords: lineageSnapshot.records,
                forks: lineageSnapshot.forks)
        }
    }

    // MARK: - Branch Fork (in-process)

    /// Fork `source`'s current execution state into logical branch `target`.
    ///
    /// Live-session forks use the official `ChatSession.fork()`: KV/draft cache
    /// arrays are shared with in-process copy-on-write on first write, so no
    /// disk round-trip (saveCache → GB-scale copy → separate deserialization).
    /// Isolation is pinned by `testInMemoryForkCopyOwnership`; the fork carries
    /// conversation and token ledger — the child is a first-class live session.
    ///
    /// Fork output is memory-only. ES/IS are the continuity authority; a fork
    /// produces a live child in this process, never a disk artifact.
    ///
    /// Overwrite: an existing `target` is overwritten — the pick-winner
    /// promotion flow (pick winner → fork to main → DELETE rest).
    @discardableResult
    public func forkSessionBranch(
        agentId: String? = nil,
        sessionId: String,
        sourceBranch: String,
        targetBranch: String
    ) async throws -> SessionCacheMetadata {
        guard sourceBranch != targetBranch else {
            throw RuntError.generationFailed(
                "fork source and target branch are identical: \(sourceBranch)")
        }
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

            // Overwrite (pick-winner): the old `target` session is cleared to
            // release its KV. A logical branch can own several system-prompt
            // shards; re-fork replaces the whole logical target.
            let sourceBaseMapKey = Self.baseSessionMapKey(storageKey: sourceKey.storageKey)
            let clientSuffix = sourceMapKey.hasPrefix(sourceBaseMapKey + "#sp-")
                ? String(sourceMapKey.dropFirst(sourceBaseMapKey.count))
                : ""
            let targetBaseMapKey = Self.baseSessionMapKey(storageKey: targetKey.storageKey)
            let targetMapKey = targetBaseMapKey + clientSuffix

            // Encoded base keys make this prefix exact even when a user branch
            // contains '#sp-' itself.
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
                thinkingDisabled: sourceManaged.thinkingDisabled)
            child.executionKey = targetKey
            child.inFlightRequestId = operationID
            childLease = child
            childLeaseMapKey = targetMapKey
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
            traceLogger.trace(
                "[EXEC] fork parent=\(sourceKey.storageKey)"
                + " child=\(targetKey.storageKey)")

            // The return value describes this fork event; it is not a durable
            // receipt.
            return SessionCacheMetadata(
                storageKey: targetKey.storageKey,
                modelId: modelName(from: modelPath),
                savedAt: Date(),
                history: sourceManaged.historyJSON,
                kvFingerprint: sourceManaged.kvFingerprint)
        }
    }

    /// Delete a logical branch and all of its system-prompt session shards.
    ///
    /// Existence check, shard removal and KV cleanup share one lifecycle gate:
    /// under concurrent DELETE only the first request sees and deletes the
    /// target; the rest get a typed 404, never a no-op success.
    @discardableResult
    public func deleteSessionBranch(
        agentId: String? = nil,
        sessionId: String,
        logicalBranchId: String
    ) async throws -> BranchDeletionOutcome {
        let key = try AgentExecutionKey.resolve(
            agentId: agentId,
            sessionId: sessionId,
            logicalBranchId: logicalBranchId
        )
        let generationKey = try generationGateKey(for: key)
        let gate = gateHolder.withLock { $0 }
        return try await gate.withExclusive(generationKey) {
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
            guard hadLive else {
                throw BranchLifecycleError.branchUnknown(
                    sessionId: sessionId, branchId: logicalBranchId)
            }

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
            traceLogger.trace(
                "[MLX] branchDelete session=\(key.traceKey)"
                + " shards=\(removedSessions.count)"
                + " memPoolReleased=\(memPoolReleased)")

            let after = listSessionBranches(agentId: agentId, sessionId: sessionId)
            return BranchDeletionOutcome(
                deletedBranch: logicalBranchId,
                hadLiveSession: hadLive,
                remainingLiveBranches: after)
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

    /// List live branches from process memory.
    public func listSessionBranches(
        agentId: String? = nil,
        sessionId: String
    ) -> [String] {
        let identity = try? AgentExecutionKey(
            agentId: agentId, sessionId: sessionId, logicalBranchId: "list")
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
        return live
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
