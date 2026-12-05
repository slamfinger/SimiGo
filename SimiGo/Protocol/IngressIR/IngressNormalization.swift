import Foundation

/// Sole normalization entry point for the three ingress surfaces.
///
/// Wire shapes are not redefined: the Chat Completions and Responses parsers keep
/// handing messages to the existing pipeline in their original shapes. This layer
/// only converges the three per-surface spellings of one request into a single
/// `IRConversation` so downstream has a comparable, renderable, recomputable form.
///
/// The Responses parser already yields chat-form messages, so it shares
/// `ChatCompletionsIngressAdapter` with chat: the two lines merge here.
///
/// Failure policy: the adapter is fail-closed and throws on shapes outside the minimal
/// set; this layer folds those errors to nil, because the wire may legally carry shapes
/// with no consumer (image parts). Whether a request is accepted stays with the existing
/// parser; callers fall back to the wire verdict and must not read nil as "no tool use".
nonisolated public enum IngressSurface: String, Sendable, Equatable {
    case chatCompletions = "chat.completions"
    case responses
    case anthropic
    case mcp
}

nonisolated public struct IngressNormalization: Sendable, Equatable {
    public let surface: IngressSurface
    public let conversation: IRConversation

    public init(surface: IngressSurface, conversation: IRConversation) {
        self.surface = surface
        self.conversation = conversation
    }

    /// Semantic bytes: identical for the same conversation (sortedKeys, compact UTF-8).
    public func canonicalBytes() throws -> Data {
        try conversation.canonicalBytes()
    }

    /// Text surface of the fragment's last entry (MCP content blocks render from here).
    public var renderedText: String? {
        guard case .text(let text)? = conversation.messages.last?.content?.first else {
            return nil
        }
        return text
    }

    /// Chat Completions wire: messages (string or parts) plus tools (nested function).
    public static func chat(
        messages: [JSONValue], tools: [JSONValue]?
    ) -> IngressNormalization? {
        guard
            let conversation = try? ChatCompletionsIngressAdapter().adapt(
                messages: messages, tools: tools)
        else { return nil }
        return IngressNormalization(surface: .chatCompletions, conversation: conversation)
    }

    /// Responses wire: the parser yields chat-form messages, so the same adapter applies.
    public static func responses(
        chatFormMessages: [JSONValue], tools: [JSONValue]?
    ) -> IngressNormalization? {
        guard
            let conversation = try? ChatCompletionsIngressAdapter().adapt(
                messages: chatFormMessages, tools: tools)
        else { return nil }
        return IngressNormalization(surface: .responses, conversation: conversation)
    }

    /// MCP tools/call: non-conversational — one (call → result) tool-interaction fragment.
    public static func mcp(
        name: String, arguments: JSONValue, callID: String, resultText: String? = nil
    ) -> IngressNormalization? {
        let adapter = MCPIngressAdapter()
        guard let call = try? adapter.adaptCall(name: name, arguments: arguments, callID: callID)
        else { return nil }
        let messages =
            resultText.map { [call, adapter.adaptResult(text: $0, callID: callID)] } ?? [call]
        return IngressNormalization(surface: .mcp, conversation: IRConversation(messages: messages))
    }

    /// Anthropic Messages wire: system plus messages, tool results folded into
    /// tool messages. Nil when the request carries a shape this layer rejects.
    public static func anthropic(
        system: JSONValue?, messages: [JSONValue], tools: [JSONValue]?
    ) -> IngressNormalization? {
        guard let conversation = try? AnthropicMessagesIngressAdapter().adapt(
            system: system, messages: messages, tools: tools)
        else { return nil }
        return IngressNormalization(surface: .anthropic, conversation: conversation)
    }
}

extension IRConversation {
    /// Tool-continuation decision, same semantics on all three surfaces. The wire version
    /// (`HTTPServer.isCurrentToolContinuation`) is the fallback when IR is unavailable here.
    public var continuesToolExchange: Bool {
        tailAfterLastUser.contains { $0.role == .tool || !($0.toolCalls ?? []).isEmpty }
    }

    /// Whether a tool result already follows the last user turn, excluding assistant
    /// tool_calls. The Responses tool-continuation check uses this; chat uses the full form.
    public var tailHasToolResult: Bool {
        tailAfterLastUser.contains { $0.role == .tool }
    }

    private var tailAfterLastUser: ArraySlice<IRMessage> {
        let tail: ArraySlice<IRMessage>
        if let lastUser = messages.lastIndex(where: { $0.role == .user }) {
            tail = messages[(lastUser + 1)...]
        } else {
            tail = messages[...]
        }
        return tail
    }

    /// chat-form rendering: minimal surface inverse to `ChatCompletionsIngressAdapter`,
    /// for the idempotence test (normalize → render → normalize must be byte-identical).
    public func renderChatMessages() -> [JSONValue] {
        messages.map { message in
            var object: [String: JSONValue] = ["role": .string(message.role.rawValue)]
            if let content = message.content {
                object["content"] = .array(content.map { part in
                    switch part {
                    case .text(let text):
                        return .object(["type": .string("text"), "text": .string(text)])
                    }
                })
            } else {
                object["content"] = .null
            }
            if let calls = message.toolCalls, !calls.isEmpty {
                object["tool_calls"] = .array(calls.map { call in
                    .object([
                        "id": .string(call.callID),
                        "type": .string("function"),
                        "function": .object([
                            "name": .string(call.name),
                            "arguments": .string(call.argumentsJSON),
                        ]),
                    ])
                })
            }
            if let callID = message.toolCallID { object["tool_call_id"] = .string(callID) }
            if let name = message.name { object["name"] = .string(name) }
            return .object(object)
        }
    }

    /// Responses wire: the chat-form message array the Responses parser used to build
    /// by hand. Opaque slots hold positions only, so they do not render; everything
    /// else renders with a string content, which is the shape the upstream and the
    /// stored envelope already expect.
    public func renderResponsesChatMessages() -> [JSONValue] {
        messages.compactMap { message in
            guard message.role != .opaque else { return nil }
            var object: [String: JSONValue] = ["role": .string(message.role.rawValue)]
            if let calls = message.toolCalls, !calls.isEmpty {
                // An assistant turn that only calls tools has no text surface; the
                // wire has always sent an empty string rather than null.
                object["content"] = .string("")
                object["tool_calls"] = .array(calls.map { call in
                    .object([
                        "id": .string(call.callID),
                        "type": .string("function"),
                        "function": .object([
                            "name": .string(call.name),
                            "arguments": .string(call.argumentsJSON),
                        ]),
                    ])
                })
            } else {
                object["content"] = .string(Self.joinedText(message.content))
            }
            if let callID = message.toolCallID { object["tool_call_id"] = .string(callID) }
            if let name = message.name { object["name"] = .string(name) }
            return .object(object)
        }
    }

    private static func joinedText(_ parts: [IRContentPart]?) -> String {
        guard let parts else { return "" }
        return parts.reduce(into: "") { text, part in
            if case .text(let value) = part { text += value }
        }
    }

    /// chat-form tool-table rendering, mirroring the above with the nested function shape.
    public func renderChatTools() -> [JSONValue] {
        tools.map { spec in
            var function: [String: JSONValue] = ["name": .string(spec.flatName)]
            if let description = spec.description {
                function["description"] = .string(description)
            }
            if spec.isFreeform {
                // A chat engine knows only JSON-schema functions. Declaring the
                // freeform body as one string is the shape the model can fill; the
                // reply is turned back into `custom_tool_call` on the way out (see
                // ResponsesStreamState). Declaring the caller's format grammar as
                // `parameters` would hand the engine something it cannot satisfy.
                function["parameters"] = .object([
                    "type": .string("object"),
                    "properties": .object(["input": .object(["type": .string("string")])]),
                    "required": .array([.string("input")]),
                ])
            } else if let parametersJSON = spec.parametersJSON,
               let parameters = try? JSONDecoder().decode(
                   JSONValue.self, from: Data(parametersJSON.utf8)) {
                function["parameters"] = parameters
            }
            if let strict = spec.strict {
                function["strict"] = .bool(strict)
            }
            return .object(["type": .string("function"), "function": .object(function)])
        }
    }
}
