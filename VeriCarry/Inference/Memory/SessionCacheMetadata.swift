import Foundation
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

// Values the fork-branch handler carries across the wire boundary:
// `HTTPServer.ForkBranchHandler` returns `SessionCacheMetadata`, so the type
// lives apart from the engine that produces it.

/// Description of a live fork's child branch: identity, model, transcript and
/// KV fingerprint. It is not a durable receipt and carries no disk artifact.
nonisolated public struct SessionCacheMetadata: Codable, Sendable {
    public var storageKey: String
    public var modelId: String
    public var savedAt: Date
    public var history: [JSONValue]
    /// KV configuration fingerprint of the source session at fork time.
    public var kvFingerprint: String?

    public init(
        storageKey: String,
        modelId: String,
        savedAt: Date,
        history: [JSONValue],
        kvFingerprint: String? = nil
    ) {
        self.storageKey = storageKey
        self.modelId = modelId
        self.savedAt = savedAt
        self.history = history
        self.kvFingerprint = kvFingerprint
    }
}
