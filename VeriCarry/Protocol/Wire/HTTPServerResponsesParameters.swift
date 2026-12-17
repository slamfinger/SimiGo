import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension HTTPServer {

    // MARK: - Responses Parameters

    /// Fields the *local* path reads or maps. This is NOT an admission list:
    /// anything outside it is traced and ignored (see `parseResponsesParams`),
    /// never refused. A cloud profile on the Responses wire never reaches this
    /// code — its body is relayed verbatim. On the local path a Responses-only
    /// field like `text` has nowhere to go, so dropping it is correct and
    /// dropping it silently is not; a hard 400 kills a real codex turn.
    private static let supportedResponsesFields: Set<String> = [
        "model", "input", "instructions", "previous_response_id",
        "tools", "tool_choice", "parallel_tool_calls", "store", "stream",
        "temperature", "top_p", "max_output_tokens", "max_completion_tokens", "max_tokens",
        "reasoning", "include", "prompt_cache_key",
        "top_k", "min_p", "repeat_penalty", "presence_penalty",
        "disable_thinking", "enable_thinking", "kvCache",
        "agent_id", "agent", "session_id", "conversation_id", "thread_id", "threadId",
        "branch_id", "logical_branch_id", "request_id", "metadata", "client_metadata",
        "fork_from_branch", "root_id", "root_ids",
        "previous_es_state_id", "continuation_settle",
        "result_contract", "settlement_consumption", "recompute_policy",
        "idempotency_key", "consumer_es_state_id",
    ]

    static func unsupportedResponsesFields(in json: [String: Any]) -> [String] {
        json.keys.filter { !supportedResponsesFields.contains($0) }.sorted()
    }

    static func responsesPayloadError(
        in json: [String: Any],
        requestedModelID: String?,
        primaryModelID: String
    ) -> String {
        // A single message for five different parse failures is anonymous. Log
        // the SHAPE (counts, item types, key names) never the content, so the
        // failing clause is recoverable without a rebuild.
        let items = (json["input"] as? [[String: Any]]) ?? []
        let types = Set(items.compactMap { $0["type"] as? String }).sorted()
        let roles = Set(items.compactMap { $0["role"] as? String }).sorted()
        let sample = items.prefix(4).map { $0.keys.sorted().joined(separator: "|") }
        let tools = (json["tools"] as? [[String: Any]]) ?? []
        let toolShapes = tools.map { tool -> String in
            let type = (tool["type"] as? String) ?? "function"
            let name = ((tool["function"] as? [String: Any])?["name"] as? String)
                ?? (tool["name"] as? String) ?? "-"
            return "\(type):\(name)"
        }
        // `route=-` says only that no model parsed, not which string the client sent,
        // discarding the only diagnostic clue; the log must preserve the raw slug
        // (e.g. a desktop sends a bailian slug to provider=vericarry and gets a 400).
        let rawModel = (json["model"] as? String) ?? "<non-string>"
        RuntimeTraceLogger.shared.trace(
            "[PROTOCOL] responses_reject input=\(items.count) types=\(types) "
                + "roles=\(roles) previous=\(json["previous_response_id"] != nil) "
                + "instructions=\(json["instructions"] != nil) "
                + "tools=\(toolShapes) sample=\(sample) route=\(requestedModelID ?? "-") "
                + "model_raw=\(rawModel)")
        guard let requestedModelID else {
            // "Unknown or missing model" is inaccurate: a missing field falls back
            // to the primary model; reaching here means the string is not in /v1/models
            // State the received string and valid-id source; clients need not guess.
            return "Unknown model \"\(rawModel)\"; expected an id from GET /v1/models"
        }
        if let violation = responsesAdvisoryViolation(
            in: json,
            requestedModelID: requestedModelID,
            primaryModelID: primaryModelID) {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] responses_advisory rejected=\(violation) "
                    + "route=\(requestedModelID)")
            if violation.hasPrefix("reasoning"),
               let effort = responsesReasoningEffort(in: json) {
                traceResponsesReasoning(
                    requested: effort,
                    applied: nil,
                    disposition: .unsupported,
                    route: requestedModelID)
            }
            return Self.advisoryFieldError(violation: violation)
        }
        return "Invalid input or previous_response_id payload"
    }

    static func responsesReasoningEffort(in json: [String: Any]) -> String? {
        (json["reasoning"] as? [String: Any])?["effort"] as? String
    }

    static func responsesReasoningTraceLine(
        requested: String?,
        applied: String?,
        disposition: ReasoningEffortDisposition,
        route: String
    ) -> String {
        "[PROTOCOL] responses_reasoning"
            + " requested=\(requested ?? "-")"
            + " applied=\(applied ?? "-")"
            + " disposition=\(disposition.rawValue)"
            + " route=\(route)"
    }

    static func traceResponsesReasoning(
        requested: String?,
        applied: String?,
        disposition: ReasoningEffortDisposition,
        route: String
    ) {
        RuntimeTraceLogger.shared.trace(responsesReasoningTraceLine(
            requested: requested,
            applied: applied,
            disposition: disposition,
            route: route))
    }

    enum ReasoningEffortDisposition: String {
        case applied
        /// Accepted, but not honourable as asked: the local engine has a
        /// two-state thinking switch, so every tier lands on the same one. Said
        /// out loud rather than reported as `applied`, which would read as if the
        /// requested tier had been honoured.
        case coerced
        case unsupported
        case failed
    }

    /// Names the clause that failed the advisory gate; a generic message makes
    /// a fail-closed 400 impossible to act on. It must report the violation
    /// itself: naming `reasoning effort` for a rejection that came from
    /// `summary` or `include` sends the operator to the wrong field.
    static func advisoryFieldError(violation: String) -> String {
        "Unsupported Responses advisory field: \(violation)"
    }

    /// What is refused here is a *contradiction*, not a value VeriCarry merely
    /// cannot honour. A tier, a summary request or an `include` list is
    /// advisory: the provider decides what to honour, and VeriCarry records what
    /// it actually did. Refusing those rejects real clients — codex sends
    /// `effort: high`, `summary: auto` and `include: reasoning.encrypted_content`
    /// on every turn, so each such rule is one more gate that makes a local
    /// model unusable.
    static func respAdvisoryFieldsSupported(
        in json: [String: Any],
        requestedModelID: String,
        primaryModelID: String
    ) -> Bool {
        responsesAdvisoryViolation(
            in: json, requestedModelID: requestedModelID, primaryModelID: primaryModelID
        ) == nil
    }

    /// Nil means the advisory fields are acceptable. Anything else names the
    /// clause that refused: a bare 400 leaves both the client and the operator
    /// to reconstruct "which advisory field was rejected" by hand.
    static func responsesAdvisoryViolation(
        in json: [String: Any],
        requestedModelID: String,
        primaryModelID: String
    ) -> String? {
        if let raw = json["reasoning"] {
            guard let reasoning = raw as? [String: Any],
                  let effort = reasoning["effort"] as? String
            else { return "reasoning shape" }
            let extra = reasoning.keys
                .filter { $0 != "effort" && $0 != "summary" }.sorted()
            if !extra.isEmpty { return "reasoning.keys=\(extra)" }
            // `summary` asks the provider to report its reasoning back. It is
            // not a switch; the response simply carries no summary field here.
            if let rawSummary = reasoning["summary"] {
                guard rawSummary is String else { return "reasoning.summary shape" }
            }
            if effort == "none" {
                if json["enable_thinking"] as? Bool == true
                    || json["disable_thinking"] as? Bool == false {
                    return "effort=none with explicit thinking switch"
                }
            }
            // Every other tier is accepted on both routes. On a forwarded route
            // the provider decides what it can honour; on a local route the
            // engine has only an on/off thinking switch, so the tier is coerced
            // and recorded (`disposition=coerced`) rather than refused. Refusing
            // it makes every client that sends `high` by default unusable
            // against a local model.
        }
        if let include = json["include"] {
            guard let list = include as? [String] else { return "include shape" }
            // `include` lists response fields the provider should add. VeriCarry
            // adds none of them, and every client must tolerate their absence;
            // refusing the turn over a field VeriCarry does nothing with rejects
            // clients that always send `reasoning.encrypted_content`.
            if !list.isEmpty {
                RuntimeTraceLogger.shared.trace(
                    "[PROTOCOL] responses_include ignored=\(list) "
                        + "route=\(requestedModelID)")
            }
        }
        // Cache keys are advisory; VeriCarry's identity-bound prefix keys stay
        // authoritative, so an empty or odd key is ignored rather than refused.
        if let key = json["prompt_cache_key"], !(key is String) {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] prompt_cache_key ignored route=\(requestedModelID)")
        }
        return nil
    }

    func parseResponsesParams(
        _ json: [String: Any],
        headers: [String: String] = [:]
    ) -> ResponsesParsedRequest? {
        guard let selectedModelID = requestedModelID(from: json),
              Self.respAdvisoryFieldsSupported(
                in: json, requestedModelID: selectedModelID, primaryModelID: modelId),
              !usesLocalSnapshotFeatures(
                json, requestedModelID: selectedModelID) else {
            return nil
        }

        // Guardrail, not gate: unknown fields are reported, then ignored—not a 400.
        // This path renders the local chat form, so a Responses-only field like
        // `text` has no slot to forward and ignoring it is correct; it must still
        // be logged, otherwise it is silent parameter loss.
        let extraFields = Self.unsupportedResponsesFields(in: json)
        if !extraFields.isEmpty {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] responses_extra_fields ignored=\(extraFields) "
                    + "route=\(selectedModelID)")
        }

        let responseId =
            "resp-\(UUID().uuidString.lowercased())"

        let rawInput =
            json["input"]

        // IR is the parse of record for the Responses surface: the wire form is
        // produced from it, so there is one reading of a request, not two.
        let conversation: IRConversation
        do {
            conversation = try ResponsesIRAdapter().adapt(
                input: rawInput.map { JSONValue.any($0) } ?? .null,
                instructions: json["instructions"] as? String,
                tools: (json["tools"] as? [Any]).map { $0.map { JSONValue.any($0) } })
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] responses_ir_rejected error=\(error) route=\(selectedModelID)")
            return nil
        }
        IRTrace.emit("responses", .success(conversation))
        let currentInputMessages = conversation.renderResponsesMessages()
        guard !currentInputMessages.isEmpty else {
            return nil
        }

        // One reader: the IR above already read `tools`, flattening codex's
        // namespace groups into their members and keeping `custom` / host tools
        // as opaque specs. A second reader here used to drop every non-function
        // declaration — most of what codex sends — so the engine saw a turn with
        // almost no tools.
        let tools: [JSONValue]? =
            json.keys.contains("tools") && !(json["tools"] is NSNull)
            ? conversation.renderChatTools()
            : nil

        guard let toolChoice = ToolChoiceSelection.parse(json["tool_choice"]),
              isToolChoiceSelectionValid(toolChoice, tools: tools) else {
            return nil
        }
        var config = extractConfig(from: json)
        config.reasoningEffort = nil
        if let effort = Self.responsesReasoningEffort(in: json) {
            if !isCloudModel(selectedModelID) {
                Self.traceResponsesReasoning(
                    requested: effort,
                    applied: "disableThinking=\(config.disableThinking)",
                    disposition: .coerced,
                    route: selectedModelID)
            } else {
                config.reasoningEffort = effort
                Self.traceResponsesReasoning(
                    requested: effort,
                    applied: "reasoning_effort=\(effort)",
                    disposition: .applied,
                    route: selectedModelID)
            }
        }
        config.toolChoice = toolChoice

        guard
            let identity =
                resolveResponsesIdentity(
                    from: json,
                    headers: headers,
                    responseId: responseId
                )
        else {
            print(
                "[VeriCarry Protocol] " +
                "[RESPONSES] identity resolution failed"
            )

            return nil
        }

        let ingress = IRNormalization(surface: .responses, conversation: conversation)

        let split =
            splitResponsesEnvelope(
                currentInputMessages
            )

        let effectivePreamble:
            [JSONValue]

        if let parent =
            identity.parentResponseId
                .flatMap({
                    responsesStore.get($0)
                }) {

            effectivePreamble =
                split.preambleMessages.isEmpty
                ? parent.preambleMessages
                : split.preambleMessages

        } else {
            effectivePreamble =
                split.preambleMessages
        }

        let parent =
            identity.parentResponseId.flatMap {
                responsesStore.get($0)
            }

        let canonicalMessages =
            mergeResponsesMessages(
                parent: parent,
                currentPreamble: effectivePreamble,
                currentHistory: split.historyMessages
            )

        let parentHistoryCount =
            parent?.historyMessages.count ?? 0

        print(
            "[VeriCarry Protocol] " +
            "[SESSION] " +
            "endpoint=responses " +
            "agent=\(identity.agentId ?? "default") " +
            "session=\(identity.sessionId) " +
            "branch=\(identity.logicalBranchId) " +
            "source=\(identity.source) " +
            "previous=\(identity.parentResponseId ?? "-") " +
            "input=\(currentInputMessages.count) " +
            "parentHistory=\(parentHistoryCount) " +
            "canonical=\(canonicalMessages.count)"
        )

        let esAnchorPresent = json.keys.contains("previous_es_state_id")
        let esAnchorValue = (json["previous_es_state_id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let settleFlagPresent = json.keys.contains("continuation_settle")
        let settleFlagNumber = json["continuation_settle"] as? NSNumber
        let settleFlagIsBoolean = settleFlagNumber.map {
            JSONValue.isBoolean($0)
        } ?? false
        let esSettleRequested = settleFlagIsBoolean
            ? (json["continuation_settle"] as? Bool ?? false) : false
        let managedFields = ManagedContinuationFields.parse(json)
        let requestShapeError: ContinuationTerminal?
        if settleFlagPresent && !settleFlagIsBoolean {
            requestShapeError = .invalidContinuationSettle
        } else {
            requestShapeError = nil
        }

        // Validate a declared task-level contract here, while parsing: the
        // refusal is then reported before generation, by the same gate that
        // already runs ahead of every model call.
        var resultContract: Data?
        var resultContractError: ContinuationTerminal?
        if requestShapeError == nil, json.keys.contains("result_contract") {
            switch Self.validatedResultContract(
                json["result_contract"], settleRequested: esSettleRequested)
            {
            case .usable(let data): resultContract = data
            case .refused(let terminal): resultContractError = terminal
            }
        }

        return ResponsesParsedRequest(
            agentId: identity.agentId,
            sessionId: identity.sessionId,
            logicalBranchId: identity.logicalBranchId,
            currentInputMessages: currentInputMessages,
            canonicalMessages: canonicalMessages,
            ingress: ingress,
            tools: tools,
            config: config,
            responseId: responseId,
            preambleMessages: effectivePreamble,
            currentHistoryMessages: split.historyMessages,
            parent: parent,
            esStateIDPresent: esAnchorPresent,
            esStateID: esAnchorValue,
            continuationSettle: esSettleRequested,
            requestShapeError: requestShapeError,
            resultContract: resultContract,
            resultContractError: resultContractError,
            settlementConsumptionPresent: json.keys.contains("settlement_consumption"),
            settlementConsumptionRaw: json["settlement_consumption"],
            managed: managedFields
        )
    }

    /// A task-level result contract must be self-describing before it may
    /// authorize a settlement: strict-decodable `vericarry.result-contract/v1`
    /// shape AND a non-empty `contract_id`, because the settlement row records
    /// that id — an unnamed contract would be a digest with no name to audit.
    /// The bytes are canonicalised (sorted keys) so the recorded digest depends
    /// on the contract, never on the client's key order.
    enum ResultContractVerdict {
        case usable(Data)
        case refused(ContinuationTerminal)
    }

    static func validatedResultContract(
        _ raw: Any?,
        settleRequested: Bool
    ) -> ResultContractVerdict {
        guard settleRequested else { return .refused(.resultContractWithoutSettlement) }
        guard let object = raw as? [String: Any],
              JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(
                withJSONObject: object, options: [.sortedKeys])
        else {
            return .refused(.resultContractInvalid(detail: "CONTRACT_INVALID_SCHEMA"))
        }
        do {
            let contract = try NativeResultContract.decodeStrict(from: data)
            guard let id = contract.contractID, !id.isEmpty else {
                return .refused(.resultContractInvalid(detail: "CONTRACT_ID_REQUIRED"))
            }
            return .usable(data)
        } catch let error as NativeResultContractError {
            return .refused(.resultContractInvalid(detail: error.code))
        } catch {
            return .refused(.resultContractInvalid(detail: "CONTRACT_UNREADABLE"))
        }
    }


}
