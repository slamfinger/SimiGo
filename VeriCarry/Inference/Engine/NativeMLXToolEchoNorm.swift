import Foundation
import VeriCarryRuntimeContract

extension NativeMLX {
    // MARK: - Inbound Transcription Tool Echo Normalization

    /// Inbound transcript tool echo normalization result: count only; content is not logged in trace.
    struct ToolEchoNormalization: Sendable {
        /// Output transcript; shares reference with the original array when unchanged.
        let messages: [JSONValue]
        /// Count of split-form (text position + consecutive call positions) absorbed into ledger canonical form.
        let mergedPairs: Int
        /// Count of same-position tool_calls replaced by ledger canonical form
        /// (parameter reserialization, string↔object differences).
        let replacedCalls: Int

        var changed: Bool {
            mergedPairs > 0 || replacedCalls > 0
        }
    }

    /// Align inbound transcript assistant tool-turn echo to the ledger canonical form.
    ///
    /// The ledger stores tool calls in merged form (text + calls in one message).
    /// Inbound echoes may arrive in split form (text position + call positions) or with
    /// reserialized parameters, causing delta boundary misalignment under dropFirst.
    /// Misaligned deltas force full re-render of the arguments region, yielding zero
    /// cache hits. Normalization rewrites echo positions to ledger messages, so the
    /// delta contains only new messages and the cached region needs no re-render.
    ///
    /// Gate: stop on any mismatch in role/content/id set; keep the normalized prefix,
    /// return the rest as-is. A content difference is a true fork, using full-render
    /// semantics. Text content never changes; only tool_calls form is aligned.
    /// The ledger mirrors the actual session content (commit invariant); rewriting
    /// introduces no external content.
    static nonisolated func normalizeToolEcho(
        _ messages: [JSONValue],
        against ledger: [JSONValue]
    ) -> ToolEchoNormalization {
        var output = messages
        var mergedPairs = 0
        var replacedCalls = 0
        var ledgerIndex = 0
        var index = 0

        while ledgerIndex < ledger.count, index < output.count {
            guard
                case .object(let ledgerMessage) = ledger[ledgerIndex],
                case .object(let incomingMessage) = output[index]
            else { break }

            guard
                (ledgerMessage["role"]?.string ?? "").lowercased()
                    == (incomingMessage["role"]?.string ?? "").lowercased()
            else { break }

            let ledgerContent = ledgerMessage["content"]?.messageText ?? ""
            let incomingContent = incomingMessage["content"]?.messageText ?? ""
            let ledgerCalls = toolCallItems(ledgerMessage["tool_calls"])
            let incomingCalls = toolCallItems(incomingMessage["tool_calls"])

            if ledgerCalls.isEmpty {
                guard
                    ledgerContent == incomingContent,
                    incomingCalls.isEmpty
                else { break }
                // Tool position also requires matching call id: parallel tools can produce
                // identical content with different ids; comparing content alone would misalign
                // the cursor to the wrong correspondence.
                if ledgerMessage["role"]?.string?.lowercased() == "tool" {
                    guard
                        ledgerMessage["tool_call_id"]?.string
                            == incomingMessage["tool_call_id"]?.string
                    else { break }
                }
                ledgerIndex += 1
                index += 1
                continue
            }

            let ledgerIDs = toolCallIDs(ledgerCalls)

            // Same-position form: same text and id set → replace the entire message with
            // ledger canonical form (covers parameter reserialization, escaping, and
            // string↔object representation differences).
            if !incomingCalls.isEmpty {
                guard
                    ledgerContent == incomingContent,
                    toolCallIDs(incomingCalls) == ledgerIDs
                else { break }
                if incomingMessage["tool_calls"] != ledgerMessage["tool_calls"] {
                    output[index] = ledger[ledgerIndex]
                    replacedCalls += 1
                }
                ledgerIndex += 1
                index += 1
                continue
            }

            // Split form: current position is text (may be empty), followed by consecutive
            // call positions. The union of absorbed position ids must exactly match the
            // ledger; missing, extra, or unknown ids cause a stop.
            guard ledgerContent == incomingContent else { break }
            var absorbed = 0
            var absorbedIDs: [String] = []
            while index + 1 + absorbed < output.count {
                guard
                    case .object(let next) = output[index + 1 + absorbed],
                    (next["role"]?.string ?? "").lowercased() == "assistant",
                    (next["content"]?.messageText ?? "").isEmpty,
                    !toolCallItems(next["tool_calls"]).isEmpty
                else { break }
                absorbedIDs.append(
                    contentsOf: toolCallIDs(toolCallItems(next["tool_calls"])))
                absorbed += 1
            }
            guard absorbed > 0, absorbedIDs.sorted() == ledgerIDs.sorted() else { break }
            output[index] = ledger[ledgerIndex]
            output.removeSubrange((index + 1)...(index + absorbed))
            mergedPairs += 1
            ledgerIndex += 1
            index += 1
        }

        return ToolEchoNormalization(
            messages: output,
            mergedPairs: mergedPairs,
            replacedCalls: replacedCalls
        )
    }

    private static nonisolated func toolCallItems(_ value: JSONValue?) -> [JSONValue] {
        guard case .array(let items) = value else { return [] }
        return items
    }

    private static nonisolated func toolCallIDs(_ calls: [JSONValue]) -> [String] {
        calls.compactMap { call in
            guard case .object(let object) = call else { return nil }
            return object["id"]?.string
        }
    }
}
