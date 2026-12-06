import Foundation
import Synchronization

/// One Agent's request shape, measured from its own traffic. An Agent is an entry
/// in `~/.simigo/agent_context_profiles.json`, not a code path: the digest path
/// asks this table which user blocks are the client's own scaffolding rather than
/// a question. Registering a new client is a probe plus one entry.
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

/// Shape table shared by every wire. The file is parsed once per modification of
/// `agent_context_profiles.json`; a lookup costs one `stat`. The prefixes are
/// literal, so the union across shapes is exact and no per-request Agent
/// identification is needed to answer "is this text a question".
nonisolated final class AgentShapeTable: @unchecked Sendable {
    static let shared = AgentShapeTable()

    /// The three shapes measured on 2026-11/12. A machine without the file runs
    /// on exactly this table, so zero configuration is the old behaviour.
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

    private struct State {
        var profiles: [AgentShapeProfile]
        var stamp: Date?
    }

    private let state = Mutex(State(profiles: AgentShapeTable.builtIn))
    private let path: String

    init(path: String? = nil) {
        if let path {
            self.path = path
        } else if let override = ProcessInfo.processInfo.environment["SIMIGO_AGENT_PROFILES"],
                  !override.isEmpty {
            self.path = override
        } else {
            self.path = ("~/.simigo/agent_context_profiles.json" as NSString)
                .expandingTildeInPath
        }
    }

    var filePath: String { path }

    /// Shapes in effect. Re-read only when the file's mtime moves, so editing the
    /// table takes effect on the next request without a parse per request.
    func profiles() -> [AgentShapeProfile] {
        let stamp = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate]
            as? Date
        return state.withLock { current in
            guard current.stamp != stamp else { return current.profiles }
            current.stamp = stamp
            if let loaded = Self.load(path), !loaded.isEmpty {
                current.profiles = loaded
            }
            return current.profiles
        }
    }

    /// Which client preambles to treat as re-sent scaffolding.
    var volatileMarkers: [String] {
        if let raw = ProcessInfo.processInfo.environment["SIMIGO_CLIENT_PREFIX_MARKERS"] {
            let list = raw.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if !list.isEmpty { return list }
        }
        let markers = profiles().flatMap(\.envPrefixes)
        return markers.isEmpty ? ["<environment_context>", "<system-reminder>"] : markers
    }

    /// Every non-question opener in effect: the registered shapes plus the
    /// compaction-summary openers any client may append behind its question.
    var nonQuestionPrefixes: [String] {
        profiles().flatMap(\.nonQuestionPrefixes) + Self.sharedNonQuestionPrefixes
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
        return profiles().flatMap(\.compactionRequestPrefixes).contains {
            body.hasPrefix($0)
        }
    }

    /// Reads `profiles` from the JSON document, each entry layered over the
    /// built-in shape of the same Agent. A hand-edited entry that omits a key
    /// therefore keeps the measured default instead of silently losing it — a
    /// half-filled entry must not disable a client's compaction handling.
    /// `anchors` is the measured-shape block; its `non_question_prefixes` sets the
    /// same field the flat key sets.
    static func load(_ path: String) -> [AgentShapeProfile]? {
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["profiles"] as? [[String: Any]]
        else { return nil }
        let profiles = entries.compactMap { entry -> AgentShapeProfile? in
            guard let agent = entry["agent"] as? String, !agent.isEmpty else { return nil }
            let base = builtIn.first {
                $0.agent.caseInsensitiveCompare(agent) == .orderedSame
            } ?? AgentShapeProfile(
                agent: agent, envPrefixes: [], nonQuestionPrefixes: [],
                compactionRequestPrefixes: [])
            let anchors = entry["anchors"] as? [String: Any] ?? [:]
            return AgentShapeProfile(
                agent: agent,
                envPrefixes: entry["env_prefixes"] as? [String] ?? base.envPrefixes,
                nonQuestionPrefixes: (entry["non_question_prefixes"] as? [String])
                    ?? (anchors["non_question_prefixes"] as? [String])
                    ?? base.nonQuestionPrefixes,
                compactionRequestPrefixes:
                    entry["compaction_request_prefixes"] as? [String]
                        ?? base.compactionRequestPrefixes)
        }
        return profiles.isEmpty ? nil : profiles
    }
}
