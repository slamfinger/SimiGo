import Foundation

/// Forwards a client request to an upstream that speaks the same wire and writes the
/// upstream's bytes back unchanged. It re-encodes nothing: the only things it reads
/// are the facts the ledger needs — which output items the model produced, and whether
/// the response reached a terminal state.
///
/// This exists because a provider that answers `/responses` natively must not be
/// decoded into an internal shape and re-encoded as Chat Completions first; every
/// re-encode is a place to lose a field (custom tools, advisory parameters).
enum ResponsesPassthrough {
    struct Summary: Sendable {
        var text = ""
        var toolCalls: [ParsedToolCall] = []
        var finished = false
        var incompleteReason: String?
    }

    enum Failure: Error, Equatable {
        case upstreamStatus(Int)
    }

    /// Streams `request` upstream and hands every raw chunk to `forward`.
    /// `onTextDelta` / `onToolCall` fire from the same parsed events, so the caller
    /// can settle and write the ledger without holding the answer in the byte path.
    static func relay(
        request: URLRequest,
        session: URLSession = .shared,
        forward: @escaping @Sendable (Data) -> Void,
        onTextDelta: @escaping @Sendable (String) -> Void = { _ in },
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void = { _ in }
    ) async throws -> Summary {
        let (bytes, response) = try await session.bytes(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw Failure.upstreamStatus(http.statusCode)
        }

        var summary = Summary()
        var line = Data()
        for try await byte in bytes {
            line.append(byte)
            guard byte == 0x0A else { continue }
            forward(line)
            consume(line: line, into: &summary, onTextDelta: onTextDelta, onToolCall: onToolCall)
            line.removeAll(keepingCapacity: true)
        }
        // A stream that ends without its trailing newline still has one last line.
        if !line.isEmpty {
            forward(line)
            consume(line: line, into: &summary, onTextDelta: onTextDelta, onToolCall: onToolCall)
        }
        return summary
    }

    private static func consume(
        line: Data,
        into summary: inout Summary,
        onTextDelta: @Sendable (String) -> Void,
        onToolCall: @Sendable (ParsedToolCall) -> Void
    ) {
        guard let text = String(data: line, encoding: .utf8) else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // `event:` lines carry the same type as the payload; either is fine to skip.
        guard trimmed.hasPrefix("data:") else { return }
        let payload = trimmed.dropFirst("data:".count)
            .trimmingCharacters(in: .whitespaces)
        guard payload != "[DONE]",
              let data = payload.data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = event["type"] as? String
        else { return }

        switch type {
        case "response.output_text.delta":
            guard let delta = event["delta"] as? String, !delta.isEmpty else { return }
            summary.text += delta
            onTextDelta(delta)

        case "response.output_item.done":
            guard let item = event["item"] as? [String: Any],
                  let call = toolCall(from: item)
            else { return }
            summary.toolCalls.append(call)
            onToolCall(call)

        case "response.completed":
            summary.finished = true

        case "response.incomplete":
            summary.finished = true
            summary.incompleteReason = (event["response"] as? [String: Any])
                .flatMap { $0["incomplete_details"] as? [String: Any] }
                .flatMap { $0["reason"] as? String }

        default:
            break
        }
    }

    /// Both shapes share one ledger row: a freeform tool carries `input` text, a
    /// function tool carries `arguments` JSON. Neither is interpreted here.
    private static func toolCall(from item: [String: Any]) -> ParsedToolCall? {
        guard let type = item["type"] as? String else { return nil }
        let id = item["call_id"] as? String ?? item["id"] as? String ?? ""
        switch type {
        case "custom_tool_call":
            guard let name = item["name"] as? String else { return nil }
            return ParsedToolCall(
                id: id, name: name,
                arguments: ["input": .string(item["input"] as? String ?? "")])
        case "function_call":
            guard let name = item["name"] as? String else { return nil }
            let raw = item["arguments"] as? String ?? "{}"
            let parsed = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)))
                as? [String: Any] ?? [:]
            return ParsedToolCall(
                id: id, name: name,
                arguments: parsed.mapValues(JSONValue.any))
        default:
            return nil
        }
    }
}
