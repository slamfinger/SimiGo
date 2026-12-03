import Foundation

/// Routing criterion for a model id. Single source of truth: app-side protocol parsing,
/// settings panel, engine selection, and in-package IS route attribution all read it.
///
/// Cloud uses the model name itself (`deepseek-v4.1-flash-1017`); a local model is
/// the HuggingFace `org/name` form, e.g. `mlx-community/Qwen3-Coder-30B-A3B-4bit`,
/// rebuilt from the cache directory `models--<org>--<repo>` by splitting on `--`
/// and joining with `/`. Routing needs only a `/` test: no `cloud:` prefix or lookup.
///
/// The colon in `cloud:` makes codex's OTEL reject the entire tag, e.g. `
/// `metrics histogram [codex.turn.token_usage] failed: tag value contains
/// invalid characters: cloud:deepseek-v4.1-flash-1017`: token usage, turn counts,
/// and hook latency metrics are all dropped; the goal: count only tokens saved.
/// The colon in a URL path must be escaped as `%3A`; the hazard then disappears.
///
/// `cloud:` ids stay accepted: `normalize` strips `cloud:`, resolves the directory,
/// records a trace, and a rename never rejects a round or invalidates reuse.
/// IS history unaffected: `chat_messages.model` / `turn_digests.model` are append-only,
/// never rewritten; model digest required by 5 reuse contracts matches no cloud id.
public enum ModelRouteID {
    /// IS host pseudo-model id: not a model, cannot infer, belongs to neither side.
    public static let informationSpace = "simigo-information-space"
    /// Alias for this machine's "current model". Hardware allows only one local engine
    /// to serve at a time, so Agent config needs no list of local org/name entries:
    /// this one name suffices; SimiGo resolves it to the model serving now. Changing
    /// models is a settings-panel concern, not a per-client config concern.
    public static let localAlias = "local"
    /// Cloud prefix only to normalize legacy ids to the current criterion; unpublished.
    public static let legacyCloudPrefix = "cloud:"

    public static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(legacyCloudPrefix) else { return trimmed }
        return String(trimmed.dropFirst(legacyCloudPrefix.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func isCloud(_ id: String) -> Bool {
        let normalized = normalize(id)
        return !normalized.isEmpty
            && normalized != informationSpace
            && normalized != localAlias
            && !normalized.contains("/")
    }
}
