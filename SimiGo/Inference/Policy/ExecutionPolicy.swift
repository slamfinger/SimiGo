
import Foundation

/// Entry semantics: define capability before implementation.
/// ExecutionDecision is the decision vocabulary produced by DecisionPolicy;
/// callers need not use it before wiring. ExecutionFacts is DecisionPolicy's
/// pure-data input snapshot. Both are API surface only and carry no behavior.
enum ExecutionDecision {
    case extend
    case restore
    case rebuild
    case fork
}

/// Execution facts snapshot (pure data) consumed by DecisionPolicy.
struct ExecutionFacts {
    var reuse: Bool
    var rollforwardRisk: Bool
    var deltaTokensEst: Int
    var kvFingerprintMatch: Bool
    var checkpointCompatible: Bool
}

import Foundation

/// Layer boundary for fact → decision → execution: this file is the fact + decision
/// layer. It contains only pure decision functions; flags are merged through
/// ConditionalRestoreConfiguration and a per-request snapshot. Semantics stay
/// stable.
///
/// Design reference: docs/architecture/EXECUTION_RUNTIME_DESIGN_V16.md.
nonisolated enum ExecutionPolicy {

    /// Conditional Restore config: single carrier for the three flags.
    /// (rollforwardEnabled / conditionalRestoreEnabled /
    /// conditionalRestoreMaxDeltaTokens). The default is the production value.
    /// `current()` is the only entry point that reads RuntimeTuning; generate
    /// builds one snapshot per request, and decisions consume only that snapshot:
    /// configuration is frozen once to prevent cross-time mixing.
    struct ConditionalRestoreConfiguration: Equatable, Sendable {
        /// rollforwardEnabled unconditional allow path (production default: false).
        var legacyRollforwardEnabled: Bool = false
        /// Conditional Restore master switch (production default: true).
        var conditionalRestoreEnabled: Bool = true
        /// Delta size gate: token-estimate upper bound (production default: 8192).
        var restoreDeltaLimitTokens: Int = 8192

        /// Builds the active configuration from RuntimeTuning.
        static func current() -> Self {
            .init(
                legacyRollforwardEnabled: RuntimeTuning.rollforwardEnabled,
                conditionalRestoreEnabled: RuntimeTuning.conditionalRestoreEnabled,
                restoreDeltaLimitTokens: RuntimeTuning.conditionalRestoreMaxDeltaTokens)
        }
    }
    /// Conditional Restore risk detection: if the ledger-tail assistant contains
    /// tool_calls (any parameter shape), the next full-template rerender may
    /// diverge in key order or escaping. The divergence source is tool_calls
    /// rendering itself, independent of parameter complexity. The delta size gate
    /// bounds false-positive cost: only small deltas restore, and a false trigger
    /// on an extend-hit round costs ~1-2s; a false negative costs 36-490s in
    /// divergence tax. Parameter shape does not refine the criterion.
    static func rollforwardRisk(lastJSON: JSONValue?) -> Bool {
        guard case .object(let obj)? = lastJSON,
              case .array(let calls)? = obj["tool_calls"] else { return false }
        return !calls.isEmpty
    }

    /// Conditional Restore trigger-gate decision (pure function; unit-tested).
    enum ConditionalRestoreGateDecision: Equatable {
        case allowed
        case skipDisabled
        case skipDeltaTooLarge(Int)
    }

    /// Trigger gate: rollforwardEnabled on ⇒ unconditional allow (full prediction
    /// semantics, comparable with the conditional path); else
    /// conditionalRestoreEnabled on ⇒ allow by delta size gate; both off ⇒
    /// disabled (pure extend). Size only, not behavior; rollforwardCompatible
    /// guards logical compatibility (divergence → checkpointStale → extend).
    static func conditionalRestoreGate(
        configuration: ConditionalRestoreConfiguration,
        incoming: [JSONValue],
        ledgerCount: Int
    ) -> ConditionalRestoreGateDecision {
        if configuration.legacyRollforwardEnabled { return .allowed }
        guard configuration.conditionalRestoreEnabled else { return .skipDisabled }
        let estimate = Self.estimateDeltaTokens(incoming: incoming, ledgerCount: ledgerCount)
        if estimate > configuration.restoreDeltaLimitTokens {
            return .skipDeltaTooLarge(estimate)
        }
        return .allowed
    }

    /// Rough token estimate for added messages (compact-JSON chars ÷ 4). Used only
    /// by the size gate, never in rendering or behavior paths; returns 0 when the
    /// ledger is fully covered.
    static nonisolated func estimateDeltaTokens(
        incoming: [JSONValue], ledgerCount: Int
    ) -> Int {
        guard incoming.count > ledgerCount else { return 0 }
        var chars = 0
        for message in incoming.dropFirst(max(0, ledgerCount)) {
            if let serialized = compactJSON(message) { chars += serialized.count }
        }
        return chars / 4
    }

    /// CJK-aware estimate (log-only calibration reference; not part of the gate
    /// decision): CJK characters ≈1 token, others ÷4. chars÷4 underestimates
    /// Chinese by ~4×. Both estimates are logged in parallel to collect real
    /// samples for recalibration.
    static nonisolated func estimateDeltaTokensCJK(
        incoming: [JSONValue], ledgerCount: Int
    ) -> Int {
        guard incoming.count > ledgerCount else { return 0 }
        var cjk = 0
        var other = 0
        for scalar in compactDeltaText(incoming: incoming, ledgerCount: ledgerCount).unicodeScalars {
            if scalar.properties.isIdeographic || (0x3000...0x30FF).contains(scalar.value) {
                cjk += 1
            } else {
                other += 1
            }
        }
        return cjk + other / 4
    }

    private static nonisolated func compactDeltaText(
        incoming: [JSONValue], ledgerCount: Int
    ) -> String {
        var text = ""
        for message in incoming.dropFirst(max(0, ledgerCount)) {
            if let serialized = compactJSON(message) { text += serialized }
        }
        return text
    }

    /// Roll-forward guard: the checkpoint transcript must be a true prefix of this
    /// round's incoming messages, and each message must match on the render-path
    /// fields (role / content / tool_call_id / tool_calls shape) that determine
    /// re-rendered tokens; other fields may differ, per isPrefix tolerance.
    /// Comparing content alone would accept role/id/tool_calls changes.
    static func rollforwardCompatible(incoming: [JSONValue], restoredHistory: [JSONValue]) -> Bool {
        guard restoredHistory.count < incoming.count else { return false }
        for (i, m) in restoredHistory.enumerated() {
            guard i < incoming.count else { return false }
            if !Self.messageRenderCompatible(m, incoming[i]) { return false }
        }
        return true
    }

    /// Field-level diff for checkpointStale: pure diagnostics, log-only. Locates the
    /// first mismatching message and diverging field, then compares compact-JSON of
    /// both sides for a char-level common prefix, fork excerpt, and fingerprint.
    /// Writes trace only; never feeds a behavior decision.
    static func rollforwardDiffLine(
        incoming: [JSONValue], restoredHistory: [JSONValue]
    ) -> String {
        guard restoredHistory.count < incoming.count else {
            return "[MLX] rollforwardDiff reason=historyCount" +
                " ckpt=\(restoredHistory.count) incoming=\(incoming.count)"
        }
        for (i, m) in restoredHistory.enumerated() {
            let n = incoming[i]
            guard case .object(let a) = m, case .object(let b) = n else {
                return "[MLX] rollforwardDiff index=\(i) field=shape" +
                    " ckpt=\(shapeTag(m)) incoming=\(shapeTag(n))"
            }
            for field in Self.renderReconcileFields {
                let av = a[field] ?? .null
                let bv = b[field] ?? .null
                // Same rule as the behavior check (renderFieldCompatible): a bare
                // comparison would flag arguments string≡object rounds as the first
                // tool_calls divergence. Excerpts keep raw values, since protocol
                // differences are diagnostic and divergence survives normalization.
                if !Self.renderFieldCompatible(field, av, bv) {
                    return "[MLX] rollforwardDiff index=\(i) field=\(field)" +
                        valueDiff(av, bv)
                }
            }
        }
        return "[MLX] rollforwardDiff reason=none"
    }

    /// Production summary for checkpointStale: reports only the first divergence's
    /// index+field, without len/commonPrefix/fp/excerpt. The full diff is a research
    /// instrument (rollforwardDiffLine, still used by the experiment harness); a
    /// production skip line only needs to attribute staleness to a field. Scan and
    /// behavior check share one field table and predicate (renderReconcileFields /
    /// renderFieldCompatible), so both find the same divergence as rollforwardDiffLine.
    static func rollforwardFirstDiffSummary(
        incoming: [JSONValue], restoredHistory: [JSONValue]
    ) -> String {
        guard restoredHistory.count < incoming.count else {
            return "field=historyCount ckpt=\(restoredHistory.count) incoming=\(incoming.count)"
        }
        for (i, m) in restoredHistory.enumerated() {
            let n = incoming[i]
            guard case .object(let a) = m, case .object(let b) = n else {
                return "index=\(i) field=shape"
            }
            for field in Self.renderReconcileFields {
                if !Self.renderFieldCompatible(field, a[field] ?? .null, b[field] ?? .null) {
                    return "index=\(i) field=\(field)"
                }
            }
        }
        return "field=none"
    }

    /// len/commonPrefix/fp/fork excerpt over compact-JSON of both sides.
    private static nonisolated func valueDiff(_ a: JSONValue, _ b: JSONValue) -> String {
        guard let sa = compactJSON(a), let sb = compactJSON(b) else {
            return " ckpt=\(shapeTag(a)) incoming=\(shapeTag(b))"
        }
        var common = 0
        for (x, y) in zip(sa, sb) {
            if x != y { break }
            common += 1
        }
        return " len=\(sa.count)/\(sb.count) commonPrefix=\(common)" +
            " fp=\(fingerprint(sa))/\(fingerprint(sb))" +
            " ckpt='\(excerpt(sa, at: common))'" +
            " incoming='\(excerpt(sb, at: common))'"
    }

    private static nonisolated func compactJSON(_ v: JSONValue) -> String? {
        guard let data = try? JSONEncoder().encode(v) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static nonisolated func shapeTag(_ v: JSONValue) -> String {
        switch v {
        case .null: return "null"
        case .bool: return "bool"
        case .number: return "num"
        case .string(let s): return "str(\(s.count))"
        case .object(let o):
            return "obj{\(o.keys.sorted().prefix(4).joined(separator: ","))}"
        case .array(let a): return "arr[\(a.count)]"
        }
    }

    /// Render-path reconcile field table — shared by the behavior check and the diff
    /// diagnostic so the two rule sets cannot drift apart.
    static var renderReconcileFields: [String] {
        ["role", "content", "tool_call_id", "tool_calls"]
    }

    /// Per-field comparison: tool_calls first pass through normalizeJSONStrings
    /// (arguments normalized — the OpenAI protocol echoes function.arguments as a JSON
    /// string while the engine ledger commit stores a structured object; .object ≠
    /// .string would make every round ending in a tool call stale); other fields use
    /// JSONValue structural equality (key order independent), not .description, which
    /// is key-order sensitive and collapses types (.string("null") and .null both
    /// render "null"), making unequal values compare equal.
    static func renderFieldCompatible(_ field: String, _ a: JSONValue, _ b: JSONValue) -> Bool {
        if field == "tool_calls" {
            return Self.normalizeJSONStrings(a) == Self.normalizeJSONStrings(b)
        }
        return a == b
    }

    /// Reconcile render-path fields for a single message.
    static func messageRenderCompatible(_ checkpoint: JSONValue, _ incoming: JSONValue) -> Bool {
        guard case .object(let a) = checkpoint,
              case .object(let b) = incoming else { return checkpoint == incoming }
        for field in Self.renderReconcileFields {
            if !Self.renderFieldCompatible(field, a[field] ?? .null, b[field] ?? .null) {
                return false
            }
        }
        return true
    }

    /// Normalize strings in the subtree that parse to object/array into structures;
    /// failed parses and scalar results stay as-is, avoiding type collapse ("3" ≠ 3).
    static nonisolated func normalizeJSONStrings(_ v: JSONValue) -> JSONValue {
        switch v {
        case .string(let s):
            guard let data = s.data(using: .utf8),
                  let parsed = try? JSONDecoder().decode(JSONValue.self, from: data)
            else { return v }
            switch parsed {
            case .object, .array: return parsed
            default: return v
            }
        case .object(let o): return .object(o.mapValues(normalizeJSONStrings))
        case .array(let a): return .array(a.map(normalizeJSONStrings))
        default: return v
        }
    }

    /// Excerpt of ~24 chars around the fork point, control chars folded to spaces.
    static nonisolated func excerpt(_ s: String, at offset: Int) -> String {
        let radius = 24
        let start = max(0, offset - radius / 2)
        let end = min(s.count, start + radius)
        guard start < end else { return "" }
        let chars = s.suffix(s.count - start).prefix(end - start)
        return String(chars.map { ($0.isNewline || $0 == "\t") ? " " : $0 })
    }

    /// FNV-1a 64-bit content fingerprint, first 8 hex — diagnostic, not a secure hash.
    static nonisolated func fingerprint(_ s: String) -> String {
        var hash: UInt64 = 0xcbf2_6482_366b_2a85
        for byte in s.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        return String(format: "%08x", UInt32(truncatingIfNeeded: hash >> 32))
    }

}
