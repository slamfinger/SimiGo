import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension HTTPServer {

    // MARK: - Responses History

    func splitResponsesEnvelope(
        _ messages: [JSONValue]
    ) -> (
        preambleMessages: [JSONValue],
        historyMessages: [JSONValue]
    ) {

        var preamble: [JSONValue] = []
        var history: [JSONValue] = []

        var enteredHistory = false

        for message in messages {

            // Read role at the JSONValue layer, avoiding a full round-trip per message
            // (JSONValue → JSONEncoder → JSONSerialization) to read one field.
            // Non-object messages take the jsonValueDictionary == nil branch:
            // they enter history.
            guard
                case .object(let object) = message
            else {
                history.append(message)
                enteredHistory = true
                continue
            }

            let role =
                object["role"]?.string

            if !enteredHistory &&
                (role == "system" || role == "developer") {

                preamble.append(message)

            } else {
                enteredHistory = true
                history.append(message)
            }
        }

        return (
            preamble,
            history
        )
    }

    func mergeResponsesMessages(
        parent: StoredResponse?,
        currentPreamble: [JSONValue],
        currentHistory: [JSONValue]
    ) -> [JSONValue] {

        var merged: [JSONValue] = []

        if !currentPreamble.isEmpty {
            merged.append(
                contentsOf: currentPreamble
            )

        } else if let parent {
            merged.append(
                contentsOf:
                    parent.preambleMessages
            )
        }

        if let parent {
            merged.append(
                contentsOf:
                    parent.historyMessages
            )
        }

        merged.append(
            contentsOf:
                currentHistory
        )

        return merged
    }

    func appendParentHistory(
        parent: StoredResponse?,
        currentHistory: [JSONValue]
    ) -> [JSONValue] {

        var result: [JSONValue] = []

        if let parent {
            result.append(
                contentsOf:
                    parent.historyMessages
            )
        }

        result.append(
            contentsOf:
                currentHistory
        )

        return result
    }

    func appendResponsesAssistantOutput(
        historyMessages: [JSONValue],
        content: String,
        calls: [ParsedToolCall]
    ) -> [JSONValue] {

        var result =
            historyMessages

        var assistant: [String: Any] = [
            "role": "assistant",
            "content": content
        ]

        if !calls.isEmpty {
            assistant["tool_calls"] =
                calls.map { call in
                    [
                        "id": call.id,
                        "type": "function",
                        "function": [
                            "name": call.name,
                            "arguments":
                                call.argumentsJSON
                        ]
                    ]
                }
        }

        if !content.isEmpty || !calls.isEmpty {
            result.append(
                JSONValue.object(
                    assistant.mapValues {
                        JSONValue.any($0)
                    }
                )
            )
        }

        return result
    }

    func shouldStoreResponse(
        _ json: [String: Any]
    ) -> Bool {
        (json["store"] as? Bool) ?? true
    }

    func storeResponse(
        responseId: String,
        agentId: String?,
        sessionId: String,
        logicalBranchId: String,
        preambleMessages: [JSONValue],
        historyMessages: [JSONValue],
        output: [[String: Any]],
        response: [String: Any]
    ) {

        let now = Date()

        responsesStore.put(
            StoredResponse(
                responseId: responseId,
                agentId: agentId,
                sessionId: sessionId,
                logicalBranchId: logicalBranchId,
                preambleMessages:
                    preambleMessages,
                historyMessages:
                    historyMessages,
                output: output,
                response: response,
                createdAt: now,
                lastAccessAt: now
            )
        )

        print(
            "[VeriCarry Protocol] " +
            "[STORE] " +
            "response=\(responseId) " +
            "agent=\(agentId ?? "default") " +
            "session=\(sessionId) " +
            "branch=\(logicalBranchId) " +
            "history=\(historyMessages.count)"
        )
    }


}
