import Foundation

/// The **minimal message layer** of the canonical context IR.
///
/// The semantic shapes of the three ingresses (OpenAI Chat Completions／Responses／MCP)
/// converge here first, then the render layer consumes them; the wire form stays the de
/// facto standard (OpenAI-compatible) and is not reinvented. This layer carries only
/// semantic structure: role／text content／tool calls and declarations. Shapes outside
/// the minimal set — image and other non-text parts, reasoning items, non-function
/// tools, MCP isError — keep their slot as `opaque`: substitution is anchored by index,
/// so dropping or rejecting them would shift every later element.
///
/// Write scope: new files only; it does not attach to the existing parse paths in
/// HTTPServerChat／HTTPServerResponses／HTTPServerMCP. Integration is separate work.
nonisolated public enum IRRole: String, Codable, Sendable, Equatable, CaseIterable {
    case system, developer, user, assistant, tool
    /// An item this layer does not model (reasoning, image part, …). It holds a
    /// position only: no content, not a substitutable element.
    case opaque
}

nonisolated public enum IRContentPart: Codable, Sendable, Equatable {
    case text(String)
}

nonisolated public struct IRToolCall: Codable, Equatable, Sendable {
    public let callID: String
    public let name: String
    /// The JSON text form of arguments is preserved verbatim: no key reordering, no
    /// re-rendering. canonicalBytes is stable only because the input text is stable.
    public let argumentsJSON: String

    public init(callID: String, name: String, argumentsJSON: String) {
        self.callID = callID
        self.name = name
        self.argumentsJSON = argumentsJSON
    }

    private enum CodingKeys: String, CodingKey {
        case callID = "call_id"
        case name
        case argumentsJSON = "arguments_json"
    }
}

nonisolated public struct IRToolSpec: Codable, Equatable, Sendable {
    public let name: String
    public let description: String?
    /// The canonical JSON text form of the parameters schema; nil when absent.
    public let parametersJSON: String?
    /// Structured output enforcement requested by the caller, when supplied.
    public let strict: Bool?
    /// The Responses namespace group this tool was declared in, when it came
    /// from one. A call has to echo it back or the client resolves the name
    /// under the default namespace and finds nothing.
    public let namespace: String?

    public init(
        name: String, description: String?, parametersJSON: String?, strict: Bool? = nil,
        namespace: String? = nil
    ) {
        self.name = name
        self.description = description
        self.parametersJSON = parametersJSON
        self.strict = strict
        self.namespace = namespace
    }

    private enum CodingKeys: String, CodingKey {
        case name, description, strict, namespace
        case parametersJSON = "parameters_json"
    }

    /// The member's own name, qualified by the group it was declared in. The
    /// client joins the same way (`ToolName` display = namespace + name), so a
    /// flat chat tool table and the client's registry agree on one spelling.
    func qualified(by namespace: String) -> IRToolSpec {
        guard !name.hasPrefix(namespace + "_") else { return self }
        return IRToolSpec(
            name: namespace + "_" + name,
            description: description,
            parametersJSON: parametersJSON,
            strict: strict,
            namespace: namespace)
    }
}

nonisolated public struct IRMessage: Codable, Equatable, Sendable {
    public let role: IRRole
    /// nil = no text surface (assistant with only tool_calls, or tool with only result).
    public let content: [IRContentPart]?
    public let toolCalls: [IRToolCall]?
    public let toolCallID: String?
    public let name: String?

    public init(
        role: IRRole, content: [IRContentPart]?, toolCalls: [IRToolCall]? = nil,
        toolCallID: String? = nil, name: String? = nil
    ) {
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.name = name
    }

    private enum CodingKeys: String, CodingKey {
        case role, content
        case toolCalls = "tool_calls"
        case toolCallID = "tool_call_id"
        case name
    }
}

nonisolated public struct IRConversation: Codable, Equatable, Sendable {
    public let messages: [IRMessage]
    /// Client-declared function tools; system／developer semantics are carried by role.
    public let tools: [IRToolSpec]

    public init(messages: [IRMessage], tools: [IRToolSpec] = []) {
        self.messages = messages
        self.tools = tools
    }

    /// Flat tool name → the namespace group it was declared in. A tool call the
    /// engine makes has to be answered with that same group name, or the client
    /// looks it up under the default namespace and finds nothing.
    public var toolNamespaces: [String: String] {
        tools.reduce(into: [:]) { table, spec in
            if let namespace = spec.namespace {
                table[spec.name] = namespace
            }
        }
    }

    /// Byte-stable: the same conversation always yields the same byte string (sortedKeys
    /// recursive sort, compact output, UTF-8). This grounds same-input/same-output
    /// self-tests and cross-adapter equivalence checks; callers must not assume key order.
    public func canonicalBytes() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}
