import Foundation

/// Content-addressing primitive for fork points.
///
/// A fork point is addressed by the digest chain tail content hash: its physical
/// address derives only from the covered prefix's content commitment and must
/// not mix in session or branch identity (`storageKey`, branch id are identity,
/// not content). Hashing `[sourceStorageKey, targetStorageKey, tokenCount]`
/// gives identical prefixes different addresses across branches and cannot
/// distinguish different content sharing length and id, decoupling the
/// physical fork point from the semantic ledger.
///
/// This primitive shares content addressing with the disk and memory pools:
/// streams encode with `PrefixMessageChain` (byte-identical to the daily path's
/// end-of-turn export); commitments use `PrefixChain.hash` (fast index) plus
/// `PrefixChain.contentDigest` (SHA-256, used for authorization comparison).
/// Its triple feeds `SettlementKVBinding.Representation` for poolKey components.
///
/// No model dependency, no IO, pure function. The caller owns the causal
/// semantics of message order and `boundLength` (the fork point token count);
/// this function does not interpret the count or check it against the stream.
public enum ForkPointAddress {

    /// Fork point address: content commitment of all messages before the fork point.
    ///
    /// - Parameter messages: Covered-prefix stream (role plus content); order is
    ///   chain order. Encoding matches `PrefixMessageChain.stream` exactly.
    /// - Returns: `boundaryHash` = message-chain hash (fast index);
    ///   `contentDigest` = SHA-256 content commitment (64 hex, for auth comparison).
    public static func digest(
        messages: [(role: String, content: String)]
    ) -> (boundaryHash: UInt64, contentDigest: String) {
        let stream = PrefixMessageChain.stream(messages)
        return (
            PrefixChain.hash(stream),
            PrefixChain.contentDigest(stream, domain: .messageSequence)
        )
    }
}
