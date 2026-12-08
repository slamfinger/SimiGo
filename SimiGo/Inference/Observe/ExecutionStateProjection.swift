import Foundation
import CryptoKit

/// Read-only projection of the Execution State engine: the view reflects the live engine.
///
/// Pure data snapshot: NativeMLX copies the session table under the state lock;
/// lineage is snapshotted first under ExecutionLineage's own lock — weakly
/// consistent and display-only, as the two sources share no atomic boundary.
/// No behavior, no IO, no execution semantics: it feeds no reuse/restore/eviction
/// decision, only display. External/cloud backends have no state, so projection is nil.
nonisolated public struct EngineExecutionStateSnapshot: Sendable {
    nonisolated public struct SessionCard: Sendable {
        /// List identity: the full session-table key (including the client-split shard
        /// suffix), unique at dictionary-key level. Display labels are lossily compressed
        /// and can collide, so identity and display must stay separate — ForEach must not
        /// use label as its id.
        public let mapKey: String
        /// Compact display key: traceKey convention plus the client-split shard suffix.
        public let label: String
        /// Number of message-level ledger entries (history).
        public let historyCount: Int
        /// Session restored from a checkpoint: raw cache only, the vendor side keeps no ledger.
        public let isRestoredSnapshot: Bool
        /// Live execution is newer than the durable checkpoint; the suspend-retry path persists it.
        public let checkpointDirty: Bool
        /// Per-request session (`*-request:UUID`); never reused across requests.
        public let requestScoped: Bool
        public let lastActivity: Date
    }

    public let isRunning: Bool
    public let pendingRequests: Int
    public let activeGenerations: Int
    public let sessions: [SessionCard]
    public let lineageRecords: [ExecutionRecord]
    public let forks: [BranchForkEvent]

    /// mapKey → compact display key: mirrors AgentExecutionKey.traceKey semantics
    /// (default agent omitted, session id folded to its last ≤6 characters); a
    /// non-standard storageKey degrades to its last 12 characters. The client-split
    /// shard suffix (#fingerprint) is kept verbatim so shards stay distinguishable.
    nonisolated public static func compactLabel(mapKey: String) -> String {
        var base = mapKey
        var shard = ""
        if let hashIndex = mapKey.firstIndex(of: "#") {
            base = String(mapKey[mapKey.startIndex..<hashIndex])
            shard = String(mapKey[hashIndex...])
        }
        let parts = base.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3 else { return String(base.suffix(12)) + shard }
        let agent = parts[0] == "default" ? "" : parts[0] + "/"
        var block = parts[1].split(separator: "-").last.map(String.init) ?? parts[1]
        if block.count > 6 { block = String(block.suffix(6)) }
        return agent + block + "/" + parts[2] + shard
    }

    /// Session card label: when executionKey is present its traceKey is
    /// authoritative and the client-split shard suffix is restored from the
    /// storageKey prefix difference, as sessionClientSplit traces do; otherwise it
    /// derives from mapKey. internal: the signature takes AgentExecutionKey.
    nonisolated static func label(mapKey: String, executionKey: AgentExecutionKey?) -> String {
        guard let executionKey else { return compactLabel(mapKey: mapKey) }
        var label = executionKey.traceKey
        if mapKey.hasPrefix(executionKey.storageKey + "#") {
            label += String(mapKey.dropFirst(executionKey.storageKey.count))
        }
        return label
    }

    /// Fork provenance display id: compact label plus a stable digest suffix of the
    /// full storageKey. compactLabel is lossy — same agent, same session tail and
    /// same branch collide, so fork rows would render identically on label alone;
    /// the digest makes differing full keys visually distinguishable. Identity
    /// stays mapKey / checkpoint meta, and no collision-free guarantee is implied
    /// (32-bit digest, negligible at realistic session counts). Ordinary session
    /// cards keep the existing traceKey rules and are unaffected.
    nonisolated public static func forkProvenanceLabel(storageKey: String) -> String {
        compactLabel(mapKey: storageKey) + "~" + digestSuffix(storageKey)
    }

    /// First 4 bytes of SHA-256 (8 hex); the ~ prefix separates it from the session tail.
    nonisolated static func digestSuffix(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .prefix(4)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
