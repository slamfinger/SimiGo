import Foundation
import MLXLMCommon

/// Continuity signature for session reuse: pure reads of `Chat.Message`
/// values (no model, no state), moved out of NativeMLX.swift.
///
/// These helpers were `private` in NativeMLX.swift; they are internal here so
/// this extension in another file can reach them. Their only callers remain the
/// `Self.`-qualified call sites inside NativeMLX.swift.
extension NativeMLX {

    /// Chat.Message is not Equatable (Tool storage is fileprivate to mlx-swift-lm),
    /// so prefix identity is decided by serialized message signatures.
    static nonisolated func isPrefix(
        _ prefix: [Chat.Message],
        of full: [Chat.Message]
    ) -> Bool {
        guard prefix.count <= full.count else { return false }
        for pair in zip(prefix, full) where !messagesMatchForReuse(pair.0, pair.1) {
            return false
        }
        return true
    }

    /// Returns the first index where the histories diverge, or nil when
    /// `prefix` is a true prefix of `full`. An out-of-range index means
    /// `prefix` itself is longer than `full`.
    ///
    /// Diagnostics only, so it reads the single continuity rule the gate reads.
    static nonisolated func firstPrefixMismatch(
        _ prefix: [Chat.Message],
        of full: [Chat.Message]
    ) -> Int? {
        guard prefix.count <= full.count else { return prefix.count }
        for (index, pair) in zip(prefix, full).enumerated()
        where !messagesMatchForReuse(pair.0, pair.1) {
            return index
        }
        return nil
    }

    /// Continuity signature: role + text + tool presence.
    ///
    /// Chat.Message.Tool keeps its payload fileprivate to mlx-swift-lm, so a
    /// deeper comparison is impossible from here. What this decides is only
    /// which stored session a request continues; the stored form is what the
    /// engine already holds and is never re-rendered, so the client's own
    /// re-render must not be able to fork it. Two differences are cosmetic:
    ///
    ///   - trailing whitespace: a client trims its historical turn when it
    ///     re-serializes the transcript. Measured 2026-12-08 (qoder,
    ///     `prefixDiff index=2 commonPrefix=104/106`): two spaces discarded a
    ///     25 497-token prefix and forced a full rebuild (`mode=cold`).
    ///   - a missing tool record on an assistant echo: the live session holds
    ///     the authoritative call, so the echo is not the record.
    ///
    /// Anything else — a different role, a different body — is a true fork.
    static nonisolated func messagesMatchForReuse(
        _ lhs: Chat.Message,
        _ rhs: Chat.Message
    ) -> Bool {
        guard lhs.role == rhs.role else { return false }
        guard Self.continuityText(lhs.content) == Self.continuityText(rhs.content)
        else { return false }
        if (lhs.tool != nil) == (rhs.tool != nil) { return true }
        return lhs.role == .assistant && lhs.tool != nil && rhs.tool == nil
    }

    /// Trailing whitespace is not part of a turn. The stored text is what the
    /// engine holds; the incoming copy only says "this is the same turn".
    static nonisolated func continuityText(_ text: String) -> Substring {
        var end = text.endIndex
        while end > text.startIndex {
            let previous = text.index(before: end)
            guard text[previous].isWhitespace else { break }
            end = previous
        }
        return text[text.startIndex..<end]
    }

    /// prefixMismatch content-level diff (diagnostic only): answers "same semantic,
    /// different representation vs. true fork" by comparing role/toolFlag, content
    /// length, common prefix length, first divergence excerpts, and content fingerprint.
    /// Writes trace only; does not affect any behavior decision.
    /// Token-level LCP is a future tier after tokenizer integration.
    static nonisolated func prefixDiffLine(
        index: Int,
        stored: Chat.Message,
        incoming: Chat.Message
    ) -> String {
        let a = stored.content
        let b = incoming.content
        var common = 0
        for (x, y) in zip(a, b) {
            if x != y { break }
            common += 1
        }
        return "[MLX] prefixDiff index=\(index)" +
            " stored(role=\(stored.role.rawValue),tool=\(stored.tool != nil ? 1 : 0),len=\(a.count),fp=\(ExecutionPolicy.fingerprint(a)))" +
            " incoming(role=\(incoming.role.rawValue),tool=\(incoming.tool != nil ? 1 : 0),len=\(b.count),fp=\(ExecutionPolicy.fingerprint(b)))" +
            " commonPrefix=\(common)" +
            " stored='\(ExecutionPolicy.excerpt(a, at: common))'" +
            " incoming='\(ExecutionPolicy.excerpt(b, at: common))'"
    }
}
