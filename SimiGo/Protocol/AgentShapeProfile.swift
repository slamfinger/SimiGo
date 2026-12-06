import Foundation
import SimiGoRuntimeContract
import Synchronization

/// One Agent's request shape, measured from its own traffic. An Agent is a key
/// in `<managed root>/prompt/agent_shapes.json`, not a code path: the digest path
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

/// One section of a client's request as it was actually sent: how big it is and
/// how it opens. Measurement only — nothing here is compared or enforced.
nonisolated struct AgentPromptSection: Sendable, Equatable {
    let chars: Int
    let head: String

    init(_ text: String, limit: Int = 80) {
        let flat = text.split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        chars = text.count
        head = flat.count <= limit ? flat : String(flat.prefix(limit)) + "…"
    }

    var json: [String: Any] { ["chars": chars, "head": head] }
}

/// A request in the four sections every agent wire carries. Written once per
/// Agent so the file starts as a copy of the client's real prompt instead of an
/// empty template.
nonisolated struct AgentPromptSections: Sendable, Equatable {
    let system: AgentPromptSection
    let tools: AgentPromptSection
    let user: AgentPromptSection
    let reply: AgentPromptSection

    static let empty = AgentPromptSections(
        system: AgentPromptSection(""), tools: AgentPromptSection(""),
        user: AgentPromptSection(""), reply: AgentPromptSection(""))

    var json: [String: Any] {
        ["sys": system.json, "tools": tools.json,
         "user": user.json, "reply": reply.json]
    }

    /// The same four keys, named as the request carries them.
    static let keys = ["sys", "tools", "user", "reply"]
}

/// Shape table shared by every wire. The file is parsed once per modification of
/// `agent_shapes.json`; a lookup costs one `stat`. The prefixes are literal, so
/// the union across shapes is exact and no per-request Agent identification is
/// needed to answer "is this text a question".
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

    /// The two positions SimiGo rewrites, named at the top of the file so an
    /// editor knows what it is editing: `digest` is the block header a rebuilt
    /// prefix is written under, `prefix` is the per-Agent key holding the carrier
    /// prefixes. Neither is a client name, so neither changes per Agent.
    static let replaceAnchors: [String: String] = [
        "digest": ESISDatabase.forkRebuildHeader,
        "prefix": "env_prefixes",
    ]

    private struct State {
        var profiles: [AgentShapeProfile]
        var stamp: Date?
        /// Agents already offered to the file in this process: the write is one
        /// stat plus one read, and a turn never repeats it.
        var recorded: Set<String> = []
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
            self.path = ManagedPaths.managedRoot()
                .appendingPathComponent("prompt/agent_shapes.json").path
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

    /// Records an Agent's prompt anatomy the first time that Agent is seen, so the
    /// file a human edits is what the client really sends. An entry that already
    /// exists belongs to the user: it is never rewritten, so a hand edit is not
    /// undone by the next turn. Best effort — a read-only home must not fail a
    /// request.
    func observe(agent: String, sections: AgentPromptSections) {
        let name = agent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let seen = state.withLock { current -> Bool in
            !current.recorded.insert(name).inserted
        }
        guard !seen else { return }
        var document = Self.document(at: path)
        guard document[name] == nil else { return }
        document["replace"] = Self.replaceAnchors
        for profile in Self.builtIn where document[profile.agent] == nil {
            document[profile.agent] = Self.entry(profile, sections: .empty)
        }
        let known = Self.builtIn.first { $0.agent.caseInsensitiveCompare(name) == .orderedSame }
            ?? AgentShapeProfile(
                agent: name, envPrefixes: [], nonQuestionPrefixes: [],
                compactionRequestPrefixes: [])
        document[name] = Self.entry(known, sections: sections)
        Self.write(document, to: path)
    }

    /// Reads the file. Every top-level key except `replace` is an Agent name;
    /// its entry layers over the built-in shape of the same Agent, so a
    /// hand-edited entry that omits a key keeps the measured default instead of
    /// silently losing it — a half-filled entry must not disable a client's
    /// compaction handling. The `sys`/`tools`/`user`/`reply` keys are the probe's
    /// measurement of that Agent's prompt and are not read here.
    static func load(_ path: String) -> [AgentShapeProfile]? {
        let profiles = document(at: path).compactMap { key, value -> AgentShapeProfile? in
            guard key != "replace", let entry = value as? [String: Any] else { return nil }
            let agent = entry["agent"] as? String ?? key
            guard !agent.isEmpty else { return nil }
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

    private static func entry(
        _ profile: AgentShapeProfile, sections: AgentPromptSections
    ) -> [String: Any] {
        var entry: [String: Any] = [
            "env_prefixes": profile.envPrefixes,
            "non_question_prefixes": profile.nonQuestionPrefixes,
            "compaction_request_prefixes": profile.compactionRequestPrefixes,
        ]
        for (key, value) in sections.json { entry[key] = value }
        return entry
    }

    /// The document as JSON, or an empty object when there is no readable file.
    private static func document(at path: String) -> [String: Any] {
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return root
    }

    private static func write(_ document: [String: Any], to path: String) {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // `replace` first: the two positions are what an editor looks for, and a
        // key-sorted document would bury them after the Agent names. Every other
        // key is alphabetical so two runs produce the same bytes.
        let order = ["replace"] + document.keys.filter { $0 != "replace" }.sorted()
        let body = order.compactMap { key -> String? in
            guard let value = document[key],
                  let data = try? JSONSerialization.data(
                    withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
                  let text = String(data: data, encoding: .utf8)
            else { return nil }
            let indented = text.split(separator: "\n")
                .map { "  " + $0 }
                .joined(separator: "\n")
            return "  \(quote(key)) : \(indented.trimmingCharacters(in: .whitespaces))"
        }
        let json = "{\n" + body.joined(separator: ",\n") + "\n}\n"
        try? Data(json.utf8).write(to: url, options: .atomic)
    }

    private static func quote(_ key: String) -> String {
        let escaped = key
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
