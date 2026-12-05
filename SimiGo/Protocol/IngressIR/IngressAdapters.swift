import CryptoKit
import Foundation

/// Explicit rejection of ingress shapes outside the canonical IR minimal set.
/// Fail-closed: every branch is fixture-reproducible, with no silent degradation.
nonisolated public enum IngressAdapterError: Error, Equatable, Sendable, CustomStringConvertible {
    case unsupportedRole(String)
    case unsupportedContentPart(String)
    case unsupportedInputItem(String)
    case missingField(String)
    case malformedMessage(String)

    public var description: String {
        switch self {
        case .unsupportedRole(let role): return "unsupported role: \(role)"
        case .unsupportedContentPart(let type): return "unsupported content part type: \(type)"
        case .unsupportedInputItem(let type): return "unsupported input item type: \(type)"
        case .missingField(let field): return "missing required field: \(field)"
        case .malformedMessage(let detail): return "malformed message: \(detail)"
        }
    }
}

/// Tools that are not functions are accepted verbatim, not rejected.
///
/// IR is an observation surface, not an admission gate: it reports only what a
/// request declares. Failing the whole face on an unrecognized type blinds it.
/// Unrecognized types enter the digest structurally: name from `name` →
/// `function.name` → type name; body = remainder after type/name/description.
private func opaqueToolSpec(
    _ object: [String: JSONValue], type: String
) -> IRToolSpec {
    let name = object["name"]?.string
        ?? object["function"]?.object?["name"]?.string
        ?? type
    var rest = object
    rest.removeValue(forKey: "type")
    rest.removeValue(forKey: "name")
    rest.removeValue(forKey: "description")
    return IRToolSpec(
        name: name,
        description: object["description"]?.string,
        parametersJSON: rest.isEmpty
            ? nil
            : ChatCompletionsIngressAdapter.canonicalJSON(.object(rest)))
}

/// Read the optional OpenAI function strict flag without confusing the
/// JSONValue.bool enum case with a computed Bool property. A present value of
/// the wrong JSON type is malformed and must not be silently ignored.
private func strictFlag(_ value: JSONValue?, field: String) throws -> Bool? {
    guard let value else { return nil }
    guard case .bool(let flag) = value else {
        throw IngressAdapterError.malformedMessage("\(field) must be a boolean")
    }
    return flag
}

/// The raw text of a custom tool's `input`. A string is itself; anything else is
/// its JSON text, which is what the wire parser already sends upstream.
private func inputText(_ value: JSONValue?) -> String {
    guard let value else { return "" }
    if case .string(let text) = value { return text }
    return ChatCompletionsIngressAdapter.canonicalJSON(value) ?? ""
}

private func isJSONObject(_ text: String) -> Bool {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) is [String: Any]
}

/// Text surface of a Responses content value: a string, one text part, or a list
/// of text parts joined. Nil when the value carries a non-text part.
private func responsesContentText(_ value: JSONValue) -> String? {
    switch value {
    case .null:
        return ""
    case .string(let text):
        return text
    case .object(let object):
        if let type = object["type"]?.string,
           type != "input_text", type != "output_text", type != "text" {
            return nil
        }
        return object["text"]?.string
    case .array(let parts):
        var text: [String] = []
        for part in parts {
            guard let piece = responsesContentText(part) else { return nil }
            text.append(piece)
        }
        return text.joined()
    case .bool, .number:
        return nil
    }
}

/// A tool output as text: its text surface when it has one, otherwise its JSON
/// text. The upstream receives text either way, so the ledger must see the same.
private func responsesOutputText(_ value: JSONValue?) -> String {
    guard let value else { return "" }
    if case .string(let text) = value { return text }
    if let text = responsesContentText(value), !text.isEmpty { return text }
    switch value {
    case .null:
        return ""
    case .bool(let flag):
        return flag ? "true" : "false"
    case .number(let number):
        return number == number.rounded() ? String(Int(number)) : String(number)
    case .object, .array, .string:
        return ChatCompletionsIngressAdapter.canonicalJSON(value) ?? ""
    }
}

/// OpenAI Chat Completions ingress → IR; qoder, zcode, and owner scripts use this line.
nonisolated public struct ChatCompletionsIngressAdapter: Sendable {
    public init() {}

    public func adapt(messages: [JSONValue], tools: [JSONValue]? = nil) throws -> IRConversation {
        let adapted = try messages.map { try adaptMessage($0) }
        let specs = try tools.map { try adaptToolList($0) } ?? []
        return IRConversation(messages: adapted, tools: specs)
    }

    private func adaptMessage(_ value: JSONValue) throws -> IRMessage {
        guard let object = value.object else {
            throw IngressAdapterError.malformedMessage("chat message is not an object")
        }
        guard let roleRaw = object["role"]?.string else {
            throw IngressAdapterError.missingField("role")
        }
        guard let role = IRRole(rawValue: roleRaw) else {
            throw IngressAdapterError.unsupportedRole(roleRaw)
        }
        let content = try adaptContent(object["content"])
        var toolCalls: [IRToolCall]?
        if let rawCalls = object["tool_calls"] {
            guard case .array(let calls) = rawCalls else {
                throw IngressAdapterError.malformedMessage("tool_calls is not an array")
            }
            toolCalls = try calls.map { try adaptToolCall($0) }
        }
        let toolCallID = object["tool_call_id"]?.string
        if role == .tool && toolCallID == nil {
            throw IngressAdapterError.missingField("tool_call_id")
        }
        return IRMessage(
            role: role, content: content, toolCalls: toolCalls,
            toolCallID: toolCallID, name: object["name"]?.string)
    }

    private func adaptContent(_ value: JSONValue?) throws -> [IRContentPart]? {
        switch value {
        case .none, .some(.null):
            return nil
        case .some(.string(let text)):
            return [.text(text)]
        case .some(.array(let parts)):
            return try parts.map { part in
                guard let object = part.object, let type = object["type"]?.string else {
                    throw IngressAdapterError.malformedMessage("content part is not an object")
                }
                guard type == "text" else {
                    throw IngressAdapterError.unsupportedContentPart(type)
                }
                guard let text = object["text"]?.string else {
                    throw IngressAdapterError.missingField("content part text")
                }
                return .text(text)
            }
        case .some:
            throw IngressAdapterError.malformedMessage("content is neither string nor array")
        }
    }

    private func adaptToolCall(_ value: JSONValue) throws -> IRToolCall {
        guard let object = value.object else {
            throw IngressAdapterError.malformedMessage("tool_calls entry is not an object")
        }
        guard let id = object["id"]?.string else {
            throw IngressAdapterError.missingField("tool_calls.id")
        }
        guard let function = object["function"]?.object else {
            throw IngressAdapterError.missingField("tool_calls.function")
        }
        guard let name = function["name"]?.string else {
            throw IngressAdapterError.missingField("tool_calls.function.name")
        }
        guard let arguments = function["arguments"]?.string else {
            throw IngressAdapterError.missingField("tool_calls.function.arguments")
        }
        return IRToolCall(callID: id, name: name, argumentsJSON: arguments)
    }

    private func adaptToolList(_ value: [JSONValue]) throws -> [IRToolSpec] {
        try value.map { tool in
            guard let object = tool.object else {
                throw IngressAdapterError.malformedMessage("tools entry is not an object")
            }
            let type = object["type"]?.string ?? "function"
            // Non-function chat tools are likewise accepted verbatim (see opaqueToolSpec).
            guard type == "function" else { return opaqueToolSpec(object, type: type) }
            guard let function = object["function"]?.object else {
                throw IngressAdapterError.missingField("tools.function")
            }
            guard let name = function["name"]?.string else {
                throw IngressAdapterError.missingField("tools.function.name")
            }
            return IRToolSpec(
                name: name,
                description: function["description"]?.string,
                parametersJSON: Self.canonicalJSON(function["parameters"]),
                strict: try strictFlag(function["strict"], field: "tools.function.strict"))
        }
    }

    /// JSONValue → canonical JSON text (sortedKeys, compact). nil → nil.
    static func canonicalJSON(_ value: JSONValue?) -> String? {
        guard let value, value != .null else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Responses ingress → IR; codex uses this line. `instructions` maps to system,
/// input items to message/function_call/function_call_output; the rest is rejected explicitly.
nonisolated public struct ResponsesIngressAdapter: Sendable {
    public init() {}

    public func adapt(
        input: JSONValue, instructions: String? = nil, tools: [JSONValue]? = nil
    ) throws -> IRConversation {
        var messages: [IRMessage] = []
        if let instructions, !instructions.isEmpty {
            messages.append(IRMessage(role: .system, content: [.text(instructions)]))
        }
        var seenCallInputs = Set<String>()
        var seenCallOutputs = Set<String>()
        switch input {
        case .string(let text):
            messages.append(IRMessage(role: .user, content: [.text(text)]))
        case .array(let items):
            for item in items {
                if let message = try adaptItem(
                    item, seenCallInputs: &seenCallInputs, seenCallOutputs: &seenCallOutputs) {
                    messages.append(message)
                }
            }
        case .null:
            throw IngressAdapterError.missingField("input")
        case .object, .bool, .number:
            throw IngressAdapterError.malformedMessage("input is neither string nor array")
        }
        let specs = try tools.map { try adaptToolList($0) } ?? []
        return IRConversation(messages: messages, tools: specs)
    }

    /// Nil means "already seen": a repeated call/output carries no second element,
    /// and the wire parser has always folded it away. Deciding here keeps the rule
    /// in one place.
    private func adaptItem(
        _ value: JSONValue,
        seenCallInputs: inout Set<String>,
        seenCallOutputs: inout Set<String>
    ) throws -> IRMessage? {
        guard let object = value.object else {
            throw IngressAdapterError.malformedMessage("input item is not an object")
        }
        switch object["type"]?.string ?? "message" {
        case "message":
            // A message item without a role is a user message, which is how the
            // Responses wire has always read it.
            let roleRaw = object["role"]?.string ?? "user"
            guard let role = IRRole(rawValue: roleRaw) else {
                throw IngressAdapterError.unsupportedRole(roleRaw)
            }
            return IRMessage(
                role: role,
                content: try adaptContent(object["content"]),
                toolCalls: adaptMessageToolCalls(object))
        case "function_call":
            guard let callID = object["call_id"]?.string,
                  !callID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw IngressAdapterError.missingField("function_call.call_id")
            }
            guard let name = object["name"]?.string,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw IngressAdapterError.missingField("function_call.name")
            }
            guard let arguments = object["arguments"]?.string else {
                throw IngressAdapterError.missingField("function_call.arguments")
            }
            guard isJSONObject(arguments) else {
                throw IngressAdapterError.malformedMessage(
                    "function_call.arguments is not a JSON object")
            }
            guard seenCallInputs.insert(callID).inserted else {
                throw IngressAdapterError.malformedMessage(
                    "duplicate function_call for \(callID)")
            }
            return IRMessage(
                role: .assistant,
                content: nil,
                toolCalls: [IRToolCall(
                    callID: callID,
                    // A grouped tool comes back as (group, member); the flat tool
                    // table spells it with the group in front, so replay matches.
                    name: flatToolName(namespace: object["namespace"]?.string, name),
                    argumentsJSON: arguments)])
        case "custom_tool_call":
            // A free-form tool leg: same shape as function_call, with `input` in
            // place of `arguments`. The wire folds it into a function call, and
            // so does this layer; a non-object body is carried as {"input": …}.
            guard let callID = object["call_id"]?.string,
                  !callID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw IngressAdapterError.missingField("custom_tool_call.call_id")
            }
            guard let name = object["name"]?.string,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw IngressAdapterError.missingField("custom_tool_call.name")
            }
            let raw = inputText(object["input"])
            let arguments = isJSONObject(raw)
                ? raw : (ChatCompletionsIngressAdapter.canonicalJSON(
                    .object(["input": .string(raw)])) ?? "{\"input\":\"\"}")
            guard seenCallInputs.insert(callID).inserted else { return nil }
            return IRMessage(
                role: .assistant,
                content: nil,
                toolCalls: [IRToolCall(
                    callID: callID,
                    name: flatToolName(namespace: object["namespace"]?.string, name),
                    argumentsJSON: arguments)])
        case "custom_tool_call_output":
            return try adaptOutput(object, kind: "custom_tool_call_output",
                                   seenCallOutputs: &seenCallOutputs)
        case "function_call_output":
            return try adaptOutput(object, kind: "function_call_output",
                                   seenCallOutputs: &seenCallOutputs)
        case let type:
            // Keep the slot: index-anchored substitution must not shift because a
            // shape has no consumer here. The type name rides in `name` for logs.
            return IRMessage(role: .opaque, content: nil, name: type)
        }
    }

    private func adaptOutput(
        _ object: [String: JSONValue], kind: String, seenCallOutputs: inout Set<String>
    ) throws -> IRMessage {
        guard let callID = object["call_id"]?.string,
              !callID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw IngressAdapterError.missingField("\(kind).call_id")
        }
        // Tool output travels as a string or as content parts (structured MCP
        // results arrive as `input_text` arrays); responsesOutputText reads both.
        // A missing `output` key is empty output, not a malformed round: refusing
        // it would drop a tool leg the client already ran. The key set rides the
        // trace so an unseen shape is learned from the payload instead of guessed.
        if object["output"] == nil {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] tool_output_without_output kind=\(kind) "
                    + "keys=\(object.keys.sorted())")
        }
        guard seenCallOutputs.insert(callID).inserted else {
            throw IngressAdapterError.malformedMessage("duplicate \(kind) for \(callID)")
        }
        return IRMessage(
            role: .tool,
            content: [.text(responsesOutputText(object["output"]))],
            toolCallID: callID)
    }

    /// `tool_calls` / `calls` on a message item are the client's own declarations;
    /// only well-formed entries enter IR, and malformed ones are left to the wire.
    private func adaptMessageToolCalls(_ object: [String: JSONValue]) -> [IRToolCall]? {
        let raw = arrayValue(object["tool_calls"]) ?? arrayValue(object["calls"])
        guard let raw else { return nil }
        let calls: [IRToolCall] = raw.compactMap { entry in
            guard let call = entry.object,
                  let callID = call["id"]?.string,
                  let function = call["function"]?.object,
                  let name = function["name"]?.string,
                  let arguments = function["arguments"]?.string
            else { return nil }
            return IRToolCall(callID: callID, name: name, argumentsJSON: arguments)
        }
        return calls.isEmpty ? nil : calls
    }

    private func arrayValue(_ value: JSONValue?) -> [JSONValue]? {
        guard case .array(let items)? = value else { return nil }
        return items
    }

    private func adaptContent(_ value: JSONValue?) throws -> [IRContentPart]? {
        switch value {
        case .none, .some(.null):
            return nil
        case .some(.string(let text)):
            return [.text(text)]
        case .some(.object(let object)):
            guard let text = textPart(object) else {
                throw IngressAdapterError.malformedMessage("content part is not text")
            }
            return [.text(text)]
        case .some(.array(let parts)):
            return try parts.map { part in
                guard let object = part.object else {
                    throw IngressAdapterError.malformedMessage("content part is not an object")
                }
                guard let text = textPart(object) else {
                    if let type = object["type"]?.string {
                        throw IngressAdapterError.unsupportedContentPart(type)
                    }
                    throw IngressAdapterError.malformedMessage("content part has no text")
                }
                return .text(text)
            }
        case .some:
            throw IngressAdapterError.malformedMessage("content is neither string nor array")
        }
    }

    /// Text parts in Responses take three type names, and a part with no type is
    /// read as text. Nil means this part is not a text part.
    private func textPart(_ object: [String: JSONValue]) -> String? {
        if object.keys.contains("type") {
            guard let type = object["type"]?.string,
                  type == "input_text" || type == "output_text" || type == "text"
            else { return nil }
        }
        return object["text"]?.string
    }

    private func adaptToolList(_ value: [JSONValue]) throws -> [IRToolSpec] {
        try value.flatMap { try adaptTool($0) }
    }

    /// One declaration → the specs an engine can actually call. A namespace
    /// group is the only declaration that expands: its members are flattened
    /// out and carry the group name, because a chat tool table has no groups,
    /// and a call to the group itself names something nobody registered.
    private func adaptTool(_ tool: JSONValue, namespace: String? = nil) throws -> [IRToolSpec] {
        let specs = try adaptDeclaredTool(tool)
        guard let namespace else { return specs }
        return specs.map { $0.within(namespace: namespace) }
    }

    private func adaptDeclaredTool(_ tool: JSONValue) throws -> [IRToolSpec] {
        guard let object = tool.object else {
            throw IngressAdapterError.malformedMessage("tools entry is not an object")
        }
        // `type` is a tag, not free text: a non-string here is a malformed
        // declaration, and reading it as "function" would hand the engine a
        // schema-less tool nobody asked for.
        if object.keys.contains("type"), object["type"]?.string == nil {
            throw IngressAdapterError.malformedMessage("tools.type is not a string")
        }
        let type = object["type"]?.string ?? "function"
        switch type {
        case "function":
            // The Responses wire accepts both the flattened declaration and the
            // chat-style nested `function` object; read whichever is present.
            let function = object["function"]?.object ?? object
            guard let name = function["name"]?.string,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw IngressAdapterError.missingField("tools.name")
            }
            if let parameters = function["parameters"],
               parameters != .null, parameters.object == nil {
                throw IngressAdapterError.malformedMessage(
                    "tools.parameters is not an object")
            }
            if let description = function["description"], description != .null,
               description.string == nil {
                throw IngressAdapterError.malformedMessage(
                    "tools.description is not a string")
            }
            return [IRToolSpec(
                name: name,
                description: function["description"]?.string,
                parametersJSON: ChatCompletionsIngressAdapter.canonicalJSON(
                    function["parameters"]),
                strict: try strictFlag(function["strict"], field: "tools.strict"))]
        case "custom":
            // codex apply_patch is a custom tool: name/description plus a
            // format grammar, no JSON schema. Recorded as-is: the format's
            // canonical JSON goes into parametersJSON, not posing as a schema,
            // and `kind` keeps it recognisable so a chat engine can be given the
            // one-string shape it can actually call.
            guard let name = object["name"]?.string else {
                throw IngressAdapterError.missingField("tools.name")
            }
            return [IRToolSpec(
                name: name,
                description: object["description"]?.string,
                parametersJSON: ChatCompletionsIngressAdapter.canonicalJSON(
                    object["format"]),
                kind: "custom")]
        case "web_search":
            // Host built-in tool with no schema; the name itself is the shape to record.
            return [IRToolSpec(
                name: object["name"]?.string ?? "web_search",
                description: object["description"]?.string,
                parametersJSON: nil)]
        case "namespace":
            // codex declares MCP tools in groups: type=namespace, group name,
            // description, and `tools` — the group's members, each with the
            // same function/custom shape as a top-level tool. The key is read
            // from codex's own `ResponsesApiNamespace` (`tools`); a payload
            // without that array falls back to the opaque record rather than
            // pretending to know where the members are.
            guard let groupName = object["name"]?.string,
                  let members = object["tools"]?.array
            else {
                return [opaqueToolSpec(object, type: type)]
            }
            return try members.flatMap { try adaptTool($0, namespace: groupName) }
        default:
            // Unrecognized types are accepted verbatim, not rejected; see opaqueToolSpec.
            return [opaqueToolSpec(object, type: type)]
        }
    }
}

/// Anthropic Messages ingress → IR. A tool result arrives as a *user* message
/// block, not as a message of its own; it becomes a tool message so the three
/// wires agree on what a tool leg is. Blocks this layer does not model (images,
/// thinking) keep their message's slot by turning it opaque when nothing else
/// occupies it.
nonisolated public struct AnthropicMessagesIngressAdapter: Sendable {
    public init() {}

    public func adapt(
        system: JSONValue?, messages: [JSONValue], tools: [JSONValue]? = nil
    ) throws -> IRConversation {
        var adapted: [IRMessage] = []
        if let text = systemText(system), !text.isEmpty {
            adapted.append(IRMessage(role: .system, content: [.text(text)]))
        }
        for message in messages {
            adapted += try adaptMessage(message)
        }
        let specs = try tools.map { try adaptToolList($0) } ?? []
        return IRConversation(messages: adapted, tools: specs)
    }

    private func adaptMessage(_ value: JSONValue) throws -> [IRMessage] {
        guard let object = value.object else {
            throw IngressAdapterError.malformedMessage("anthropic message is not an object")
        }
        guard let roleRaw = object["role"]?.string else {
            throw IngressAdapterError.missingField("message.role")
        }
        switch roleRaw {
        case "user", "assistant":
            break
        default:
            throw IngressAdapterError.unsupportedRole(roleRaw)
        }
        let isAssistant = roleRaw == "assistant"

        // A plain string carries text. Blocks split one message into text, tool
        // use (assistant) and tool result (user) legs.
        if let text = object["content"]?.string {
            return [IRMessage(role: isAssistant ? .assistant : .user, content: [.text(text)])]
        }
        guard case .array(let blocks)? = object["content"] else {
            throw IngressAdapterError.malformedMessage(
                "anthropic message content is neither string nor array")
        }

        var text: [String] = []
        var calls: [IRToolCall] = []
        var results: [(callID: String, text: String)] = []
        var sawOpaque = false
        for block in blocks {
            guard let part = block.object, let type = part["type"]?.string else {
                throw IngressAdapterError.malformedMessage("content block is not an object")
            }
            switch type {
            case "text":
                guard let value = part["text"]?.string else {
                    throw IngressAdapterError.missingField("text block text")
                }
                text.append(value)
            case "tool_use" where isAssistant:
                guard let callID = part["id"]?.string,
                      let name = part["name"]?.string
                else {
                    throw IngressAdapterError.missingField("tool_use id/name")
                }
                calls.append(IRToolCall(
                    callID: callID, name: name,
                    argumentsJSON: ChatCompletionsIngressAdapter.canonicalJSON(
                        part["input"] ?? .object([:])) ?? "{}"))
            case "tool_result" where !isAssistant:
                guard let callID = part["tool_use_id"]?.string else {
                    throw IngressAdapterError.missingField("tool_result.tool_use_id")
                }
                results.append((callID, responsesOutputText(part["content"])))
            default:
                // Images, thinking and provider-specific blocks have no message
                // layer here; the slot is kept only if nothing else fills it.
                sawOpaque = true
            }
        }

        var adapted: [IRMessage] = []
        let joined = text.joined()
        if isAssistant {
            if !calls.isEmpty || !joined.isEmpty {
                adapted.append(IRMessage(
                    role: .assistant,
                    content: joined.isEmpty ? nil : [.text(joined)],
                    toolCalls: calls.isEmpty ? nil : calls))
            }
        } else {
            if !joined.isEmpty {
                adapted.append(IRMessage(role: .user, content: [.text(joined)]))
            }
            for result in results {
                adapted.append(IRMessage(
                    role: .tool, content: [.text(result.text)], toolCallID: result.callID))
            }
        }
        if adapted.isEmpty, sawOpaque {
            adapted.append(IRMessage(role: .opaque, content: nil, name: "anthropic_block"))
        }
        return adapted
    }

    /// `system` is a string or a list of text blocks.
    private func systemText(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        if let text = value.string { return text }
        guard case .array(let blocks) = value else { return nil }
        let parts = blocks.compactMap { block -> String? in
            guard let part = block.object, part["type"]?.string == "text" else { return nil }
            return part["text"]?.string
        }
        return parts.isEmpty ? nil : parts.joined()
    }

    private func adaptToolList(_ value: [JSONValue]) throws -> [IRToolSpec] {
        try value.map { tool in
            guard let object = tool.object else {
                throw IngressAdapterError.malformedMessage("tool is not an object")
            }
            guard let name = object["name"]?.string else {
                throw IngressAdapterError.missingField("tools.name")
            }
            return IRToolSpec(
                name: name,
                description: object["description"]?.string,
                parametersJSON: ChatCompletionsIngressAdapter.canonicalJSON(
                    object["input_schema"]))
        }
    }
}

/// MCP ingress → IR. MCP is not a session ingress: one tools/call is a tool
/// interaction fragment of (name, arguments) → text block. isError is
/// delivery-surface metadata, not message-layer data; error accounting has its own path.
nonisolated public struct MCPIngressAdapter: Sendable {
    public init() {}

    public func adaptCall(name: String, arguments: JSONValue, callID: String) throws -> IRMessage {
        guard !name.isEmpty else {
            throw IngressAdapterError.missingField("mcp tool name")
        }
        let argumentsJSON = ChatCompletionsIngressAdapter.canonicalJSON(arguments) ?? "{}"
        return IRMessage(
            role: .assistant,
            content: nil,
            toolCalls: [IRToolCall(callID: callID, name: name, argumentsJSON: argumentsJSON)])
    }

    public func adaptResult(text: String, callID: String) -> IRMessage {
        IRMessage(role: .tool, content: [.text(text)], toolCallID: callID)
    }
}

/// Shared observation surface over the chat, responses, and mcp ingresses:
/// request entry records IR convergence into trace (face, ok, first 16 hex of
/// sha256(canonicalBytes), message/tool counts) for the digest chain and
/// fork-point consumers. Observation is fail-open: a parse failure only records
/// an event, leaving the request unchanged; fail-closed is for explicit adapter calls.
nonisolated public enum IngressIRTrace {
    #if DEBUG
    /// Test seam: injected emit writes to the sink, not a file (MessageSignatureDiagnostics.sink shape).
    nonisolated(unsafe) public static var sink: ((String) -> Void)?
    #endif

    public static func emit(_ face: String, _ outcome: Result<IRConversation, Error>) {
        var payload: [String: Any] = ["stage": "ingress_ir", "face": face]
        switch outcome {
        case .success(let conversation):
            let bytes = (try? conversation.canonicalBytes()) ?? Data()
            payload["ok"] = true
            payload["ir_sha256_16"] = SHA256.hash(data: bytes).prefix(8)
                .map { String(format: "%02x", $0) }.joined()
            payload["messages"] = conversation.messages.count
            payload["tools"] = conversation.tools.count
        case .failure(let error):
            payload["ok"] = false
            payload["error"] = String(describing: error)
        }
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(
                withJSONObject: payload, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        let text = "[INGRESS_IR] \(line)"
        #if DEBUG
        if let sink { sink(text); return }
        #endif
        RuntimeTraceLogger.shared.trace(text)
    }
}
