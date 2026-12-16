import Foundation

/// Routing criterion for a model id. Single source of truth: app-side protocol parsing,
/// settings panel, engine selection, and in-package IS route attribution all read it.
///
/// Two kinds of id reach this type, and they are not the same thing.
///
/// A model weight id names the weights: a cloud id is the provider's own model
/// name (`deepseek-v4.1-flash-1017`), a local one is the HuggingFace `org/name`
/// form (`mlx-community/Qwen3-Coder-30B-A3B-4bit`), rebuilt from the cache
/// directory `models--<org>--<repo>`. `isCloud` is the one `/` test over these.
///
/// An agent-facing id is what a client may ask for: `local` (`localAlias`), which
/// `ModelHubCatalog.resolveAlias` resolves to the model serving now. It carries no
/// lookup here on purpose — this package stays free of the catalog.
///
/// `cloud:` is no longer published: the colon made codex's OTEL drop the whole
/// metric tag. It is still *read* — `normalize` strips it — because rows and
/// configs written before the rename are append-only, and a strip keeps one model
/// family from splitting into two.
public enum ModelRouteID {
    /// IS host pseudo-model id: not a model, cannot infer, belongs to neither side.
    public static let informationSpace = "vericarry-information-space"
    /// Alias for this machine's "current model". Hardware allows only one local engine
    /// to serve at a time, so Agent config needs no list of local org/name entries:
    /// this one name suffices; VeriCarry resolves it to the model serving now. Changing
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
