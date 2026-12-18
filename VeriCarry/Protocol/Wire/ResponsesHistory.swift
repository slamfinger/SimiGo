import Foundation
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// Pure Responses history assembly rules, lifted out of the HTTPServer
/// extension so they can be read and tested without an HTTP connection or
/// the Responses store.
///
/// Every function here is a function of the values it is handed. The
/// `HTTPServerResponsesHistory` wrappers keep the existing entry points and
/// pass the parent response's arrays through.
enum ResponsesHistory {

    /// Splits leading system/developer messages into the preamble and leaves
    /// everything from the first other message onward in history.
    static func splitEnvelope(
        _ messages: [JSONValue]
    ) -> (
        preambleMessages: [JSONValue],
        historyMessages: [JSONValue]
    ) {
        var preamble: [JSONValue] = []
        var history: [JSONValue] = []
        var enteredHistory = false

        for message in messages {
            // Read role at the JSONValue layer, avoiding a round-trip per message.
            // Non-object messages enter history.
            guard case .object(let object) = message else {
                history.append(message)
                enteredHistory = true
                continue
            }

            let role = object["role"]?.string

            if !enteredHistory && (role == "system" || role == "developer") {
                preamble.append(message)
            } else {
                enteredHistory = true
                history.append(message)
            }
        }

        return (preamble, history)
    }

    /// Merges the current preamble/history with the continued response's
    /// history. The current preamble wins when present; otherwise the
    /// parent's preamble is kept.
    static func mergeMessages(
        parentPreamble: [JSONValue]?,
        parentHistory: [JSONValue]?,
        currentPreamble: [JSONValue],
        currentHistory: [JSONValue]
    ) -> [JSONValue] {
        var merged: [JSONValue] = []

        if !currentPreamble.isEmpty {
            merged.append(contentsOf: currentPreamble)
        } else if let parentPreamble {
            merged.append(contentsOf: parentPreamble)
        }

        if let parentHistory {
            merged.append(contentsOf: parentHistory)
        }

        merged.append(contentsOf: currentHistory)
        return merged
    }

    /// Parent history followed by the current history; no preamble.
    static func appendParentHistory(
        parentHistory: [JSONValue]?,
        currentHistory: [JSONValue]
    ) -> [JSONValue] {
        var result: [JSONValue] = []
        if let parentHistory {
            result.append(contentsOf: parentHistory)
        }
        result.append(contentsOf: currentHistory)
        return result
    }

    /// Appends one assistant message for the completed turn when the turn
    /// produced text or tool calls. The exact JSON shape is unchanged.
    static func appendAssistantOutput(
        historyMessages: [JSONValue],
        content: String,
        calls: [ParsedToolCall]
    ) -> [JSONValue] {
        var result = historyMessages

        var assistant: [String: Any] = [
            "role": "assistant",
            "content": content,
        ]

        if !calls.isEmpty {
            assistant["tool_calls"] = calls.map { call in
                [
                    "id": call.id,
                    "type": "function",
                    "function": [
                        "name": call.name,
                        "arguments": call.argumentsJSON,
                    ],
                ]
            }
        }

        if !content.isEmpty || !calls.isEmpty {
            result.append(
                JSONValue.object(assistant.mapValues { JSONValue.any($0) }))
        }

        return result
    }

    static func shouldStore(_ json: [String: Any]) -> Bool {
        (json["store"] as? Bool) ?? true
    }
}
