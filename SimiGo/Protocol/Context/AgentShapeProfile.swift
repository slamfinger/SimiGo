import Foundation

/// The openers that are not a question, whoever sent them.
///
/// Shape is decided by topology, not by client name: a block that is only envelope
/// tags is a carrier, the last remaining `user` block is the question, and a
/// summary-sized block behind it is demoted. Only two literals survive here, and
/// both are cross-client protocol strings rather than per-Agent data — any client
/// that relays a compaction writes the same sentence.
nonisolated final class AgentShapeTable: @unchecked Sendable {
    static let shared = AgentShapeTable()

    /// A compaction summary rides behind the in-flight question, so its opener is a
    /// non-question marker whichever client sent it.
    private static let nonQuestionOpeners = [
        "Another language model started to solve this problem"
    ]

    /// The client's own compaction request: served like any completion, but not a
    /// conversation turn.
    private static let compactionRequestOpeners = [
        "You are performing a CONTEXT CHECKPOINT COMPACTION"
    ]

    /// Every non-question opener in effect.
    var nonQuestionPrefixes: [String] { Self.nonQuestionOpeners }

    /// True when a `user` message is the client's own carrier, not a demand.
    func isNonQuestion(_ text: String) -> Bool {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return false }
        return Self.nonQuestionOpeners.contains { body.hasPrefix($0) }
    }

    /// True when the text opens the client's compaction request.
    func opensCompactionRequest(_ text: String) -> Bool {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return false }
        return Self.compactionRequestOpeners.contains { body.hasPrefix($0) }
    }
}
