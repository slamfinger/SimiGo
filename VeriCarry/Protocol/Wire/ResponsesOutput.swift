import Foundation
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// Pure Responses response-body construction, lifted out of the HTTPServer
/// extension so the wire shapes can be tested without an HTTP connection.
///
/// The only server-provided value is `model`, resolved by the wrapper from
/// the request and server configuration before calling in.
enum ResponsesOutput {

    static func buildOutput(
        content: String,
        calls: [ParsedToolCall],
        toolAddresses: [String: IRToolAddress] = [:]
    ) -> [[String: Any]] {
        var items: [[String: Any]] = []

        if !content.isEmpty {
            items.append([
                "id": "msg-\(UUID().uuidString.lowercased())",
                "type": "message",
                "status": "completed",
                "role": "assistant",
                "content": [[
                    "type": "output_text",
                    "text": content,
                    "annotations": [],
                ]],
            ])
        }

        for call in calls {
            var item: [String: Any] = [
                "id": "fc-\(UUID().uuidString.lowercased())",
                "type": "function_call",
                "status": "completed",
                "call_id": call.id,
                "name": call.name,
                "arguments": call.argumentsJSON,
            ]
            if let address = toolAddresses[call.name] {
                item["name"] = address.name
                item["namespace"] = address.namespace
            }
            items.append(item)
        }

        return items
    }

    static func makeInProgressResponse(
        responseId: String,
        created: Int,
        json: [String: Any],
        model: String
    ) -> [String: Any] {
        [
            "id": responseId,
            "object": "response",
            "created_at": created,
            "status": "in_progress",
            "model": model,
            "output": [],
            "error": NSNull(),
            "incomplete_details": NSNull(),
            "instructions": json["instructions"] ?? NSNull(),
            "metadata": json["metadata"] ?? [:],
        ]
    }

    /// Build the Responses body for a finished turn. `completion` decides
    /// whether the body is `completed` or `incomplete`, and carries the
    /// incomplete reason; see the call site for the settlement invariant.
    static func makeResponseObject(
        responseId: String,
        created: Int,
        json: [String: Any],
        output: [[String: Any]],
        usage: GenerationUsageReport? = nil,
        completion: GenerationCompletion,
        model: String
    ) -> [String: Any] {
        let usagePayload: [String: Any] = [
            "input_tokens": usage?.inputTokens ?? 0,
            "input_tokens_details": [
                "cached_tokens": usage?.cachedPromptTokens ?? 0,
            ],
            "output_tokens": usage?.outputTokens ?? 0,
            "output_tokens_details": [
                "reasoning_tokens": 0,
            ],
            "total_tokens": usage.map { $0.totalTokens } ?? 0,
        ]
        let incompleteDetails: Any = completion.incompleteReason
            .map { ["reason": $0] } ?? NSNull()

        return [
            "id": responseId,
            "object": "response",
            "created_at": created,
            "status": completion == .complete ? "completed" : "incomplete",
            "completed_at": created,
            "error": NSNull(),
            "incomplete_details": incompleteDetails,
            "instructions": json["instructions"] ?? NSNull(),
            "model": model,
            "output": output,
            "parallel_tool_calls": json["parallel_tool_calls"] ?? true,
            "previous_response_id": json["previous_response_id"] ?? NSNull(),
            "store": json["store"] ?? true,
            "temperature": json["temperature"] ?? 1,
            "text": [
                "format": [
                    "type": "text",
                ],
            ],
            "tool_choice": json["tool_choice"] ?? "auto",
            "tools": json["tools"] ?? [],
            "top_p": json["top_p"] ?? 1,
            "truncation": json["truncation"] ?? "disabled",
            "usage": usagePayload,
            "user": json["user"] ?? NSNull(),
            "metadata": json["metadata"] ?? [:],
        ]
    }

    static func extractAssistantText(
        from outputItems: [[String: Any]]
    ) -> String {
        outputItems.compactMap { item -> String? in
            guard (item["type"] as? String) == "message" else {
                return nil
            }
            guard let content = item["content"] as? [[String: Any]] else {
                return nil
            }
            return content.compactMap { $0["text"] as? String }.joined()
        }.joined()
    }
}
