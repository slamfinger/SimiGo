import Foundation
import MLXLMCommon
import VeriCarryRuntimeContract

/// Message-form projections between the wire JSON transcript and the official
/// `Chat.Message` / diagnostics shapes. Pure value conversion: no model, no
/// state, no I/O.
extension NativeMLX {
    // MARK: - Message signature diagnostics projection

    static nonisolated func diagnosticNormalizedMessages(
        sourceMessages: [JSONValue],
        incoming: [Chat.Message]
    ) -> [MessageSignatureDiagnostics.NormalizedMessage] {
        let objectMessages = sourceMessages.filter {
            if case .object = $0 { return true }
            return false
        }
        return incoming.enumerated().map { index, message in
            MessageSignatureDiagnostics.NormalizedMessage(
                role: message.role.rawValue,
                content: message.content,
                hasTool: message.tool != nil,
                sourceStructureSHA256: objectMessages.indices.contains(index)
                    ? MessageSignatureDiagnostics.sourceStructureSHA(objectMessages[index]) : nil)
        }
    }

    // MARK: - Client echo form projection

    /// Convert an assistant reply to the client echo form JSON message (inverse of
    /// makeChatMessages), for transcript sidecar persistence and restoration.
    static nonisolated func assistantToJSON(
        content: String,
        toolCalls: [ToolCall]
    ) -> JSONValue {
        // Empty content is written as .null, not .string(""), to match the client echo
        // form. Rendering comparison requires identical forms; otherwise conditional
        // recovery will always trigger checkpoint staleness on every tool turn.
        // The rendering path (makeChatMessages) reads .null as empty string, zero impact.
        var object: [String: JSONValue] = [
            "role": .string("assistant"),
            "content": content.isEmpty ? .null : .string(content)
        ]
        if !toolCalls.isEmpty {
            let encoder = JSONEncoder()
            let calls: [JSONValue] = toolCalls.map { call in
                let arguments: JSONValue = (try? encoder.encode(call.function.arguments))
                    .flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
                    ?? .object([:])
                var callObject: [String: JSONValue] = [
                    "type": .string("function"),
                    "function": .object([
                        "name": .string(call.function.name),
                        "arguments": arguments
                    ])
                ]
                if let id = call.id {
                    callObject["id"] = .string(id)
                }
                return .object(callObject)
            }
            object["tool_calls"] = .array(calls)
        }
        return .object(object)
    }
}
