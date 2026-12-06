import Foundation

/// One Agent's request shape, as the runtime needs it: which `user` blocks are the
/// client's own scaffolding rather than a question, and which opener begins that
/// client's own compaction request.
///
/// This is a runtime table, not a measurement. Three clients needed it — codex,
/// zcode, qoder — and their prefixes are what the render path reads. A client with a
/// new opener is a new entry here; nothing adapts to a client on its own.
nonisolated struct AgentShapeProfile: Sendable, Equatable {
    let agent: String
    /// Client preamble re-sent as a `user` message on every request.
    let envPrefixes: [String]
    /// `user` messages that open like this are never the turn's question:
    /// a client's own compaction summary, our rebuild block.
    let nonQuestionPrefixes: [String]
    /// Openers of the client's own compaction request.
    let compactionRequestPrefixes: [String]
}

/// The shape table shared by every wire. The prefixes are literal, so the union
/// across shapes is exact and no per-request Agent identification is needed to
/// answer "is this text a question".
nonisolated final class AgentShapeTable: @unchecked Sendable {
    static let shared = AgentShapeTable()

    /// The three shapes measured on 2026-11/12. Zero configuration is the whole
    /// table: a machine with no file, no env and no client name runs on these.
    static let builtIn: [AgentShapeProfile] = [
        AgentShapeProfile(
            agent: "codex",
            envPrefixes: ["<environment_context>"],
            nonQuestionPrefixes: [],
            compactionRequestPrefixes: [
                "You are performing a CONTEXT CHECKPOINT COMPACTION"]),
        AgentShapeProfile(
            agent: "zcode",
            envPrefixes: ["<system-reminder>"],
            nonQuestionPrefixes: [],
            compactionRequestPrefixes: []),
        AgentShapeProfile(
            agent: "qoder",
            envPrefixes: ["<system-reminder>"],
            nonQuestionPrefixes: [
                "Another language model started to solve this problem"],
            compactionRequestPrefixes: []),
    ]

    /// A client's compaction summary rides behind the in-flight question, so its
    /// opener is a non-question marker whichever client sent it: the strings are
    /// disjoint literals, so admitting one costs the others nothing.
    private static let sharedNonQuestionPrefixes = [
        "Another language model started to solve this problem"
    ]

    /// Which client preambles to treat as re-sent scaffolding.
    var volatileMarkers: [String] {
        if let raw = ProcessInfo.processInfo.environment["SIMIGO_CLIENT_PREFIX_MARKERS"] {
            let list = raw.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if !list.isEmpty { return list }
        }
        let markers = Self.builtIn.flatMap(\.envPrefixes)
        return markers.isEmpty ? ["<environment_context>", "<system-reminder>"] : markers
    }

    /// Every non-question opener in effect: the registered shapes plus the
    /// compaction-summary openers any client may append behind its question.
    var nonQuestionPrefixes: [String] {
        Self.builtIn.flatMap(\.nonQuestionPrefixes) + Self.sharedNonQuestionPrefixes
    }

    /// True when a `user` message is the client's own carrier, not a demand.
    func isNonQuestion(_ text: String) -> Bool {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return false }
        return nonQuestionPrefixes.contains { body.hasPrefix($0) }
    }

    /// True when the text opens the client's compaction request.
    func opensCompactionRequest(_ text: String) -> Bool {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return false }
        return Self.builtIn.flatMap(\.compactionRequestPrefixes).contains {
            body.hasPrefix($0)
        }
    }
}
