import Foundation
#if SIMIGO_CORE_PACKAGE
import SimiGoInferenceHost
#endif

// Values the fork-branch handler carries across the wire boundary:
// `HTTPServer.ForkBranchHandler` returns `SessionCacheMetadata`, so the two
// types live apart from the engine that writes them.

/// Transcript sidecar metadata for a KV cache snapshot.
/// The cache file itself is defined by the official `saveCache`; this structure records
/// only the session continuity metadata (message-level transcript) required by SimiGo's
/// restore delta contract, not a token ledger.
nonisolated public struct SessionCacheMetadata: Codable, Sendable {
    public var storageKey: String
    public var modelId: String
    public var savedAt: Date
    public var history: [JSONValue]
    /// KV config fingerprint of the session at save time. Restoring a session must
    /// carry the fingerprint; without it, the reuse check sees nil ≠ current fingerprint
    /// → reuseMiss → full rebuild, wiping out roll-forward gains.
    /// Optional + decodeIfPresent: old-format files missing this key decode to nil,
    /// maintaining backward compatibility.
    public var kvFingerprint: String?
    /// Checkpoint generation identity. It is generated for each successful
    /// save and copied with the checkpoint during fork.
    public var checkpointGeneration: String?
    /// SHA-256 of the official .safetensors bytes for this generation.
    /// Restore is fail-closed when the sidecar and cache do not match.
    public var cacheSHA256: String?
    /// FORK-2 (STEP-10): the branch point this copy was created from, when
    /// the copy was registered by forkSessionBranch. Optional + decodeIfPresent:
    /// files saved outside a fork (and pre-STEP-10 files) decode without it.
    public var forkPoint: BranchForkPoint?

    public init(
        storageKey: String,
        modelId: String,
        savedAt: Date,
        history: [JSONValue],
        kvFingerprint: String? = nil,
        checkpointGeneration: String? = nil,
        cacheSHA256: String? = nil,
        forkPoint: BranchForkPoint? = nil
    ) {
        self.storageKey = storageKey
        self.modelId = modelId
        self.savedAt = savedAt
        self.history = history
        self.kvFingerprint = kvFingerprint
        self.checkpointGeneration = checkpointGeneration
        self.cacheSHA256 = cacheSHA256
        self.forkPoint = forkPoint
    }
}

/// FORK-2: the persisted fork point of a branch checkpoint — WHERE the copy
/// branched from, in both message and token units of the SOURCE at fork time.
nonisolated public struct BranchForkPoint: Codable, Sendable, Equatable {
    public var sourceStorageKey: String
    public var atMessage: Int
    public var atToken: Int

    public init(sourceStorageKey: String, atMessage: Int, atToken: Int) {
        self.sourceStorageKey = sourceStorageKey
        self.atMessage = atMessage
        self.atToken = atToken
    }
}
