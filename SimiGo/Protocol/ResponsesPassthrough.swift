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
    /// Which SSE vocabulary the relay reads for its ledger. The bytes are always
    /// forwarded unchanged; the dialect only decides how a text delta and a tool
    /// call are recognised.
    enum Dialect: Sendable {
        case responses
        case anthropic
    }

    struct Summary: Sendable {
        var text = ""
        var toolCalls: [ParsedToolCall] = []
        var finished = false
        var incompleteReason: String?
        /// Set when the upstream reported an in-stream error event.
        var errorMessage: String?

        // Anthropic tool_use blocks arrive as an id/name header followed by
        // partial JSON deltas, so they are assembled here until block_stop.
        fileprivate var pendingTools: [Int: (id: String, name: String, json: String)] = [:]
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
        dialect: Dialect = .responses,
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
            consume(
                line: line, dialect: dialect,
                into: &summary, onTextDelta: onTextDelta, onToolCall: onToolCall)
            line.removeAll(keepingCapacity: true)
        }
        // A stream that ends without its trailing newline still has one last line.
        if !line.isEmpty {
            forward(line)
            consume(
                line: line, dialect: dialect,
                into: &summary, onTextDelta: onTextDelta, onToolCall: onToolCall)
        }
        flushPendingTools(into: &summary, onToolCall: onToolCall)
        return summary
    }

    private static func consume(
        line: Data,
        dialect: Dialect,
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

        if dialect == .anthropic {
            consumeAnthropic(
                type: type, event: event,
                into: &summary, onTextDelta: onTextDelta, onToolCall: onToolCall)
            return
        }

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

    /// Anthropic Messages events: text is a delta, a tool call is a header plus
    /// partial-JSON deltas, and `message_stop` is the only terminal signal.
    private static func consumeAnthropic(
        type: String,
        event: [String: Any],
        into summary: inout Summary,
        onTextDelta: @Sendable (String) -> Void,
        onToolCall: @Sendable (ParsedToolCall) -> Void
    ) {
        switch type {
        case "content_block_start":
            guard let index = event["index"] as? Int,
                  let block = event["content_block"] as? [String: Any],
                  block["type"] as? String == "tool_use",
                  let id = block["id"] as? String,
                  let name = block["name"] as? String
            else { return }
            summary.pendingTools[index] = (id, name, "")

        case "content_block_delta":
            guard let index = event["index"] as? Int,
                  let delta = event["delta"] as? [String: Any],
                  let deltaType = delta["type"] as? String
            else { return }
            switch deltaType {
            case "text_delta":
                guard let text = delta["text"] as? String, !text.isEmpty else { return }
                summary.text += text
                onTextDelta(text)
            case "input_json_delta":
                guard let partial = delta["partial_json"] as? String,
                      var pending = summary.pendingTools[index]
                else { return }
                pending.json += partial
                summary.pendingTools[index] = pending
            default:
                break
            }

        case "content_block_stop":
            guard let index = event["index"] as? Int,
                  let pending = summary.pendingTools.removeValue(forKey: index)
            else { return }
            let call = anthropicToolCall(id: pending.id, name: pending.name, json: pending.json)
            summary.toolCalls.append(call)
            onToolCall(call)

        case "message_delta":
            if let delta = event["delta"] as? [String: Any],
               delta["stop_reason"] is String {
                summary.finished = true
            }

        case "message_stop":
            summary.finished = true

        case "error":
            summary.errorMessage =
                (event["error"] as? [String: Any])?["message"] as? String

        default:
            break
        }
    }

    /// A block whose stop event never arrived still names a call the model made;
    /// dropping it would settle a turn with fewer tools than it produced.
    private static func flushPendingTools(
        into summary: inout Summary,
        onToolCall: @Sendable (ParsedToolCall) -> Void
    ) {
        for index in summary.pendingTools.keys.sorted() {
            guard let pending = summary.pendingTools[index] else { continue }
            let call = anthropicToolCall(id: pending.id, name: pending.name, json: pending.json)
            summary.toolCalls.append(call)
            onToolCall(call)
        }
        summary.pendingTools.removeAll()
    }

    private static func anthropicToolCall(id: String, name: String, json: String) -> ParsedToolCall {
        let arguments =
            (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        return ParsedToolCall(
            id: id, name: name,
            arguments: (arguments ?? [:]).mapValues(JSONValue.any))
    }

    /// Non-streaming Anthropic body: the whole message is already JSON, so the
    /// same ledger facts are read from `content` instead of from events.
    static func summarizeAnthropicBody(_ data: Data) -> Summary {
        var summary = Summary()
        guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return summary }
        if let content = message["content"] as? [[String: Any]] {
            for block in content {
                switch block["type"] as? String {
                case "text":
                    summary.text += block["text"] as? String ?? ""
                case "tool_use":
                    guard let id = block["id"] as? String,
                          let name = block["name"] as? String
                    else { continue }
                    let json = (try? JSONSerialization.data(
                        withJSONObject: block["input"] ?? [:])) ?? Data("{}".utf8)
                    summary.toolCalls.append(anthropicToolCall(
                        id: id, name: name,
                        json: String(decoding: json, as: UTF8.self)))
                default:
                    break
                }
            }
        }
        summary.finished = (message["stop_reason"] as? String) != nil
        return summary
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
