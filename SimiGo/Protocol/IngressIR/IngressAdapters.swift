import CryptoKit
import Foundation

/// Ingress 形状超出 canonical IR 最小集时的显式拒绝。fail-closed：
/// 每个分支都可由样例复现，不允许「能读就读、读不出就丢」的静默降级。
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

/// 非 function 的工具照原样收，不拒绝。
///
/// IR 是观测面，不是准入面：它只回答「这个请求声明了什么」。让一个观测面
/// 因为「没见过这个类型」而整面返回 ok=false，等于自己把眼睛蒙上——生产
/// 日志里为此瞎过 12 059 次（namespace 10 812 + custom 1 130 + web_search
/// 1 117）。认不出的类型按结构原样入 digest：名字取 `name`→`function.name`
/// →类型名，正文取剥掉 type/name/description 之后剩下的全部。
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

/// OpenAI Chat Completions ingress → IR。qoder／zcode／owner 脚本走本线。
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
            // 非 function 的 chat 工具同样照原样收（见 opaqueToolSpec）。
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

    /// JSONValue → canonical JSON 文本（sortedKeys、紧凑）。nil → nil。
    static func canonicalJSON(_ value: JSONValue?) -> String? {
        guard let value, value != .null else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Responses ingress → IR。codex 走本线：`instructions` 归 system，
/// input items 归消息／function_call／function_call_output 三类，其余显式拒绝。
nonisolated public struct ResponsesIngressAdapter: Sendable {
    public init() {}

    public func adapt(
        input: JSONValue, instructions: String? = nil, tools: [JSONValue]? = nil
    ) throws -> IRConversation {
        var messages: [IRMessage] = []
        if let instructions, !instructions.isEmpty {
            messages.append(IRMessage(role: .system, content: [.text(instructions)]))
        }
        switch input {
        case .string(let text):
            messages.append(IRMessage(role: .user, content: [.text(text)]))
        case .array(let items):
            messages += try items.map { try adaptItem($0) }
        case .null:
            throw IngressAdapterError.missingField("input")
        case .object, .bool, .number:
            throw IngressAdapterError.malformedMessage("input is neither string nor array")
        }
        let specs = try tools.map { try adaptToolList($0) } ?? []
        return IRConversation(messages: messages, tools: specs)
    }

    private func adaptItem(_ value: JSONValue) throws -> IRMessage {
        guard let object = value.object else {
            throw IngressAdapterError.malformedMessage("input item is not an object")
        }
        switch object["type"]?.string ?? "message" {
        case "message":
            guard let roleRaw = object["role"]?.string else {
                throw IngressAdapterError.missingField("input item role")
            }
            guard let role = IRRole(rawValue: roleRaw) else {
                throw IngressAdapterError.unsupportedRole(roleRaw)
            }
            return IRMessage(role: role, content: try adaptContent(object["content"]))
        case "function_call":
            guard let callID = object["call_id"]?.string else {
                throw IngressAdapterError.missingField("function_call.call_id")
            }
            guard let name = object["name"]?.string else {
                throw IngressAdapterError.missingField("function_call.name")
            }
            guard let arguments = object["arguments"]?.string else {
                throw IngressAdapterError.missingField("function_call.arguments")
            }
            return IRMessage(
                role: .assistant,
                content: nil,
                toolCalls: [IRToolCall(callID: callID, name: name, argumentsJSON: arguments)])
        case "function_call_output":
            guard let callID = object["call_id"]?.string else {
                throw IngressAdapterError.missingField("function_call_output.call_id")
            }
            guard let output = object["output"]?.string else {
                throw IngressAdapterError.missingField("function_call_output.output")
            }
            return IRMessage(
                role: .tool, content: [.text(output)], toolCallID: callID)
        case let type:
            throw IngressAdapterError.unsupportedInputItem(type)
        }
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
                // Responses 的文本 part 三形态：input_text／output_text／text。
                guard type == "input_text" || type == "output_text" || type == "text" else {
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

    private func adaptToolList(_ value: [JSONValue]) throws -> [IRToolSpec] {
        try value.map { tool in
            guard let object = tool.object else {
                throw IngressAdapterError.malformedMessage("tools entry is not an object")
            }
            let type = object["type"]?.string ?? "function"
            switch type {
            case "function":
                guard let name = object["name"]?.string else {
                    throw IngressAdapterError.missingField("tools.name")
                }
                return IRToolSpec(
                    name: name,
                    description: object["description"]?.string,
                    parametersJSON: ChatCompletionsIngressAdapter.canonicalJSON(
                        object["parameters"]),
                    strict: try strictFlag(object["strict"], field: "tools.strict"))
            case "custom":
                // codex 的 apply_patch 是 custom tool：有 name/description 和一段
                // 语法格式（format），没有 JSON schema。形状照实收：format 的
                // canonical JSON 放进 parametersJSON，不假装它是 schema。
                guard let name = object["name"]?.string else {
                    throw IngressAdapterError.missingField("tools.name")
                }
                return IRToolSpec(
                    name: name,
                    description: object["description"]?.string,
                    parametersJSON: ChatCompletionsIngressAdapter.canonicalJSON(
                        object["format"]))
            case "web_search":
                // 宿主内置工具，没有 schema；名字本身就是要收的形状。
                return IRToolSpec(
                    name: object["name"]?.string ?? "web_search",
                    description: object["description"]?.string,
                    parametersJSON: nil)
            case "namespace":
                // codex 把 MCP 工具按组声明：type=namespace + 组名 + 说明 + 组内
                // 工具清单（生产日志实测一次请求 10 组，全库 10 812 次）。
                // 组内清单的字段名没有在真实 payload 上验到——codex 二进制里只有
                // tool_namespace / namespace_description / tool_name 三个名字，
                // 不知道数组叫 tools 还是别的。所以不猜：去掉 type/name/
                // description 之后剩下的东西按 canonical JSON 原样收进
                // parametersJSON，结构是什么就记什么，全空则记 nil。
                return opaqueToolSpec(object, type: type)
            default:
                // 没见过的类型不拒绝，照原样收。见 opaqueToolSpec 的注释。
                return opaqueToolSpec(object, type: type)
            }
        }
    }
}

/// MCP ingress → IR。MCP 不是会话型 ingress：一次 tools/call 是
/// (name, arguments) → text 块结果 的工具交互片段。isError 是投递面
/// 元数据，不入消息层（结算／错误记账另有路径）。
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

/// L41 三面接线的共享观测面：chat／responses／mcp 三个 ingress 在请求入口
/// 把 IR 收敛结果记进 trace——同一内部表达由此可观测（face、ok、
/// sha256(canonicalBytes) 前 16 位、消息/工具计数），为 digest 链与 fork 点
/// 的后续消费者提供 substrate。观测 fail-open：adapter 解析失败只记事件，
/// 不改变请求行为；fail-closed 语义保留给显式调用 adapter 的路径。
nonisolated public enum IngressIRTrace {
    #if DEBUG
    /// 测试缝隙：注入后 emit 不落文件，改投 sink（与 MessageSignatureDiagnostics.sink 同型）。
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
