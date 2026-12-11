import Foundation
import SimiGoRuntimeContract
#if SIMIGO_CORE_PACKAGE
import SimiGoModelIdentity
#endif

/// Canonical producer/consumer identity for ES/IS settlement bindings.
///
/// This is the SINGLE source of the fingerprint formula: repo/revision/root
/// provenance plus content digests of every model weight and tokenizer artifact.
/// A hub revision is not accepted as proof that its local cache bytes are intact.
/// The headless G1/G3 driver derives its producer and
/// consumer identities the same way, so a real model's settle -> admit
/// round-trip resolves to an identical `Identity` and verifies instead of
/// spuriously mismatching.
///
/// It is a pure re-derivation from the model snapshot on disk: it does NOT
/// rebind, re-freeze, or re-run any existing batch or experiment, and it opens
/// no second settlement authority — it only produces the `Identity` value that
/// `SettlementIdentityBinding` and `ISAdmission` already consume.
nonisolated enum ProducerIdentity {

    /// SHA-256 (production digest) over canonical sorted-key JSON.
    static func canonicalFingerprint(_ value: Any) -> String {
        SettlementAuthority.canonicalFingerprint(value)
    }

    /// Stable model binding fingerprint: repo/revision/root provenance plus
    /// weight-file content identity. The filesystem path is never identity, but
    /// changed bytes under an unchanged snapshot locator still change the digest.
    static func modelBindingFingerprint(_ identity: [String: Any]) -> String {
        var fields: [String: Any] = [
            "model_repo_id": identity["model_repo_id"] ?? NSNull(),
            "model_revision": identity["model_revision"] ?? NSNull(),
            "model_root_id": identity["model_root_id"] ?? NSNull(),
        ]
        // Repo/revision name the source snapshot, but do not prove that local
        // cache files still contain those bytes. Include the actual weight
        // content identity for hub snapshots and unnamed local directories alike.
        if let weights = identity["model_weights_identity"] {
            fields["model_weights_identity"] = weights
        }
        return canonicalFingerprint(fields)
    }

    /// Resolve source provenance (repoID + revision) via the PRODUCTION
    /// ModelDiscovery and add descriptor-verified content identities for every
    /// weight file under the model directory. Neither a path nor a hub revision
    /// substitutes for the bytes the runtime actually loads.
    static func modelIdentity(fromPath path: String, hubs: [URL]? = nil) -> [String: Any] {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let match = ModelDiscovery.discover(hubs: hubs).first {
            isWithin($0.fileURL.standardizedFileURL.path, url.path)
        }
        var out: [String: Any] = ["model_path": path]
        if let m = match {
            out["model_repo_id"] = m.repoID
            out["model_revision"] = m.revision ?? NSNull()
            out["model_root_id"] = m.rootID
        } else {
            out["model_repo_id"] = NSNull(); out["model_revision"] = NSNull()
        }
        // Always bind actual bytes, including for hub snapshots. Revision is
        // provenance; it cannot detect a local cache blob rewritten in place.
        if let weights = weightsIdentity(fromPath: path) {
            out["model_weights_identity"] = weights
        }
        return out
    }

    /// Weight-file content identity for any model directory, whether or not the
    /// hub layout can also name its source revision.
    ///
    /// Returns nil when the directory holds no readable weight file. nil means
    /// "cannot be named", never "the same as every other unnamed directory":
    /// the caller turns it into `.absent`, which every identity-gated reuse
    /// refuses.
    ///
    /// Digests use GGUFModelIdentity's file-version cache: device, inode, size,
    /// nanosecond mtime and ctime are checked around a descriptor-based read.
    /// A same-size in-place rewrite with a restored mtime therefore cannot reuse
    /// a stale digest.
    static func weightsIdentity(fromPath path: String) -> [[String: Any]]? {
        let dir = URL(fileURLWithPath: path).standardizedFileURL
        let files = weightFiles(in: dir)
        guard !files.isEmpty else { return nil }
        var out: [[String: Any]] = []
        for file in files {
            // Keep the digest and byte count from the same descriptor-verified
            // file version; a second path-based stat could describe a rewrite
            // that happened after the digest was computed.
            guard let resolved = try? GGUFModelIdentity.resolve(path: file.path) else {
                return nil
            }
            out.append([
                "file": file.path.hasPrefix(dir.path + "/")
                    ? String(file.path.dropFirst(dir.path.count + 1))
                    : file.lastPathComponent,
                "size": resolved.byteCount,
                "sha256": resolved.contentSHA256,
            ])
        }
        return out
    }

    private static let weightExtensions: Set<String> = [
        "safetensors", "npz", "bin", "gguf", "ckpt", "pt", "pth", "weights", "metal",
    ]

    private static func weightFiles(in dir: URL) -> [URL] {
        guard let walker = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles])
        else { return [] }
        var out: [URL] = []
        for case let url as URL in walker {
            guard weightExtensions.contains(url.pathExtension.lowercased()) else { continue }
            // Hub snapshots are symlink farms (weight files point into blobs/).
            // `.isRegularFileKey` on the link itself is false, which silently
            // dropped every hub-cached weight and made the producer `.absent`,
            // permanently disabling the physical prefix pool (observed 2026-11-22).
            // Judge regular-file-ness on the resolved target; the content digest
            // below still binds the actual bytes via a descriptor-verified read,
            // so the physical-identity security boundary is unchanged.
            let target = url.resolvingSymlinksInPath()
            guard (try? target.resourceValues(forKeys: [.isRegularFileKey]))?
                .isRegularFile == true
            else { continue }
            out.append(url)
        }
        return out.sorted { $0.path < $1.path }
    }

    /// Tokenizer identity: descriptor-verified content SHA-256 of every tokenizer
    /// artifact present in the snapshot. An empty or partly unreadable artifact
    /// set returns no identity; a filename alone is never a tokenizer identity.
    static func tokenizerIdentity(fromPath path: String) -> [[String: Any]] {
        let dir = URL(fileURLWithPath: path).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDirectory)
        else { return [] }
        if !isDirectory.boolValue {
            // A GGUF checkpoint is a single weight file with the tokenizer
            // embedded, so its identity is the file's content digest — resolved
            // once per file stamp and shared (GGUFModelIdentity caches the hash).
            let attributes = try? FileManager.default.attributesOfItem(atPath: dir.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            guard let gguf = try? GGUFModelIdentity.resolve(path: dir.path) else {
                // Unreadable is not "the same as the name": it is its own
                // answer, and it can never match a hashable file.
                return [[
                    "file": dir.lastPathComponent, "size": size,
                    "content": GGUFModelIdentity.unreadableMarker,
                ]]
            }
            return [[
                "file": dir.lastPathComponent, "sha256": gguf.contentSHA256,
                // Same descriptor-verified version as the digest above: a size
                // read separately from the resolved identity could come from a
                // file version the hash never saw.
                "size": gguf.byteCount,
            ]]
        }
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) else { return [] }
        let tokenizerFiles = files
            .filter {
                let name = $0.lastPathComponent.lowercased()
                return name.contains("tokenizer") || name.contains("vocab")
                    || ["merges.txt", "spiece.model", "sentencepiece.bpe.model",
                        "added_tokens.json", "special_tokens_map.json"].contains(name)
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !tokenizerFiles.isEmpty else { return [] }
        var out: [[String: Any]] = []
        for file in tokenizerFiles {
            // Use the descriptor-verified content resolver so an unreadable or
            // concurrently replaced tokenizer file cannot be silently omitted.
            guard let resolved = try? GGUFModelIdentity.resolve(path: file.path) else {
                return []
            }
            out.append([
                "file": file.lastPathComponent,
                "sha256": resolved.contentSHA256,
                "size": resolved.byteCount,
            ])
        }
        return out
    }

    /// The `Identity` used for BOTH the producer side of a settlement and the
    /// consumer side of a continuation admission for the model resolved at
    /// `path`. Kept identical so a real settle -> admit round-trip verifies.
    ///
    /// A single-file GGUF resolves through `GGUFModelIdentity`: its content
    /// digest IS the identity. The snapshot fingerprint above cannot serve that
    /// case, because for a file outside the hub layout repo/revision are both
    /// null — two checkpoints with the same name and size would bind to the same
    /// producer and admit each other's settlements.
    ///
    /// Both values a runtime needs — the durable model identity and the
    /// producer identity — come from ONE resolution: resolving them separately
    /// let an unreadable checkpoint answer "unreadable" to the producer path and
    /// a name+size fallback to the model-identity path, so the two halves of the
    /// same runtime disagreed about the same file.
    static func identities(
        fromPath path: String, hubs: [URL]? = nil
    ) -> (model: String, producer: SettlementIdentityBinding.Identity) {
        if let gguf = ggufModelIdentity(fromPath: path) {
            return (gguf.modelIdentity, gguf.producer)
        }
        if isRegularFile(path) {
            // A checkpoint whose bytes cannot be read must not fall back to
            // name+size — that is the collision this identity exists to remove.
            // The marker is used on both sides, so the pair stays consistent.
            let marker = GGUFModelIdentity.unreadableMarker(forPath: path)
            let model = GGUFModelIdentity.contentFingerprint(
                sha256: marker, byteCount: byteCount(of: path))
            return (
                model,
                SettlementIdentityBinding.Identity(
                    model: model,
                    tokenizer: GGUFModelIdentity.tokenizerFingerprint(
                        modelContentSHA256: marker)))
        }
        var fields = modelIdentity(fromPath: path, hubs: hubs)
        // A hub revision is provenance, not proof of the bytes currently present
        // in its local snapshot. Always require a readable content identity for
        // every weight file, even when ModelDiscovery found repo/revision.
        let weights = (fields["model_weights_identity"] as? [[String: Any]])
            ?? weightsIdentity(fromPath: path)
        guard let weights, !weights.isEmpty else {
            return ("", SettlementIdentityBinding.Identity.absent)
        }
        fields["model_weights_identity"] = weights

        // An empty or partially unreadable tokenizer artifact set is not a
        // shared tokenizer identity. Without these bytes the physical KV layout
        // cannot be proven compatible, so the pool must fail closed.
        let tokenizer = tokenizerIdentity(fromPath: path)
        guard !tokenizer.isEmpty else {
            return ("", SettlementIdentityBinding.Identity.absent)
        }

        let model = modelBindingFingerprint(fields)
        return (
            model,
            SettlementIdentityBinding.Identity(
                model: model,
                tokenizer: canonicalFingerprint(tokenizer)))
    }

    static func identity(
        fromPath path: String, hubs: [URL]? = nil
    ) -> SettlementIdentityBinding.Identity {
        identities(fromPath: path, hubs: hubs).producer
    }

    /// A single durable identity string for an execution state: the model
    /// binding fingerprint, never the snapshot path. Two states of the same
    /// revision and weight content carry the same value; a changed model or
    /// changed weight bytes do not.
    static func canonicalModelIdentity(fromPath path: String) -> String {
        identities(fromPath: path).model
    }

    /// The content identity of a single-file checkpoint, or nil for a directory
    /// (an MLX snapshot keeps its repo/revision identity) and for a file whose
    /// bytes cannot be read.
    static func ggufModelIdentity(fromPath path: String) -> GGUFModelIdentity? {
        try? GGUFModelIdentity.resolve(path: path)
    }

    private static func isWithin(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    private static func isRegularFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            return false
        }
        return !isDirectory.boolValue
    }

    private static func byteCount(of path: String) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

#if !SIMIGO_CORE_PACKAGE

    /// Drive the authoritative store's IS admission for a live continuation:
    /// recover the verified settled value for `stateID` under the consumer
    /// identity of the model resolved at `modelPath`, or throw a typed,
    /// fail-closed refusal. It returns the FULL `Admitted` record — the value
    /// alone would drop the bindings the settlement gate is required to use —
    /// and throws only the product `ContinuationAdmissionFailure`. Reuses the
    /// existing `ExecutionStateGraphStore.admitContinuation` -> native
    /// `ISAdmission` authority; it opens no second settlement gate or
    /// database.
    @MainActor
    static func recoverForContinuation(
        stateID: String,
        modelPath: String,
        acceptInvalidatedDependency: Bool = false
    ) throws -> ISAdmission.Admitted {
        let store = ExecutionStateGraphStore()
        let consumer = identity(fromPath: modelPath)
        do {
            return try store.admitContinuation(
                stateID: stateID, consumer: consumer,
                acceptInvalidatedDependency: acceptInvalidatedDependency)
        } catch let refusal as ISAdmission.Refusal {
            // Known, typed IS semantic refusal -> business input refusal (422).
            throw ContinuationAdmissionFailure.refused(String(describing: refusal))
        } catch let failure as ContinuationAdmissionFailure {
            // Already-typed terminal (e.g. `unavailable`) passes through unchanged.
            throw failure
        } catch {
            // Contract fix B: an UNEXPECTED internal fault (authority/store
            // unavailable, SQLite/IO failure, unclassified engine error) is NOT a
            // business input refusal. Rethrow it as-is so the route's
            // `continuationAdmissionTerminal` maps it to 500 ADMISSION_ENGINE_ERROR
            // instead of silently downgrading it to 422 INPUT_ADMISSION_REFUSED.
            throw error
        }
    }

    /// Drive the product's single zero-call consumption transaction for an
    /// explicitly named settled result. No engine is named or resolved: the
    /// consumer Execution State is fresh, and every refusal is a typed failure —
    /// nothing falls back to generation here.
    @MainActor
    static func consumeSettlement(
        entry: SettlementConsumptionEntry
    ) throws -> SettlementConsumptionOutcome {
        let store = ExecutionStateGraphStore()
        let request = SettlementConsumption.Request(
            sourceSettlementID: entry.sourceSettlementID,
            consumerStateID: "es-" + UUID().uuidString.lowercased(),
            consumerParentStateID: nil,
            consumerPosition: 1,
            contractID: entry.contractID,
            demandClass: entry.demandClass,
            contractVersion: entry.contractVersion,
            extractField: entry.extractField,
            query: entry.query,
            rootIDs: entry.rootIDs,
            allowRecompute: entry.allowRecompute,
            acceptInvalidatedDependency: entry.acceptInvalidatedDependency,
            resultContractJSON: InformationLoop.chatResultContractJSON,
            consumedAt: Date())
        do {
            switch try store.consumeSettlement(request) {
            case .consumed(let consumed):
                return .consumed(SettlementConsumptionReceipt(
                    consumptionID: consumed.consumptionID,
                    sourceSettlementID: consumed.sourceSettlementID,
                    consumerESStateID: consumed.consumerStateID,
                    consumerSettlementID: consumed.consumerSettlementID,
                    demandID: consumed.demandID,
                    canonicalDigest: consumed.canonicalDigest,
                    value: consumed.value,
                    modelCalls: consumed.modelCalls,
                    reusedExisting: consumed.reusedExisting,
                    contractID: entry.contractID,
                    demandClass: entry.demandClass,
                    contractVersion: entry.contractVersion,
                    extractField: entry.extractField,
                    acceptInvalidatedDependency: entry.acceptInvalidatedDependency,
                    riskNotices: consumed.riskNotices))
            case .recompute(let reason):
                return .recompute(reason: reason)
            }
        } catch let refusal as SettlementConsumption.Refusal {
            throw SettlementConsumptionFailure.refused(
                code: refusal.reasonCode, detail: String(describing: refusal))
        } catch let refusal as ISAdmission.Refusal {
            // Known, typed IS admission verdict -> business refusal (422). Only
            // the enumerated denial reasons are classified here; store and IO
            // faults do not surface as this type and stay 500 below.
            throw Self.consumptionRefusal(refusal)
        } catch ExecutionGraphError.storeUnavailable {
            throw SettlementConsumptionFailure.unavailable
        } catch let failure as SettlementConsumptionFailure {
            throw failure
        } catch {
            throw SettlementConsumptionFailure.engine(
                "authoritative settlement consumption unavailable")
        }
    }

    /// Stable HTTP reason codes for native admission denials. Each case names
    /// WHICH precondition failed, so a consumer can distinguish a tampered
    /// source from an invalidated one or a broken dependency.
    private static func consumptionRefusal(
        _ refusal: ISAdmission.Refusal
    ) -> SettlementConsumptionFailure {
        let code: String
        switch refusal {
        case .noSettlement, .unknownSettlement:
            code = "unknown_source"
        case .digestMismatch:
            code = "source_tampered"
        case .invalidated:
            code = "source_not_valid"
        case .dependencyMissing:
            code = "dependency_missing"
        case .dependencyInvalid:
            code = "dependency_invalid"
        case .producerBinding(let verdict):
            code = verdict.code ?? "identity_binding_refused"
        case .emptyValue:
            code = "empty_value"
        }
        return .refused(code: code, detail: String(describing: refusal))
    }

#else

    /// ponytail: the authoritative Execution State store is not ported in this
    /// stage, so the consumption transaction has nothing to drive and fails
    /// closed as unavailable — no settled value is ever produced off Apple.
    /// Stage 4 supplies the portable store.
    @MainActor
    static func consumeSettlement(
        entry: SettlementConsumptionEntry
    ) throws -> SettlementConsumptionOutcome {
        throw SettlementConsumptionFailure.unavailable
    }

#endif
}
