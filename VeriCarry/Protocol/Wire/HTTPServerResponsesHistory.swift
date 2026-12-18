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
        ResponsesHistory.splitEnvelope(messages)
    }

    func mergeResponsesMessages(
        parent: StoredResponse?,
        currentPreamble: [JSONValue],
        currentHistory: [JSONValue]
    ) -> [JSONValue] {
        ResponsesHistory.mergeMessages(
            parentPreamble: parent?.preambleMessages,
            parentHistory: parent?.historyMessages,
            currentPreamble: currentPreamble,
            currentHistory: currentHistory)
    }

    func appendParentHistory(
        parent: StoredResponse?,
        currentHistory: [JSONValue]
    ) -> [JSONValue] {
        ResponsesHistory.appendParentHistory(
            parentHistory: parent?.historyMessages,
            currentHistory: currentHistory)
    }

    func appendResponsesAssistantOutput(
        historyMessages: [JSONValue],
        content: String,
        calls: [ParsedToolCall]
    ) -> [JSONValue] {
        ResponsesHistory.appendAssistantOutput(
            historyMessages: historyMessages,
            content: content,
            calls: calls)
    }

    func shouldStoreResponse(
        _ json: [String: Any]
    ) -> Bool {
        ResponsesHistory.shouldStore(json)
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
