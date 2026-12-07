import Foundation
import CoreFoundation
import CryptoKit
import Network
import SimiGoRuntimeContract

/// SimiGo local / LAN-shared OpenAI-compatible HTTP server
///
/// Design boundaries:
/// - Owns HTTP/TCP, OpenAI JSON, SSE, conn lifecycle, Responses state, cancellation.
/// - Does not own the generation queue / KV cache / prefix cache / tool execution.
/// - NativeMLX.generate(...) is the only inference entry point.
/// - NativeMLX.SessionGenerationGate enforces concurrency consistency in one Session.
///
/// Session / KV layering principles:
///
/// 1. HTTPServer only determines which logical Session a request belongs to.
/// 2. HTTPServer does not infer Session from messages.
/// 3. HTTPServer never compresses SessionId across requests to reuse KV.
/// 4. NativeMLX / KV Runtime decides physical KV reuse from the real token prefix,
///    tool fingerprint, runtime lineage, and other conditions.
///
/// OpenAI Chat / Completions:
///
///     explicit session
///             ↓
///     preserve client identity
///             ↓
///     no explicit session
///             ↓
///     request-scoped session
///
/// Forbidden:
///
///     messages
///        ↓
///     deriveStableSessionId()
///        ↓
///     forced Session merging
///
/// Responses:
///
/// previous_response_id
///         ↓
/// StoredResponse
///         ↓
/// parent.agentId / parent.sessionId / parent.logicalBranchId
///         ↓
/// canonicalMessages
///         ↓
/// NativeMLX.generate(...)
///         ↓
/// StoredResponse(newResponseId)
///
/// StoredResponse stores only protocol-level logical history, never Physical KV.
/// NativeMLX decides physical KV reuse from the real token prefix,
/// tool fingerprint, and runtime lineage.
// MARK: - Responses State


struct StoredResponse: @unchecked Sendable {
    let responseId: String
    let agentId: String?
    let sessionId: String
    let logicalBranchId: String
    let preambleMessages: [JSONValue]
    let historyMessages: [JSONValue]
    let output: [[String: Any]]
    let response: [String: Any]
    let createdAt: Date
    let lastAccessAt: Date
}

final class ResponsesStateStore: @unchecked Sendable {
    private let lock = NSLock()
    private let maxCount: Int
    private let ttl: TimeInterval
    private var entries: [String: StoredResponse] = [:]

    init(
        maxCount: Int = RuntimeTuning.responsesStoreMaxCount,
        ttl: TimeInterval = RuntimeTuning.responsesStoreTTLSeconds
    ) {
        self.maxCount = max(1, maxCount)
        self.ttl = max(1, ttl)
    }

    func get(_ responseId: String) -> StoredResponse? {
        lock.withLock {
            purgeExpiredLocked()

            guard let current = entries[responseId] else {
                return nil
            }

            let refreshed = StoredResponse(
                responseId: current.responseId,
                agentId: current.agentId,
                sessionId: current.sessionId,
                logicalBranchId: current.logicalBranchId,
                preambleMessages: current.preambleMessages,
                historyMessages: current.historyMessages,
                output: current.output,
                response: current.response,
                createdAt: current.createdAt,
                lastAccessAt: Date()
            )

            entries[responseId] = refreshed
            return refreshed
        }
    }

    func put(_ response: StoredResponse) {
        lock.withLock {
            purgeExpiredLocked()
            entries[response.responseId] = response

            guard entries.count > maxCount else {
                return
            }

            let victims = entries.values.sorted {
                $0.lastAccessAt < $1.lastAccessAt
            }

            let removeCount = entries.count - maxCount

            for victim in victims.prefix(max(0, removeCount)) {
                entries.removeValue(forKey: victim.responseId)
            }
        }
    }

    func clear() {
        lock.withLock {
            entries.removeAll()
        }
    }

    func purgeExpiredLocked() {
        let deadline = Date().addingTimeInterval(-ttl)

        entries = entries.filter {
            $0.value.lastAccessAt >= deadline
        }
    }
}

// MARK: - Responses Streaming State

final class ResponsesStreamState: @unchecked Sendable {
    private let lock = NSLock()

    /// Flat tool name → the (group, member) pair the client registered. A call
    /// carried back keeps both halves: the client resolves the pair by exact key
    /// lookup, so a flat name alone falls through to the default namespace.
    private let toolAddresses: [String: IRToolAddress]

    /// Flat names the client declared freeform (`type: "custom"`). A chat engine
    /// answers them as ordinary function calls, so the reply has to be turned back
    /// into the item the client declared or the client cannot execute it.
    private let freeformNames: Set<String>

    private var sequenceNumber = 0
    private var outputItems: [[String: Any]] = []

    private var messageItemId: String?
    private var messageText = ""
    private var messageContentStarted = false

    init(toolAddresses: [String: IRToolAddress] = [:], freeformNames: Set<String> = []) {
        self.toolAddresses = toolAddresses
        self.freeformNames = freeformNames
    }

    func nextSequence() -> Int {
        lock.withLock {
            sequenceNumber += 1
            return sequenceNumber
        }
    }

    func appendAssistantText(_ text: String) -> [[String: Any]] {
        guard !text.isEmpty else {
            return []
        }

        return lock.withLock {
            var events: [[String: Any]] = []

            let itemId: String
            let outputIndex: Int

            if let existingId = messageItemId {
                itemId = existingId

                outputIndex =
                    outputItems.firstIndex {
                        ($0["id"] as? String) == existingId
                    }
                    ?? max(outputItems.count - 1, 0)

            } else {
                itemId = "msg-\(UUID().uuidString.lowercased())"
                outputIndex = outputItems.count

                messageItemId = itemId

                let item: [String: Any] = [
                    "id": itemId,
                    "type": "message",
                    "status": "in_progress",
                    "role": "assistant",
                    "content": []
                ]

                outputItems.append(item)

                events.append([
                    "type": "response.output_item.added",
                    "sequence_number": nextSequenceLocked(),
                    "output_index": outputIndex,
                    "item": item
                ])
            }

            if !messageContentStarted {
                messageContentStarted = true

                events.append([
                    "type": "response.content_part.added",
                    "sequence_number": nextSequenceLocked(),
                    "item_id": itemId,
                    "output_index": outputIndex,
                    "content_index": 0,
                    "part": [
                        "type": "output_text",
                        "text": "",
                        "annotations": []
                    ]
                ])
            }

            messageText += text

            events.append([
                "type": "response.output_text.delta",
                "sequence_number": nextSequenceLocked(),
                "item_id": itemId,
                "output_index": outputIndex,
                "content_index": 0,
                "delta": text,
                "logprobs": []
            ])

            return events
        }
    }

    func appendToolCall(_ call: ParsedToolCall) -> [[String: Any]] {
        return lock.withLock {
            var events: [[String: Any]] = []

            if let closed = closeAssistantMessageLocked() {
                events.append(contentsOf: closed.events)
            }

            let outputIndex = outputItems.count
            let itemId = "fc-\(UUID().uuidString.lowercased())"

            if freeformNames.contains(call.name), let input = call.arguments["input"]?.string {
                var inProgress: [String: Any] = [
                    "id": itemId,
                    "type": "custom_tool_call",
                    "status": "in_progress",
                    "call_id": call.id,
                    "name": call.name,
                    "input": "",
                ]
                if let address = toolAddresses[call.name] {
                    inProgress["name"] = address.name
                    inProgress["namespace"] = address.namespace
                }
                outputItems.append(inProgress)
                events.append([
                    "type": "response.output_item.added",
                    "sequence_number": nextSequenceLocked(),
                    "output_index": outputIndex,
                    "item": inProgress,
                ])
                events.append([
                    "type": "response.custom_tool_call_input.delta",
                    "sequence_number": nextSequenceLocked(),
                    "item_id": itemId,
                    "output_index": outputIndex,
                    "delta": input,
                ])
                events.append([
                    "type": "response.custom_tool_call_input.done",
                    "sequence_number": nextSequenceLocked(),
                    "item_id": itemId,
                    "output_index": outputIndex,
                    "input": input,
                ])
                var doneItem = inProgress
                doneItem["status"] = "completed"
                doneItem["input"] = input
                outputItems[outputIndex] = doneItem
                events.append([
                    "type": "response.output_item.done",
                    "sequence_number": nextSequenceLocked(),
                    "output_index": outputIndex,
                    "item": doneItem,
                ])
                return events
            }

            var inProgress: [String: Any] = [
                "id": itemId,
                "type": "function_call",
                "status": "in_progress",
                "call_id": call.id,
                "name": call.name,
                "arguments": ""
            ]
            if let address = toolAddresses[call.name] {
                inProgress["name"] = address.name
                inProgress["namespace"] = address.namespace
            }

            outputItems.append(inProgress)

            events.append([
                "type": "response.output_item.added",
                "sequence_number": nextSequenceLocked(),
                "output_index": outputIndex,
                "item": inProgress
            ])

            events.append([
                "type": "response.function_call_arguments.delta",
                "sequence_number": nextSequenceLocked(),
                "item_id": itemId,
                "output_index": outputIndex,
                "delta": call.argumentsJSON
            ])

            events.append([
                "type": "response.function_call_arguments.done",
                "sequence_number": nextSequenceLocked(),
                "item_id": itemId,
                "output_index": outputIndex,
                "arguments": call.argumentsJSON
            ])

            var doneItem: [String: Any] = [
                "id": itemId,
                "type": "function_call",
                "status": "completed",
                "call_id": call.id,
                "name": call.name,
                "arguments": call.argumentsJSON
            ]
            if let address = toolAddresses[call.name] {
                doneItem["name"] = address.name
                doneItem["namespace"] = address.namespace
            }

            outputItems[outputIndex] = doneItem

            events.append([
                "type": "response.output_item.done",
                "sequence_number": nextSequenceLocked(),
                "output_index": outputIndex,
                "item": doneItem
            ])

            return events
        }
    }

    func closeAssistantMessage() -> [[String: Any]] {
        lock.withLock {
            closeAssistantMessageLocked()?.events ?? []
        }
    }

    func snapshotOutputItems() -> [[String: Any]] {
        lock.withLock {
            outputItems
        }
    }

    func closeAssistantMessageLocked() -> (
        itemId: String,
        outputIndex: Int,
        doneItem: [String: Any],
        events: [[String: Any]]
    )? {
        guard let itemId = messageItemId else {
            return nil
        }

        let outputIndex =
            outputItems.firstIndex {
                ($0["id"] as? String) == itemId
            }
            ?? max(outputItems.count - 1, 0)

        var events: [[String: Any]] = []

        if messageContentStarted {
            // Official event hierarchy: text finalized must precede part finalized;
            // output_text.done must not be replaced by response.completed.
            events.append([
                "type": "response.output_text.done",
                "sequence_number": nextSequenceLocked(),
                "item_id": itemId,
                "output_index": outputIndex,
                "content_index": 0,
                "text": messageText
            ])

            events.append([
                "type": "response.content_part.done",
                "sequence_number": nextSequenceLocked(),
                "item_id": itemId,
                "output_index": outputIndex,
                "content_index": 0,
                "part": [
                    "type": "output_text",
                    "text": messageText,
                    "annotations": []
                ]
            ])
        }

        let doneMessage: [String: Any] = [
            "id": itemId,
            "type": "message",
            "status": "completed",
            "role": "assistant",
            "content": [[
                "type": "output_text",
                "text": messageText,
                "annotations": []
            ]]
        ]

        if outputIndex < outputItems.count {
            outputItems[outputIndex] = doneMessage
        }

        events.append([
            "type": "response.output_item.done",
            "sequence_number": nextSequenceLocked(),
            "output_index": outputIndex,
            "item": doneMessage
        ])

        messageItemId = nil
        messageText = ""
        messageContentStarted = false

        return (
            itemId,
            outputIndex,
            doneMessage,
            events
        )
    }

    func nextSequenceLocked() -> Int {
        sequenceNumber += 1
        return sequenceNumber
    }
}

// MARK: - Responses State Types

struct ResponsesIdentity: Sendable {
    let agentId: String?
    let sessionId: String
    let logicalBranchId: String
    let source: String
    let parentResponseId: String?
}

struct ResponsesParsedRequest: @unchecked Sendable {
    let agentId: String?
    let sessionId: String
    let logicalBranchId: String

    let currentInputMessages: [JSONValue]
    let canonicalMessages: [JSONValue]

    /// Semantic surface of this turn's input (chat-form) after normalization via the
    /// shared entry; shapes outside the IR minimum set are rejected, not sent to wire.
    let ingress: IngressNormalization?

    let tools: [JSONValue]?
    let config: ModelConfig

    /// Flat tool name → the (group, member) pair the client registered, read from
    /// the same IR table the engine was handed.
    var toolAddresses: [String: IRToolAddress] {
        ingress?.conversation.toolAddresses ?? [:]
    }

    var freeformToolNames: Set<String> {
        Set((ingress?.conversation.tools ?? []).filter(\.isFreeform).map(\.flatName))
    }

    let responseId: String

    let preambleMessages: [JSONValue]
    let currentHistoryMessages: [JSONValue]

    let parent: StoredResponse?

    /// Opt-in ES/IS continuation anchor (`previous_es_state_id`). When the
    /// field is absent this is (false, nil) and the dispatch path is the
    /// unchanged ordinary Responses continuation. Present-but-blank stays
    /// `esStateIDPresent == true` with a nil/empty value so the gate can
    /// fail closed instead of silently falling back.
    let esStateIDPresent: Bool
    let esStateID: String?
    /// Explicit acceptance of stale/missing upstream freshness only. The
    /// native admission and settlement transaction still enforce payload integrity.
    let acceptInvalidatedDependency: Bool

    /// Explicit post-generation settlement opt-in (`continuation_settle`).
    /// Absent/false leaves the dispatch path unchanged. Present values must be
    /// actual JSON booleans; malformed values are refused, never defaulted false.
    let continuationSettle: Bool
    let requestShapeError: ContinuationTerminal?

    /// Task-level result contract supplied as `result_contract` (an object in
    /// `simigo.result-contract/v1` form). `nil` = the restatement default, so an
    /// ordinary request keeps its existing behaviour. Parse failures land in
    /// `resultContractError` and refuse the request BEFORE generation — the
    /// default is never substituted silently.
    let resultContract: Data?
    let resultContractError: ContinuationTerminal?

    /// Raw `settlement_consumption` payload when the key is present. Presence is
    /// recorded separately from presence-of-nil so a malformed payload is a
    /// typed refusal, never a silent fallback to ordinary generation.
    let settlementConsumptionPresent: Bool
    let settlementConsumptionRaw: Any?

    /// C-scope managed-continuation fields (`recompute_policy`,
    /// `idempotency_key`, `consumer_es_state_id`, `root_ids`). Parsed on every
    /// request; `isInert` means the dispatch must stay on the pre-C path.
    let managed: ManagedContinuationFields
}


extension HTTPServer {
    /// ES/IS continuation admission gate for the Responses path. Returns
    /// the messages to generate with, or `nil` when an HTTP refusal has
    /// already been sent (the caller must return without generating).
    ///
    /// Continuation response contract v0.1 (structured `error_kind` /
    /// `reason_code` in the JSON body; see ContinuationSettlement.swift):
    ///
    /// * anchor absent, no settle flag  -> `parsed.canonicalMessages` unchanged.
    /// * anchor absent + settle flag    -> 400 SETTLEMENT_WITHOUT_ANCHOR, no
    ///   generation, no authority invoked.
    /// * present but empty / malformed  -> 422 INPUT_ADMISSION_REFUSED,
    ///   reason_code `invalid_anchor`, no generation.
    /// * settle asked, no settlement
    ///   authority wired               -> 503 SETTLEMENT_AUTHORITY_UNAVAILABLE,
    ///   fail closed BEFORE generation and before the admission call.
    /// * no admission authority wired   -> 503 ADMISSION_AUTHORITY_UNAVAILABLE,
    ///   no generation.
    /// * native IS admission refuses    -> 422 INPUT_ADMISSION_REFUSED,
    ///   reason_code `is_refusal`.
    /// * unknown admission-stage error  -> 500 ADMISSION_ENGINE_ERROR (never 422).
    /// * admission verifies             -> recovered IS value feeds the
    ///   continuation (appended as the generation input).
    func continuationGate(
        parsed: ResponsesParsedRequest,
        context: ConnectionContext
    ) async -> [JSONValue]? {
        // Client disconnect / cancellation can race this asynchronous preflight.
        // Do not invoke an admission authority for a request that is already done.
        guard !context.closed, !Task.isCancelled else {
            return nil
        }

        // A declared-but-unusable task contract refuses HERE, before any model
        // call — including on a request that carries no anchor at all.
        if let terminal = parsed.requestShapeError {
            sendTerminal(terminal, context: context)
            return nil
        }
        if let terminal = parsed.resultContractError {
            sendTerminal(terminal, context: context)
            return nil
        }
        guard parsed.esStateIDPresent else {
            if parsed.continuationSettle {
                sendTerminal(.settleWithoutAnchor, context: context)
                return nil
            }
            return parsed.canonicalMessages
        }
        guard let anchor = parsed.esStateID, !anchor.isEmpty else {
            sendTerminal(
                ContinuationAdmissionFailure.invalidAnchor.terminal,
                context: context
            )
            return nil
        }
        // Fail closed before ANY authority work: a settle request whose
        // settlement authority is missing must not produce a generation that
        // can never be settled.
        if parsed.continuationSettle, continuationSettlement == nil {
            sendTerminal(.settlementAuthorityUnavailable, context: context)
            return nil
        }
        guard let admission = continuationAdmission else {
            sendTerminal(.admissionAuthorityUnavailable, context: context)
            return nil
        }
        do {
            let outcome = try await admission(
                anchor, parsed.acceptInvalidatedDependency)
            // The client may disappear or the request task may be cancelled while
            // the authority is suspended. Re-check before publishing either the
            // per-request binding or the KV bind grant.
            guard !context.closed, !Task.isCancelled else {
                return nil
            }
            // Part 2 wiring: THIS request executes under a fresh child ES, and
            // the admission's verified bindings travel with it. Both are pinned
            // on the per-request context BEFORE generation, so generation, the
            // settlement attribution and the returned child id are the same
            // identity — not a decoration added after the fact.
            let childESStateID = "es-" + UUID().uuidString.lowercased()
            context.setContinuationBinding(
                ContinuationRequestBinding(
                    parentESStateID: anchor,
                    parentSettlementID: outcome.settlementID,
                    childESStateID: childESStateID,
                    verifiedBindings: outcome.verifiedBindings,
                    acceptInvalidatedDependency: parsed.acceptInvalidatedDependency,
                    riskNotices: outcome.riskNotices))
            // A-2: the IS settlement is the PRE-AUTHORITY for KV reuse on this
            // continuation. The digests verified by admission travel to the child
            // ES; the pool bind site re-checks them against the representation it
            // is about to consume. No KV binding in the settlement therefore means
            // NO authority to reuse KV state — the bind is refused and the turn
            // prefills cold. Requests without an ES anchor register nothing, so the
            // everyday path stays byte-identical to before A-2.
            //
            // The producer identity rows travel in the SAME grant (disjoint `kv.*`
            // / `producer.*` namespaces): the bind site gates physical restore on
            // both the prefix boundary AND an exact model+tokenizer identity match.
            ISKVBindAuthority.shared.register(
                esStateID: childESStateID,
                verdict: outcome.kvBindings.isEmpty
                    ? .unauthorized(reason: "no_settled_kv_binding")
                    : .authorized(outcome.kvBindings.merging(outcome.producerBindings) { kv, _ in kv }))
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] continuation_admitted"
                + " r=\(RuntimeTraceLogger.short(context.requestId))"
                + " parent=\(anchor) child=\(childESStateID)"
                + " bindings=\(outcome.verifiedBindings.count)"
                + " kvBindings=\(outcome.kvBindings.count)")
            return parsed.canonicalMessages + [
                JSONValue.object([
                    "role": .string("user"),
                    "content": .string(outcome.recoveredValue)
                ])
            ]
        } catch {
            // Cancellation is not an admission refusal or engine failure. In
            // particular, never try to write a terminal to a request that has
            // already been closed by its peer.
            guard !context.closed, !Task.isCancelled else {
                return nil
            }
            sendTerminal(continuationAdmissionTerminal(for: error), context: context)
            return nil
        }
    }

    /// Write one structured continuation terminal (contract v0.1).
    func sendTerminal(_ terminal: ContinuationTerminal, context: ConnectionContext) {
        sendError(
            terminal.message,
            status: terminal.status,
            on: context.connection,
            context: context,
            errorKind: terminal.errorKind,
            reasonCode: terminal.reasonCode
        )
    }

    /// Post-generation settlement step (non-streaming Responses path).
    /// Runs the injected authority over the ACTUAL generated text; the native
    /// gate and the authoritative store stay the single settlement path.
    /// `.refused` means an error terminal was already written and the caller
    /// must return without emitting a completed response.
    func settlementStep(
        parsed: ResponsesParsedRequest,
        generatedText: String,
        context: ConnectionContext
    ) async -> ContinuationSettlementStep {
        guard parsed.continuationSettle else { return .notRequested }
        guard let handler = continuationSettlement else {
            sendTerminal(.settlementAuthorityUnavailable, context: context)
            return .refused
        }
        // Fail closed: settlement is only ever authorized by THIS request's own
        // successful admission. A missing binding (or one anchored elsewhere)
        // never falls back to `state.nextInput`.
        guard
            let binding = context.continuationBinding,
            let anchor = parsed.esStateID,
            !anchor.isEmpty,
            binding.parentESStateID == anchor
        else {
            sendTerminal(.settlementEngineError, context: context)
            return .refused
        }
        do {
            return .settled(
                try await handler(
                    ContinuationSettlementRequest(
                        generatedText: generatedText,
                        parentESStateID: binding.parentESStateID,
                        parentSettlementID: binding.parentSettlementID,
                        childESStateID: binding.childESStateID,
                        verifiedBindings: binding.verifiedBindings,
                        acceptInvalidatedDependency: binding.acceptInvalidatedDependency,
                        contractJSON: parsed.resultContract)))
        } catch {
            sendTerminal(continuationSettlementTerminal(for: error), context: context)
            return .refused
        }
    }

    // MARK: - Settlement consumption step (zero model calls)

    enum SettlementConsumptionDispatch {
        /// A typed terminal was already written; return without generating.
        case refused
        case consumed(SettlementConsumptionReceipt)
        case recompute(reason: String)
    }

    /// Parse the typed payload strictly, then drive the injected consumption
    /// authority. Nothing here calls the model; a refusal writes its terminal
    /// and the dispatch must return.
    func settlementConsumptionStep(
        parsed: ResponsesParsedRequest,
        context: ConnectionContext
    ) async -> SettlementConsumptionDispatch {
        let entry: SettlementConsumptionEntry
        do {
            guard let raw = parsed.settlementConsumptionRaw else {
                throw SettlementConsumptionEntry.ParseError.invalidField(
                    "settlement_consumption (must be an object)")
            }
            entry = try SettlementConsumptionEntry.parse(raw)
        } catch {
            sendTerminal(settlementConsumptionTerminal(for: error), context: context)
            return .refused
        }
        guard let handler = settlementConsumption else {
            sendTerminal(.consumptionAuthorityUnavailable, context: context)
            return .refused
        }
        do {
            switch try await handler(entry) {
            case .consumed(let receipt):
                return .consumed(receipt)
            case .recompute(let reason):
                return .recompute(reason: reason)
            }
        } catch {
            sendTerminal(settlementConsumptionTerminal(for: error), context: context)
            return .refused
        }
    }

    /// Build the completed Responses body for a zero-call consumption. The
    /// served text is the re-admitted settled value; `store` is false because
    /// this is NOT a generated turn and must not enter response history as if
    /// the model had produced it.
    func sendSettlementConsumptionResponse(
        _ receipt: SettlementConsumptionReceipt,
        parsed: ResponsesParsedRequest,
        json: [String: Any],
        context: ConnectionContext
    ) {
        let created = Int(Date().timeIntervalSince1970)
        var response = makeResponseObject(
            responseId: parsed.responseId,
            created: created,
            json: json,
            output: buildResponsesOutput(content: receipt.value, calls: []),
            usage: nil,
            completion: .complete)
        response["store"] = false
        response["settlement_consumption"] = [
            "outcome": "consumed",
            "consumption_id": receipt.consumptionID,
            "source_settlement_id": receipt.sourceSettlementID,
            "consumer_es_state_id": receipt.consumerESStateID,
            "consumer_settlement_id": receipt.consumerSettlementID,
            "demand_id": receipt.demandID,
            "canonical_digest": receipt.canonicalDigest,
            "model_calls": receipt.modelCalls,
            "reused_existing": receipt.reusedExisting,
            "accept_invalidated_dependency": receipt.acceptInvalidatedDependency,
            "risk_notices": receipt.riskNotices.map { notice -> [String: Any] in
                [
                    "code": notice.code,
                    "settlement_id": notice.settlementID,
                    "detail": notice.detail,
                ]
            },
            "derived_settlement": true,
            "contract": [
                "id": receipt.contractID,
                "demand_class": receipt.demandClass,
                "version": receipt.contractVersion,
                "extract": receipt.extractField,
            ],
        ]
        sendJSON(
            response,
            status: 200,
            on: context.connection,
            context: context)
    }

    // MARK: - Managed continuation step (C)

    enum ManagedContinuationPreflight {
        /// No C-scope field: the dispatch stays on the pre-C path.
        case inert
        /// A typed terminal was already written; return without generating.
        case refused
        case managed(policy: RecomputePolicy, anchor: String)
    }

    enum ManagedContinuationDispatch {
        /// A typed terminal was already written; return without a body.
        case refused
        case completed(ManagedContinuationResult)
    }

    /// Request-shape and policy gate for the managed-continuation entry. It runs
    /// BEFORE any generation tracking or authority work, so a refused request
    /// never calls the model, never creates a snapshot and never settles.
    ///
    /// Validation order is fixed: shape, then value legality, then mutual
    /// exclusion, then other request semantics.
    ///
    /// * no C-scope field                  -> `.inert`, ordinary path unchanged
    /// * unusable C-scope field            -> 422 INPUT_ADMISSION_REFUSED
    /// * unsupported / anchorless policy   -> 400 INVALID_REQUEST_ENTRY
    /// * policy + settlement_consumption   -> 400 recompute_policy_conflict
    /// * policy + continuation_settle      -> 422 (the managed commit settles)
    /// * policy + no usable anchor         -> 422 INPUT_ADMISSION_REFUSED
    func managedContinuationPreflight(
        parsed: ResponsesParsedRequest,
        context: ConnectionContext
    ) -> ManagedContinuationPreflight {
        // Control-field shape is checked before any operation is admitted.
        if let terminal = parsed.requestShapeError {
            sendTerminal(terminal, context: context)
            return .refused
        }
        // Shape first: a C-scope field that cannot be used is refused even when
        // no policy arrived, so a typo never hides behind an inert request.
        if let shapeError = parsed.managed.shapeError {
            sendTerminal(
                ManagedContinuationFailure.invalidRequest(shapeError).terminal,
                context: context)
            return .refused
        }
        guard parsed.managed.policyPresent else {
            if parsed.settlementConsumptionPresent,
                (parsed.esStateIDPresent || parsed.continuationSettle
                    || parsed.managed.hasCScopeFields
                    || parsed.resultContract != nil || parsed.resultContractError != nil)
            {
                sendTerminal(.conflictingResponseOperations, context: context)
                return .refused
            }
            guard parsed.managed.hasCScopeFields else { return .inert }
            sendTerminal(
                ManagedContinuationFailure.invalidRequest(
                    "\(RecomputePolicy.requestKey) (required with idempotency_key, consumer_es_state_id or root_ids)"
                ).terminal,
                context: context)
            return .refused
        }
        let policy: RecomputePolicy
        do {
            policy = try RecomputePolicy.resolve(
                managedAnchorPresent: parsed.esStateIDPresent,
                settlementConsumptionPresent: parsed.settlementConsumptionPresent,
                raw: parsed.managed.policyRaw)
        } catch {
            sendTerminal(managedContinuationTerminal(for: error), context: context)
            return .refused
        }
        // The managed commit owns its settlement; a second legacy settle request
        // would double-settle the same turn.
        if parsed.continuationSettle {
            sendTerminal(
                ManagedContinuationFailure.invalidRequest(
                    "continuation_settle (managed continuation settles its own commit)"
                ).terminal,
                context: context)
            return .refused
        }
        guard let anchor = parsed.esStateID, !anchor.isEmpty else {
            sendTerminal(
                ManagedContinuationFailure.refused(
                    ManagedRefusal.Refusal(
                        cause: .invalidAnchor, origin: .request, phase: .pre)
                ).terminal,
                context: context)
            return .refused
        }
        return .managed(policy: policy, anchor: anchor)
    }

    /// Drive the injected managed pipeline (P1 → S → G → P2) for one request.
    /// The handler owns the DB and the model; this layer only reports.
    func managedContinuationStep(
        parsed: ResponsesParsedRequest,
        policy: RecomputePolicy,
        anchor: String,
        context: ConnectionContext
    ) async -> ManagedContinuationDispatch {
        guard let handler = managedContinuation else {
            sendTerminal(
                ManagedContinuationFailure.unavailable.terminal,
                context: context)
            return .refused
        }
        do {
            let result = try await handler(
                ManagedContinuationRequest(
                    requestId: context.requestId,
                    agentId: parsed.agentId,
                    sessionId: parsed.sessionId,
                    logicalBranchId: parsed.logicalBranchId,
                    anchorESStateID: anchor,
                    policy: policy,
                    idempotencyKey: parsed.managed.idempotencyKey,
                    consumerESStateID: parsed.managed.consumerESStateID,
                    rootIDs: parsed.managed.rootIDs,
                    messages: parsed.canonicalMessages,
                    tools: parsed.tools,
                    config: parsed.config))
            return .completed(result)
        } catch {
            sendTerminal(managedContinuationTerminal(for: error), context: context)
            return .refused
        }
    }

    /// Emit the completed Responses body for a committed or replayed managed
    /// execution. `replayable` stays JSON null unless the commit attested it.
    func sendManagedContinuationResponse(
        _ result: ManagedContinuationResult,
        policy: RecomputePolicy,
        anchor: String,
        parsed: ResponsesParsedRequest,
        json: [String: Any],
        keepalive: NonStreamingKeepalive,
        context: ConnectionContext
    ) {
        let created = Int(Date().timeIntervalSince1970)
        let output = buildResponsesOutput(
            content: result.content,
            calls: result.toolCalls,
            toolAddresses: parsed.toolAddresses)
        var response = makeResponseObject(
            responseId: parsed.responseId,
            created: created,
            json: json,
            output: output,
            usage: result.usage,
            completion: .complete)
        response["managed_continuation"] = managedContinuationPayload(
            result, policy: policy, anchor: anchor)
        // A replay produced no new turn, so it must not enter response history
        // as if the model had generated it again.
        let shouldStore = shouldStoreResponse(json) && !result.reusedExecution
        response["store"] = shouldStore
        if shouldStore {
            storeResponse(
                responseId: parsed.responseId,
                agentId: parsed.agentId,
                sessionId: parsed.sessionId,
                logicalBranchId: parsed.logicalBranchId,
                preambleMessages: parsed.preambleMessages,
                historyMessages: appendParentHistory(
                    parent: parsed.parent,
                    currentHistory: appendResponsesAssistantOutput(
                        historyMessages: parsed.currentHistoryMessages,
                        content: result.content,
                        calls: result.toolCalls)),
                output: output,
                response: response)
        }
        if keepalive.committed {
            sendDeferredJSONTerminal(
                response,
                context: context
            )
        } else {
            sendJSON(
                response,
                status: 200,
                on: context.connection,
                context: context)
        }
    }

    func managedContinuationPayload(
        _ result: ManagedContinuationResult,
        policy: RecomputePolicy,
        anchor: String
    ) -> [String: Any] {
        [
            "outcome": result.reusedExecution
                ? "replayed"
                : (result.recomputed ? "recomputed" : "committed"),
            "execution_id": result.executionID,
            "es_state_id": result.childESStateID,
            "parent_es_state_id": anchor,
            "settlement_id": result.settlementID,
            "declared_snapshot_id": result.declaredSnapshotID,
            "final_snapshot_id": result.finalSnapshotID,
            "idempotency_fingerprint": result.fingerprint,
            "model_calls": result.modelCalls,
            "settlements_written": result.settlementsWritten,
            "replayable": result.replayable.map { $0 as Any } ?? NSNull(),
            "recomputed": result.recomputed,
            "reused_execution": result.reusedExecution,
            "recompute_policy": policy.rawValue,
        ]
    }

    /// Slice 8 Part 2: make the admitted child ES the EXECUTION/CACHE identity of
    /// THIS generation. The runtime keys its session (and therefore its KV cache
    /// and checkpoints) by (agent, session, branch), so the child ES becomes that
    /// branch, forked from the request's branch to carry the parent's KV lineage.
    ///
    /// A fork that cannot run in this process (e.g. no live parent session after
    /// a restart) degrades to a COLD child branch: the request messages are
    /// replayed, so correctness is preserved, and the degradation is traced
    /// instead of being claimed as a warm reuse. Non-continuation requests keep
    /// the client's branch unchanged.
    func continuationExecutionBranch(
        parsed: ResponsesParsedRequest,
        context: ConnectionContext
    ) async -> String {
        // Only a continuation that will SETTLE gets a child ES identity: that
        // identity is created by the settlement commit. An admission-only
        // continuation settles nothing, so inventing a branch for it would
        // strand KV/checkpoints under an id no ES row will ever name.
        guard parsed.continuationSettle, let binding = context.continuationBinding else {
            return parsed.logicalBranchId
        }
        let source = parsed.logicalBranchId
        guard source != binding.childESStateID else { return source }
        do {
            _ = try await forkBranchHandler(
                parsed.agentId,
                parsed.sessionId,
                source,
                binding.childESStateID
            )
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] continuation_branch_cold child=\(binding.childESStateID)"
                + " from=\(source) err=\(error.localizedDescription)")
        }
        RuntimeTraceLogger.shared.trace(
            "[PROTOCOL] continuation_branch child=\(binding.childESStateID) from=\(source)")
        return binding.childESStateID
    }

    /// Success payload merged into the completed response body.
    func settlementPayload(_ outcome: ContinuationSettlementOutcome) -> [String: Any] {
        [
            "settlement_id": outcome.settlementID,
            "identity_binding_published": outcome.identityBindingPublished,
            // Child ES identity: the settlement belongs to this state, and it is
            // the anchor a subsequent continuation must pass as
            // `previous_es_state_id`.
            "child_es_state_id": outcome.childESStateID,
            "accept_invalidated_dependency": outcome.acceptInvalidatedDependency,
            "risk_notices": outcome.riskNotices.map { notice -> [String: Any] in
                [
                    "code": notice.code,
                    "settlement_id": notice.settlementID,
                    "detail": notice.detail,
                ]
            }
        ]
    }

    /// Add the actual admission decision to a completed response. The risk
    /// notices come from the native IS gate; this is evidence of what the
    /// request accepted, not a client-provided annotation.
    func addContinuationAdmissionMetadata(
        to response: inout [String: Any],
        context: ConnectionContext
    ) {
        guard let binding = context.continuationBinding else { return }
        response["continuation_admission"] = [
            "outcome": binding.riskNotices.isEmpty ? "verified" : "accepted_with_risk",
            "parent_es_state_id": binding.parentESStateID,
            "parent_settlement_id": binding.parentSettlementID,
            "accept_invalidated_dependency": binding.acceptInvalidatedDependency,
            "risk_notices": binding.riskNotices.map { notice -> [String: Any] in
                [
                    "code": notice.code,
                    "settlement_id": notice.settlementID,
                    "detail": notice.detail,
                ]
            },
        ]
    }

    // MARK: - Responses information turn (ES demand → IS → settlement)

    static func lastUserText(_ messages: [JSONValue]) -> String? {
        messages.reversed().first {
            $0.object?["role"]?.string == "user"
        }?.object?["content"]?.messageText
    }

    /// The last user message that is a real demand. A client that appends its own
    /// compaction summary behind the in-flight question makes the tail message the
    /// summary; anchoring retrieval on it records the summary as this turn's
    /// question and drops the real one. Carriers come from the shape table, so a
    /// client whose tail is always the question reads exactly as before.
    static func lastGenuineUserText(_ messages: [JSONValue]) -> String? {
        guard let index = lastGenuineQuestionIndex(in: messages) else { return nil }
        return messages[index].object?["content"]?.messageText
    }

    /// A tool-continuation turn must not be short-circuited by an answer settled
    /// for the user message that led into it. `currentInputMessages` is in chat
    /// form, where a Responses `function_call_output` item arrives as `role:
    /// "tool"`; only the tail after the last user message counts, so a long
    /// session that used tools earlier still reuses ordinary repeats.
    static func isToolContinuation(_ parsed: ResponsesParsedRequest) -> Bool {
        let tailContinues: Bool
        if let ingress = parsed.ingress {
            // Tail check uses three-surface semantics (chat toolContinuation).
            tailContinues = ingress.conversation.tailHasToolResult
        } else {
            let items = parsed.currentInputMessages
            let lastUser = items.lastIndex { $0.object?["role"]?.string == "user" }
            let tail = lastUser.map { items[($0 + 1)...] } ?? items[...]
            tailContinues = tail.contains { $0.object?["role"]?.string == "tool" }
        }
        if tailContinues { return true }
        // Whether parent's last output is function_call is local to Responses, not IR.
        return (parsed.parent?.output ?? []).contains {
            ($0["type"] as? String) == "function_call"
        }
    }

    /// IS grouping key for a Responses conversation. An explicit session or a
    /// Codex thread is the client's declared conversation; without one the
    /// execution session is request-scoped (a new id every turn), so the key is
    /// derived from the opening messages instead. This never changes the
    /// execution session feeding the runtime.
    func responsesInformationScope(
        parsed: ResponsesParsedRequest,
        json: [String: Any],
        headers: [String: String]
    ) -> String {
        if let explicit = resolveExplicitSession(from: json, headers: headers) {
            return explicit
        }
        if let thread = resolveThreadId(from: json, headers: headers) {
            return "codex-thread:\(thread)"
        }
        return Self.informationScope(
            agentId: parsed.agentId, messages: parsed.canonicalMessages)
    }

    /// Settle a Responses turn into ES/IS. When the continuation path already
    /// committed the authoritative settlement for this turn, only the demand
    /// advancement is still missing: it is linked to that exact settlement row
    /// instead of creating a second one.
    ///
    /// `completion` is the engine's verdict for THIS turn. A turn that did not
    /// finish stays in the conversation but is never registered as a settled
    /// result, so an unfinished answer can never be consumed or reused later.
    func settleResponsesInformationTurn(
        _ turn: InformationTurn,
        assistantText: String,
        settlementID: String?,
        stateID: String?,
        completion: GenerationCompletion,
        producedToolCalls: Bool = false
    ) throws -> LiveDigestJob? {
        let text = assistantText.trimmingCharacters(in: .whitespacesAndNewlines)
        // The client's compaction round trip is not a conversation turn on this
        // wire either: simigo answers it from IS, so there is no generation to
        // settle and the answer must not become a ledger row (it would be the
        // "question" of the resumed turn and a digest of compaction noise).
        if HTTPServer.isClientCompactionRequest(turn.query) {
            do {
                _ = try turn.db.commitChatTurn(
                    sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                    assistantText: text, model: turn.modelID, createdAt: Date(),
                    eligibility: turn.eligibility, requestID: turn.requestID)
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[CHAT_COMMIT_REJECT] wire=responses reason=\"\(error)\" "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) committed=0")
                throw error
            }
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_SKIP] wire=responses reason=compaction_call "
                    + "session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "settlement_written=0 turn_index=0")
            return nil
        }
        guard !text.isEmpty else {
            // A leg that only asked for a tool answers the SAME question with a
            // tool request; the round's answer arrives in a later leg. It is not
            // a round: commit its rows so the pending turn does not terminalize
            // as `failed` and land a no-reply digest row, but never take a turn
            // number. Otherwise the tool leg lands `[DIGEST_NOREPLY]
            // digest=empty` and the round that actually answered can no longer
            // be anchored.
            guard producedToolCalls else { return nil }
            do {
                _ = try turn.db.commitChatTurn(
                    sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                    assistantText: "", model: turn.modelID, createdAt: Date(),
                    eligibility: turn.eligibility, requestID: turn.requestID)
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[CHAT_COMMIT_REJECT] wire=responses reason=\"\(error)\" "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) committed=0")
                throw error
            }
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_SKIP] wire=responses reason=tool_leg "
                    + "session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "settlement_written=0 turn_index=0")
            return nil
        }
        if turn.eligibility != .ordinary || !completion.isSettleable || producedToolCalls {
            do {
                _ = try turn.db.commitChatTurn(
                    sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                    assistantText: text, model: turn.modelID, createdAt: Date(),
                    eligibility: turn.eligibility, requestID: turn.requestID)
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[CHAT_COMMIT_REJECT] wire=responses reason=\"\(error)\" "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) committed=0")
                throw error
            }
            if turn.eligibility != .ordinary {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_SKIP] wire=responses reason=internal_operation "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0")
            } else if !completion.isSettleable {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_SKIP] wire=responses completion=\(completion.wireName) "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0")
            } else {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_SKIP] wire=responses reason=tool_calls "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0")
            }
            return nil
        }

        // The frozen snapshot may replay a demand whose retrieval bytes are the
        // same but whose basis moved (a client commit between turns). Settling
        // that older demand records the advancement under a demand id the next
        // exact repeat will never compute, so every repeat regenerates. Same
        // re-bind rule as the chat wire: only when the retrieval result is
        // byte-identical, and only onto a demand that can still be advanced.
        let (settleResolution, rebound) = try turn.loop.settlementResolution(
            rendered: turn.renderedResolution, candidate: turn.candidateResolution,
            sameRenderedBytes: turn.renderedBlockMatchesCandidate)
        if rebound {
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_REBIND] wire=responses session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "from=\(RuntimeTraceLogger.short(turn.renderedResolution.demandID)) "
                    + "to=\(RuntimeTraceLogger.short(settleResolution.demandID)) basis=resultSHA256")
        }

        if let settlementID {
            guard !settleResolution.demandID.isEmpty,
                !settleResolution.retrievalSettlementID.isEmpty,
                let linkedStateID = stateID ?? settleResolution.stateID,
                !linkedStateID.isEmpty else {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_SKIP] wire=responses reason=incomplete_continuation_identity "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0 chat_committed=0")
                throw ESISDatabase.DatabaseError.sql(
                    "Responses settlement: continuation identity is incomplete")
            }
            do {
                _ = try turn.db.commitChatTurnWithExistingSettlement(
                    .init(
                        sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                        assistantText: text, model: turn.modelID, createdAt: Date(),
                        eligibility: turn.eligibility, requestID: turn.requestID),
                    settlementID: settlementID, stateID: linkedStateID,
                    modelIdentity: turn.modelIdentity,
                    demandID: settleResolution.demandID,
                    retrievalSettlementID: settleResolution.retrievalSettlementID,
                    actions: ["responses.completion"], query: turn.query)
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_REJECT] wire=responses reason=\"\(error)\" "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0 chat_committed=0")
                throw error
            }
            if Self.digestPrefixSubstitutionEnabled {
                return scheduleLiveTurnDigest(turn: turn, answer: text)
            }
            return nil
        }

        do {
            let committed = try turn.loop.settleTurn(
                generatedText: text,
                resolution: settleResolution,
                stateID: "chat-\(UUID().uuidString.lowercased())",
                parentStateID: turn.parentStateID,
                position: turn.position,
                modelIdentity: turn.modelIdentity,
                identity: turn.identity,
                sessionID: turn.sessionID,
                clientIdentityID: turn.clientIdentityID,
                summaryQuery: turn.query,
                actions: ["responses.completion"],
                sourceIdentity: turn.sourceIdentity.isAbsent ? nil : turn.sourceIdentity,
                operationKey: turn.operationKey,
                chatTurn: .init(
                    sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                    assistantText: text, model: turn.modelID, createdAt: Date(),
                    eligibility: turn.eligibility, requestID: turn.requestID))
            if committed.reused {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_REUSE] wire=responses settlement=\(committed.settlementID) "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) reused=1 settlement_written=0")
            }
            if Self.digestPrefixSubstitutionEnabled {
                return scheduleLiveTurnDigest(turn: turn, answer: text)
            }
            return nil
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_REJECT] wire=responses reason=\"\(error)\" "
                    + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0 chat_committed=0")
            throw error
        }
    }

    // MARK: - Automatic IS answer reuse (zero model call)

    /// The wire block for a served answer that was READ from a settled result
    /// rather than generated. `model_calls: 0` describes this turn; the source
    /// settlement stays the only authoritative record of that text, so a reuse
    /// writes no settlement of its own.
    func answerReuseBlock(_ reuse: ReusableAnswer) -> [String: Any] {
        [
            "answer_reuse": true,
            "model_calls": 0,
            "settlement_id": reuse.settlementID,
            "demand_id": reuse.demandID,
            "source_state_id": reuse.sourceStateID,
        ]
    }

    /// A reused answer is protocol history for this conversation, so it is
    /// stored when the client asked for storage — a `previous_response_id`
    /// chain that continues from it would otherwise 400. The stored body keeps
    /// the `simigo` block, so the reuse is never presented as a generation.
    func storeReusedResponsesAnswer(
        _ reuse: ReusableAnswer,
        parsed: ResponsesParsedRequest,
        json: [String: Any],
        output: [[String: Any]],
        response: [String: Any]
    ) {
        guard shouldStoreResponse(json) else { return }
        storeResponse(
            responseId: parsed.responseId,
            agentId: parsed.agentId,
            sessionId: parsed.sessionId,
            logicalBranchId: parsed.logicalBranchId,
            preambleMessages: parsed.preambleMessages,
            historyMessages: appendParentHistory(
                parent: parsed.parent,
                currentHistory: appendResponsesAssistantOutput(
                    historyMessages: parsed.currentHistoryMessages,
                    content: reuse.text, calls: [])),
            output: output,
            response: response)
    }

    // MARK: - Responses / Non-Streaming

    func handleResponsesNonStreaming(
        _ json: [String: Any],
        headers: [String: String],
        context: ConnectionContext
    ) async {
        if let refusal = await resolveRequestedModel(json) {
            sendError(
                refusal, status: 404,
                on: context.connection, context: context)
            return
        }
        guard
            let parsed = parseResponsesParams(
                json,
                headers: headers
            )
        else {
            sendError(
                Self.responsesPayloadError(
                    in: json,
                    requestedModelID: requestedModelID(from: json),
                    primaryModelID: modelId),
                status: 400,
                on: context.connection,
                context: context
            )
            return
        }

        // A same-wire upstream answers the whole body itself; the client's own
        // request goes up and the provider's own body comes back byte for byte.
        if let route = passthroughProfileProvider?(
            parsed.config.requestedModelID ?? modelId) {
            guard route.profile.wire == .responses else {
                let endpoint: String =
                    route.profile.wire == .anthropic
                    ? "/v1/messages" : "/v1/chat/completions"
                sendError(
                    "Model \"\(parsed.config.requestedModelID ?? modelId)\" is "
                        + "served by an \(route.profile.wire.rawValue) upstream; "
                        + "use \(endpoint)",
                    status: 400,
                    on: context.connection,
                    context: context)
                return
            }
            await withTurn(
                json: json, headers: headers, parsed: parsed,
                endpoint: "responses", context: context
            ) { sink in
                await forwardWholeBody(
                    json: HTTPServer.carryingContract(json, wire: .responses),
                    route: route,
                    summarize: ResponsesPassthrough.summarizeResponsesBody,
                    style: .responses, context: context, sink: sink)
            }
            return
        }

        // C-scope managed continuation. Inert (no C-scope field) leaves this
        // path byte-identical; a refused request writes its typed terminal and
        // never generates, stores or settles anything.
        var managedPolicy: RecomputePolicy?
        var managedAnchor: String?
        switch managedContinuationPreflight(parsed: parsed, context: context) {
        case .refused:
            return
        case .inert:
            break
        case .managed(let policy, let anchor):
            managedPolicy = policy
            managedAnchor = anchor
        }

        var pendingInformationTurn: InformationTurn?
        var chatTurnTerminal: ESISDatabase.ChatTurnTerminal?
        defer {
            terminalizePendingInformationTurn(
                pendingInformationTurn, terminal: chatTurnTerminal, context: context)
        }
        var isSuccess = false
        var failureReason: String?
        defer {
            context.markGenerationFinished()
            context.finishLifecycle(
                success: isSuccess,
                failureReason: failureReason
            )
        }

        guard let admissionTicket = await acquireGenerationAdmission(
            for: context,
            endpoint: "responses",
            modelID: parsed.config.requestedModelID ?? modelId
        ) else {
            failureReason = "concurrency_rejected"
            return
        }
        defer {
            releaseGenerationAdmission(
                admissionTicket,
                endpoint: "responses")
        }

        guard context.markGenerationStarted() else {
            return
        }

        context.setIdentity(
            agentId: parsed.agentId,
            sessionId: parsed.sessionId,
            logicalBranchId: parsed.logicalBranchId,
            clientRequestId:
                resolveClientRequestId(
                    from: json,
                    headers: headers
                )
        )

        printExecutionIdentity(
            endpoint: "responses",
            context: context,
            stream: false
        )

        await context.registerLifecycle()

        // Explicit zero-call consumption opt-in. Absent leaves this path
        // byte-identical; a refusal returns with the typed terminal already
        // written and NOTHING generated.
        var consumptionNote: [String: Any]?
        if parsed.settlementConsumptionPresent {
            switch await settlementConsumptionStep(parsed: parsed, context: context) {
            case .refused:
                failureReason = "settlement_consumption_refused"
                return
            case .consumed(let receipt):
                sendSettlementConsumptionResponse(
                    receipt,
                    parsed: parsed,
                    json: json,
                    context: context
                )
                isSuccess = true
                return
            case .recompute(let reason):
                consumptionNote = [
                    "outcome": "recompute",
                    "reason": reason,
                ]
            }
        }

        // Keepalive for long silent non-streaming windows; all three non-streaming
        // handlers share it (mechanism and measurements in startNonStreamingKeepalive).
        let keepalive = startNonStreamingKeepalive(
            context: context
        )
        defer { keepalive.settle() }

        // The managed pipeline owns P1 → S → G → P2 for this request, including
        // the model call and the commit. It returns before the ordinary
        // generation path, which stays unreachable for C-scope requests.
        if let managedPolicy, let managedAnchor {
            switch await managedContinuationStep(
                parsed: parsed,
                policy: managedPolicy,
                anchor: managedAnchor,
                context: context
            ) {
            case .refused:
                failureReason = "managed_continuation_refused"
                return
            case .completed(let result):
                sendManagedContinuationResponse(
                    result,
                    policy: managedPolicy,
                    anchor: managedAnchor,
                    parsed: parsed,
                    json: json,
                    keepalive: keepalive,
                    context: context)
                isSuccess = true
                return
            }
        }

        let created =
            Int(Date().timeIntervalSince1970)

        let fullContent =
            Locked("")

        let toolCalls =
            Locked<[ParsedToolCall]>([])

        var warmDigestJob: LiveDigestJob?
        var modelCallAttempted = false
        do {
            try await context.transitionToQueued()

            guard
                !context.closed,
                !Task.isCancelled
            else {
                return
            }

            guard let continuationMessages = await continuationGate(
                parsed: parsed,
                context: context
            ) else {
                return
            }

            // ES demand before generation: the demand is resolved against the
            // settled IS (physical index + stored chat) and the verified
            // context fragment is prepended; the SAME turn object later
            // settles the produced result and advances that demand.
            let information = try Self.prepareInformationTurnDegrading(continuationMessages) {
                try prepareInformationTurn(
                    json: json,
                    headers: headers,
                    agentId: parsed.agentId,
                    messages: continuationMessages,
                    sessionID: responsesInformationScope(
                        parsed: parsed, json: json, headers: headers),
                    queryOverride: Self.lastGenuineUserText(parsed.currentInputMessages)
                        ?? Self.lastGenuineUserText(parsed.canonicalMessages),
                    clientIdentityID: context.clientIdentityID ?? ESISDatabase.ownerNamespace,
                    toolChoice: parsed.config.toolChoice, tools: parsed.tools,
                    toolContinuation: Self.isToolContinuation(parsed))
            }
            pendingInformationTurn = information.turn
            let turnMessages = information.messages

            // "Reuse if possible, don't call the model": an exact repeat of an answered
            // question in this scope is served from the settled result. Explicit
            // consumption is a different opt-in contract and always wins — a
            // requested recompute is never silently turned into a reuse.
            //
            // A settle request is a WRITE — fork, child state, and a payload
            // bound to its anchor — so it is never served from a read. A reuse
            // could only answer 200 while dropping the settlement, the fork and
            // the contract verdict the request asked for, and the client has no
            // way to see that the write never happened. The rule is the same one
            // the consumption exclusion already follows: reuse may serve only
            // what a reuse can actually deliver. (The streaming path refuses
            // settle outright before this gate, so this wire is where the two
            // could meet.)
            if consumptionNote == nil, !Self.isToolContinuation(parsed),
                !parsed.continuationSettle,
                let turn = information.turn, let reuse = try reusableAnswer(for: turn),
                recordReusedAnswer(reuse, turn: turn) {
                let output = buildResponsesOutput(content: reuse.text, calls: [])
                var response = makeResponseObject(
                    responseId: parsed.responseId,
                    created: created,
                    json: json,
                    output: output,
                    usage: nil,
                    completion: .complete)
                response["simigo"] = answerReuseBlock(reuse)
                addContinuationAdmissionMetadata(to: &response, context: context)
                storeReusedResponsesAnswer(
                    reuse, parsed: parsed, json: json,
                    output: output, response: response)
                sendJSON(
                    response, status: 200, on: context.connection, context: context)
                isSuccess = true
                return
            }

            // Budget reading after IS injection, before any model work. The
            // reading only annotates and never refuses, so no turn is blocked
            // on budget alone.
            await observeRequestBudget(
                messages: turnMessages,
                tools: parsed.tools,
                config: parsed.config,
                agentId: parsed.agentId,
                sessionId: parsed.sessionId,
                logicalBranchId: parsed.logicalBranchId,
                headers: headers,
                context: context
            )

            // A verified continuation executes under its child ES identity.
            let executionBranchID = await continuationExecutionBranch(
                parsed: parsed,
                context: context
            )

            modelCallAttempted = true
            let result = try await generateHandler(
                context.requestId,
                parsed.agentId,
                parsed.sessionId,
                executionBranchID,
                turnMessages,
                parsed.tools,
                parsed.config,

                { [weak self, weak context] text in
                    if let self, let context {
                        self.stopDetachedOrphanIfContended(context)
                    }

                    fullContent.mutate {
                        $0.append(text)
                    }
                },

                { call in
                    toolCalls.mutate {
                        $0.append(call)
                    }
                },

                // Response reasoning items are not part of this protocol
                // change; the channel is consumed nowhere here.
                { _ in }
            )

            keepalive.settle()

            guard !Task.isCancelled,
                  context.claimCompletedTurnSettlement() else {
                return
            }

            let content =
                fullContent.value

            // T-1: a turn that did not finish registers no settlement of any
            // kind — neither the requested continuation settlement nor the
            // Information-Space answer — so a half answer can never come back
            // later as a settled, reusable conclusion.
            let settlementOutcome: ContinuationSettlementOutcome?
            if !result.completion.isSettleable {
                settlementOutcome = nil
            } else {
                // Settlement runs over the actual generated text BEFORE the
                // completed response is assembled. A refusal here produces an
                // error terminal and no completed response, no partial settle.
                switch await settlementStep(
                    parsed: parsed,
                    generatedText: content,
                    context: context
                ) {
                case .notRequested:
                    settlementOutcome = nil
                case .refused:
                    return
                case .settled(let settled):
                    settlementOutcome = settled
                }
            }

            if let turn = information.turn {
                warmDigestJob = try settleResponsesInformationTurn(
                    turn,
                    assistantText: content,
                    settlementID: settlementOutcome?.settlementID,
                    stateID: settlementOutcome?.childESStateID,
                    completion: result.completion,
                    producedToolCalls: !toolCalls.value.isEmpty)
            }

            let calls =
                toolCalls.value

            let output =
                buildResponsesOutput(
                    content: content,
                    calls: calls,
                    toolAddresses: parsed.toolAddresses
                )

            var response =
                makeResponseObject(
                    responseId: parsed.responseId,
                    created: created,
                    json: json,
                    output: output,
                    usage: result.usage,
                    completion: result.completion
                )

            addContinuationAdmissionMetadata(to: &response, context: context)
            if let settlementOutcome {
                response["continuation_settlement"] = settlementPayload(settlementOutcome)
            }
            if let consumptionNote {
                // No reuse happened; the explicit recompute and its reason are
                // reported so a refusal can never be disguised as a hit.
                response["settlement_consumption"] = consumptionNote
            }

            let currentHistory =
                appendResponsesAssistantOutput(
                    historyMessages:
                        parsed.currentHistoryMessages,
                    content: content,
                    calls: calls
                )

            let finalHistory =
                appendParentHistory(
                    parent: parsed.parent,
                    currentHistory: currentHistory
                )

            if shouldStoreResponse(json) {
                storeResponse(
                    responseId: parsed.responseId,
                    agentId: parsed.agentId,
                    sessionId: parsed.sessionId,
                    logicalBranchId: parsed.logicalBranchId,
                    preambleMessages:
                        parsed.preambleMessages,
                    historyMessages:
                        finalHistory,
                    output: output,
                    response: response
                )
            }

            if keepalive.committed {
                sendDeferredJSONTerminal(
                    response,
                    context: context
                )
            } else {
                sendJSON(
                    response,
                    status: 200,
                    on: context.connection,
                    context: context
                )
            }

            isSuccess = true

            // Match Chat's settle-time warm digest: the ordinary answer is already
            // committed and delivered; summarize the in-memory turn before the
            // generation permit is released. The queued drain remains fail-open.
            if let job = warmDigestJob {
                await produceWarmDigest(job)
            }

        } catch is CancellationError {
            // Cancellation: if keepalive header is uncommitted, a connected client
            // must receive an HTTP terminal state; otherwise it waits forever.
            keepalive.settle()
            chatTurnTerminal = Self.chatTurnTerminalForCancellation(context)
            let terminal = context.cancellationFailureReason()
            failureReason = terminal
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "responses.non_streaming",
                terminal: terminal,
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else {
                return
            }

            sendNonStreamingError(
                "Generation cancelled",
                status: 503,
                on: context.connection,
                context: context,
                headCommitted: keepalive.committed
            )
        } catch NativeMLXValidationError.contextDemandExceeded(let demand, let budget) {
            // CONTEXT SAFETY: headers uncommitted (fast-fail path) returns HTTP 400.
            keepalive.settle()
            failureReason = "context_demand_exceeded: \(demand)>\(budget)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "responses.non_streaming",
                terminal: "context_demand_exceeded",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: ["demand_tokens": String(demand), "budget_tokens": String(budget)])
            guard !context.closed else {
                return
            }

            sendNonStreamingError(
                "context_length_exceeded: prompt content \(demand) tokens exceeds context budget \(budget); compact the conversation and retry",
                status: 400,
                on: context.connection,
                context: context,
                headCommitted: keepalive.committed
            )
        } catch let error as RuntError where error.toolChoiceFailureCode != nil {
            keepalive.settle()
            let code = error.toolChoiceFailureCode ?? "tool_choice_not_satisfied"
            failureReason = "\(code): \(error.localizedDescription)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "responses.non_streaming",
                terminal: code,
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else { return }
            sendNonStreamingError(
                error.localizedDescription,
                status: error.toolChoiceFailureStatus ?? 422,
                on: context.connection,
                context: context,
                headCommitted: keepalive.committed
            )
        } catch {
            keepalive.settle()
            failureReason = "model_execution_error: \(error.localizedDescription)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "responses.non_streaming",
                terminal: "model_execution_error",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else {
                return
            }

            let failure = Self.clientFacingFailure(error)
            sendNonStreamingError(
                failure.message,
                status: failure.status,
                on: context.connection,
                context: context,
                headCommitted: keepalive.committed
            )
        }
    }

    // MARK: - Responses / Streaming

    /// Same-wire relay. The client's own request goes upstream, the upstream's own
    /// events come back byte for byte, and the turn is settled from a read-only tap
    /// on those events. Nothing is decoded into another protocol and re-encoded.
    func handleResponsesPassthrough(
        _ json: [String: Any],
        route: PassthroughRoute,
        headers: [String: String],
        context: ConnectionContext
    ) async {
        guard let parsed = parseResponsesParams(json, headers: headers) else {
            sendError(
                Self.responsesPayloadError(
                    in: json,
                    requestedModelID: requestedModelID(from: json),
                    primaryModelID: modelId),
                status: 400,
                on: context.connection,
                context: context)
            return
        }

        await withTurn(
            json: json, headers: headers, parsed: parsed,
            endpoint: "responses", context: context
        ) { sink in
            var responseHeaders = corsHeaders()
            responseHeaders["Content-Type"] = "text/event-stream; charset=utf-8"
            responseHeaders["Cache-Control"] = "no-cache, no-store, must-revalidate"
            responseHeaders["X-Accel-Buffering"] = "no"
            responseHeaders["X-Request-Id"] = context.requestId
            guard sendResponse(
                status: 200,
                headers: responseHeaders,
                body: Data(),
                on: context.connection,
                context: context,
                close: false
            ) else { return .failed("stream_head_refused") }

            // The client's compaction request is answered from IS, not forwarded:
            // the client substitutes this text for its whole history, and the
            // settled digests already hold what the prompt was about to
            // summarise. Serving it locally removes the 14–46 s / 128–152K-token
            // summarisation call and installs the rebuild block at the same fork
            // the caller would otherwise have to replace prose in.
            if HTTPServer.compactAnswerEnabled,
                !parsed.sessionId.isEmpty,
                HTTPServer.isClientCompactionRequest(
                    Self.lastUserText(parsed.canonicalMessages) ?? ""),
                let turn = sink.turn,
                let block = compactionAnswerBlock(
                    db: turn.db, sessionID: parsed.sessionId,
                    messages: parsed.canonicalMessages)
            {
                emitCompactionAnswer(block, parsed: parsed, json: json, context: context)
                sink.settle(block, .complete, false)
                return TurnOutcome(success: true, reason: nil)
            }

            guard var request = try? Self.passthroughRequest(
                json: json, profile: route.profile, apiKey: route.apiKey)
            else {
                sendPassthroughFailure(context: context, message: "云端凭证不可用")
                closeStream(context)
                return .failed("credential_unavailable")
            }
            request.timeoutInterval = 3600

            do {
                let summary = try await ResponsesPassthrough.relay(
                    request: request,
                    forward: { chunk in _ = sink.emit(chunk) })
                sink.settle(
                    summary.text,
                    summary.finished && summary.incompleteReason == nil
                        ? .complete : .unconfirmed,
                    !summary.toolCalls.isEmpty)
                RuntimeTraceLogger.shared.trace(
                    "[PASSTHROUGH] wire=\(route.profile.wire.rawValue) "
                        + "finish=\(summary.finished ? 1 : 0) "
                        + "text=\(summary.text.count)B tools=\(summary.toolCalls.count) "
                        + "session=\(RuntimeTraceLogger.short(parsed.sessionId ?? "-"))")
                closeStream(context)
                return TurnOutcome(success: summary.finished, reason: nil)
            } catch {
                sendPassthroughFailure(context: context, message: "上游流中断：\(error)")
                closeStream(context)
                return .failed("passthrough_failed: \(error)")
            }
        }
    }

    /// Ends an SSE stream the way every other path does: a final empty send, then
    /// close the connection. Shared so a new adapter cannot invent its own ending.
    func closeStream(_ context: ConnectionContext) {
        context.connection.send(
            content: Data(), isComplete: true,
            completion: .contentProcessed { [weak self, weak context] error in
                guard let self, let context else { return }
                if error != nil {
                    self.terminateForClientGone(context)
                } else {
                    self.finish(context)
                    context.connection.cancel()
                }
            })
    }

    /// The request body is the client's own object, re-serialized only so the wire
    /// table can decide the path. Field-by-field rebuilding is what lost `custom`.
    /// `model` is the one field rewritten: the client names a SimiGo route, the
    /// upstream knows only its own name, so forwarding the route verbatim asked a
    /// provider for a model it never published.
    static func passthroughRequest(
        json: [String: Any],
        profile: CloudAPIProfile,
        apiKey: String
    ) throws -> URLRequest {
        var request = URLRequest(url: try profile.wireURL())
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        switch profile.wire {
        case .anthropic:
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .responses, .chat:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        var body = json
        body["model"] = profile.model
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// One failed-event frame, so a client waiting on the stream is not left silent.
    func sendPassthroughFailure(context: ConnectionContext, message: String) {
        guard !context.closed else { return }
        let event: [String: Any] = [
            "type": "response.failed",
            "response": ["status": "failed", "error": ["message": message]]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: event) else { return }
        var payload = Data("event:response.failed\ndata: ".utf8)
        payload.append(data)
        payload.append(contentsOf: "\n\n".utf8)
        context.connection.send(
            content: payload, isComplete: false,
            completion: .contentProcessed { _ in })
    }

    /// A complete Responses stream for text simigo composed itself: created,
    /// in_progress, the assistant message through `ResponsesStreamState`, then
    /// completed. It reuses the same state machine the ordinary streaming path
    /// uses, so the event order is the one the client already parses. The item
    /// is the part that matters: a client reads the assistant message from
    /// `output_item.done` and treats deltas as display only, so a stream
    /// carrying deltas alone would arrive as an empty answer.
    func emitCompactionAnswer(
        _ text: String, parsed: ResponsesParsedRequest, json: [String: Any],
        context: ConnectionContext
    ) {
        let created = Int(Date().timeIntervalSince1970)
        let state = ResponsesStreamState()
        let initial = makeInProgressResponse(
            responseId: parsed.responseId, created: created, json: json)
        var events: [[String: Any]] = [
            [
                "type": "response.created",
                "sequence_number": state.nextSequence(),
                "response": initial,
            ],
            [
                "type": "response.in_progress",
                "sequence_number": state.nextSequence(),
                "response": initial,
            ],
        ]
        events += state.appendAssistantText(text)
        events += state.closeAssistantMessage()
        var response = makeResponseObject(
            responseId: parsed.responseId, created: created, json: json,
            output: state.snapshotOutputItems(), usage: nil, completion: .complete)
        // A locally composed answer is not a model response; it must not enter
        // response history as one.
        response["store"] = false
        events.append([
            "type": "response.completed",
            "sequence_number": state.nextSequence(),
            "response": response,
        ])
        // The terminal frame must ride the same serial send queue as the events
        // before it. A separate close sent from the caller overtakes the queued
        // batch, and the client then reads a body that ended before
        // `response.completed` arrived — the compaction turn is retried for it.
        enqueueResponsesEvents(context: context, events: events, close: true)
        RuntimeTraceLogger.shared.trace(
            "[COMPACT_ANSWER] wire=responses sent=1 chars=\(text.count) model_calls=0")
    }

    func handleResponsesStreaming(
        _ json: [String: Any],
        headers: [String: String],
        context: ConnectionContext
    ) async {
        if let refusal = await resolveRequestedModel(json) {
            sendError(
                refusal, status: 404,
                on: context.connection, context: context)
            return
        }

        // A same-wire upstream receives the client's own request and returns its own
        // events. SimiGo writes those bytes through untouched and reads only what the
        // ledger needs, so no field can be lost by decoding it into another shape.
        // The resolved id, not the raw field: `cloud:` prefixed names and the
        // `local` alias reach the route table under their normalized form.
        if let requested = requestedModelID(from: json),
           let route = passthroughProfileProvider?(requested) {
            // The body speaks Responses; an Anthropic upstream cannot read it.
            // Refusing here is the difference between a wrong-body forward and a
            // 400 that names the right endpoint.
            guard route.profile.wire == .responses else {
                let endpoint: String =
                    route.profile.wire == .anthropic
                    ? "/v1/messages" : "/v1/chat/completions"
                sendError(
                    "Model \"\(requested)\" is served by an "
                        + "\(route.profile.wire.rawValue) upstream; use \(endpoint)",
                    status: 400,
                    on: context.connection,
                    context: context)
                return
            }
            await handleResponsesPassthrough(
                json,
                route: route,
                headers: headers,
                context: context)
            return
        }

        guard
            let parsed = parseResponsesParams(
                json,
                headers: headers
            )
        else {
            sendError(
                Self.responsesPayloadError(
                    in: json,
                    requestedModelID: requestedModelID(from: json),
                    primaryModelID: modelId),
                status: 400,
                on: context.connection,
                context: context
            )
            return
        }

        // 2. Use defer to ensure lifecycle completion (success or failure)
        var pendingInformationTurn: InformationTurn?
        var chatTurnTerminal: ESISDatabase.ChatTurnTerminal?
        defer {
            terminalizePendingInformationTurn(
                pendingInformationTurn, terminal: chatTurnTerminal, context: context)
        }
        var isSuccess = false
        var failureReason: String?
        defer {
            context.markGenerationFinished()
            context.finishLifecycle(
                success: isSuccess,
                failureReason: failureReason
            )
        }

        guard let admissionTicket = await acquireGenerationAdmission(
            for: context,
            endpoint: "responses",
            modelID: parsed.config.requestedModelID ?? modelId
        ) else {
            failureReason = "concurrency_rejected"
            return
        }
        defer {
            releaseGenerationAdmission(
                admissionTicket,
                endpoint: "responses")
        }

        guard context.markGenerationStarted() else {
            return
        }

        context.setIdentity(
            agentId: parsed.agentId,
            sessionId: parsed.sessionId,
            logicalBranchId: parsed.logicalBranchId,
            clientRequestId:
                resolveClientRequestId(
                    from: json,
                    headers: headers
                )
        )

        printExecutionIdentity(
            endpoint: "responses",
            context: context,
            stream: true
        )

        await context.registerLifecycle()

        // C-scope managed continuation is not available on the streaming path
        // in v1. Shape/policy refusals keep their precise terminal; a
        // well-formed C request is refused BEFORE the SSE 200 head, so a real
        // client never sees a 200 that carries a mid-stream refusal.
        switch managedContinuationPreflight(parsed: parsed, context: context) {
        case .refused:
            return
        case .inert:
            break
        case .managed:
            sendTerminal(
                ManagedContinuationFailure.unsupportedOnStream.terminal,
                context: context)
            return
        }

        // Contract fix A: `continuation_settle` is an unsupported combination on
        // the streaming Responses path. Reject it at the TRANSPORT level BEFORE
        // committing the SSE `200 text/event-stream` header, so a real client
        // observes HTTP 501 (never a 200 that carries a mid-stream 501). This
        // refuses before any generation and before any settlement authority runs.
        if parsed.continuationSettle {
            sendTerminal(.settlementUnsupportedOnStream, context: context)
            return
        }
        // Consumption is a zero-call, completed-response operation; the SSE
        // contract has no semantics for it. Refuse BEFORE the 200 stream head.
        if parsed.settlementConsumptionPresent {
            sendTerminal(.consumptionUnsupportedOnStream, context: context)
            return
        }

        // Every request, including an ES-anchored continuation, must finish
        // admission before the SSE 200 head is committed. Otherwise a rejected
        // anchor or unavailable admission engine can only be reported as a
        // second HTTP status line inside an already-started 200 stream.
        guard let hoistedContinuationMessages = await continuationGate(
            parsed: parsed,
            context: context
        ) else {
            return
        }

        // Ordinary requests also prepare IS context and the budget verdict
        // before the SSE head, so no byte is emitted ahead of the verdict.
        // ES-anchored continuations keep their budget-gate-inactive policy;
        // only their admission is hoisted.
        var hoistedInformation: (messages: [JSONValue], turn: InformationTurn?)?
        var hoistedReuse: ReusableAnswer?
        if !parsed.esStateIDPresent {
            let information: (messages: [JSONValue], turn: InformationTurn?)
            do {
                information = try Self.prepareInformationTurnDegrading(
                    hoistedContinuationMessages
                ) {
                    try prepareInformationTurn(
                        json: json,
                        headers: headers,
                        agentId: parsed.agentId,
                        messages: hoistedContinuationMessages,
                        sessionID: responsesInformationScope(
                            parsed: parsed, json: json, headers: headers),
                        queryOverride: Self.lastGenuineUserText(parsed.currentInputMessages)
                            ?? Self.lastGenuineUserText(parsed.canonicalMessages),
                        clientIdentityID: context.clientIdentityID ?? ESISDatabase.ownerNamespace,
                        toolChoice: parsed.config.toolChoice, tools: parsed.tools,
                        toolContinuation: Self.isToolContinuation(parsed))
                }
            } catch {
                // Same reason as TurnLifecycle's failure line: the NSError bridge
                // keeps only the case index, so log the payload-bearing spelling.
                failureReason = "information_preparation_error: "
                    + ((error as? ESISDatabase.DatabaseError)?.diagnostic
                        ?? error.localizedDescription)
                let failure = Self.clientFacingFailure(error)
                sendError(
                    failure.message,
                    status: failure.status,
                    on: context.connection,
                    context: context
                )
                return
            }
            hoistedInformation = (information.messages, information.turn)
            pendingInformationTurn = information.turn
            // A settled answer never reaches the model, so it is never refused
            // Within the prefill budget, reuse wins over invoking the model.
            do {
                if !Self.isToolContinuation(parsed), let turn = information.turn {
                    hoistedReuse = try reusableAnswer(for: turn)
                }
            } catch {
                // Lookup failure means no reusable answer: generate this turn as usual.
                RuntimeTraceLogger.shared.trace(
                    "[IS_DEGRADED] reason=reuse_lookup detail=\(String(describing: error))"
                        + " action=generate")
            }
            let reuseWouldServe = hoistedReuse != nil
            if !reuseWouldServe {
                await observeRequestBudget(
                    messages: information.messages,
                    tools: parsed.tools,
                    config: parsed.config,
                    agentId: parsed.agentId,
                    sessionId: parsed.sessionId,
                    logicalBranchId: parsed.logicalBranchId,
                    headers: headers,
                    context: context
                )
            }
        } else {
            noteBudgetGateInactive(reason: "es_anchored_stream", context: context)
        }

        let created =
            Int(Date().timeIntervalSince1970)

        let streamState =
            ResponsesStreamState(
                toolAddresses: parsed.toolAddresses,
                freeformNames: parsed.freeformToolNames)

        let toolCalls =
            Locked<[ParsedToolCall]>([])

        var responseHeaders =
            corsHeaders()

        responseHeaders["Content-Type"] =
            "text/event-stream; charset=utf-8"

        responseHeaders["Cache-Control"] =
            "no-cache, no-store, must-revalidate"

        responseHeaders["X-Accel-Buffering"] =
            "no"

        responseHeaders["X-Request-Id"] =
            context.requestId

        if let clientRequestId =
            context.clientRequestId {
            responseHeaders["X-Client-Request-Id"] =
                clientRequestId
        }

        guard sendResponse(
            status: 200,
            headers: responseHeaders,
            body: Data(),
            on: context.connection,
            context: context,
            close: false
        ) else {
            return
        }

        // Keeps the cold-prefill silent window alive; canceled when the handler closes.
        // makeEvent re-emits response.in_progress during silence: a real protocol event
        // with monotonic sequence and request snapshot; watchdog counts event silence.
        let progressResponseData = try? JSONSerialization.data(
            withJSONObject: makeInProgressResponse(
                responseId: parsed.responseId,
                created: created,
                json: json
            )
        )
        let heartbeat = startSSEHeartbeat(for: context, makeEvent: {
            guard
                let responseData = progressResponseData,
                !responseData.isEmpty
            else {
                return nil
            }
            let event =
                "{\"type\":\"response.in_progress\",\"sequence_number\":"
                + String(streamState.nextSequence())
                + ",\"response\":"
                + String(decoding: responseData, as: UTF8.self)
                + "}"
            return Data("data: ".utf8) + Data(event.utf8) + Data("\n\n".utf8)
        })
        defer { heartbeat.cancel() }

        let initialResponse =
            makeInProgressResponse(
                responseId: parsed.responseId,
                created: created,
                json: json
            )

        let createdEvent: [String: Any] = [
            "type": "response.created",
            "sequence_number":
                streamState.nextSequence(),
            "response": initialResponse
        ]

        let progressEvent: [String: Any] = [
            "type": "response.in_progress",
            "sequence_number":
                streamState.nextSequence(),
            "response": initialResponse
        ]

        enqueueResponsesEvents(
            context: context,
            events: [
                createdEvent,
                progressEvent
            ],
            close: false
        )

        var warmDigestJob: LiveDigestJob?
        var modelCallAttempted = false
        do {
            try await context.transitionToQueued()

            guard
                !context.closed,
                !Task.isCancelled
            else {
                return
            }

            // Admission was completed before the SSE 200 head above.
            let continuationMessages = hoistedContinuationMessages

            // Streaming cannot hold a completed response back until settlement
            // is known: an explicit settle request on the stream path fails
            // closed BEFORE generation instead of producing unsettled output.
            if parsed.continuationSettle {
                sendTerminal(.settlementUnsupportedOnStream, context: context)
                return
            }

            // ES demand before generation (see the non-streaming path). The
            // ordinary path already prepared it above, before the SSE head.
            let information: (messages: [JSONValue], turn: InformationTurn?)
            if let hoistedInformation {
                information = hoistedInformation
            } else {
                information = try Self.prepareInformationTurnDegrading(continuationMessages) {
                    try prepareInformationTurn(
                        json: json,
                        headers: headers,
                        agentId: parsed.agentId,
                        messages: continuationMessages,
                        sessionID: responsesInformationScope(
                            parsed: parsed, json: json, headers: headers),
                        queryOverride: Self.lastGenuineUserText(parsed.currentInputMessages)
                            ?? Self.lastGenuineUserText(parsed.canonicalMessages),
                        clientIdentityID: context.clientIdentityID ?? ESISDatabase.ownerNamespace,
                        toolChoice: parsed.config.toolChoice, tools: parsed.tools,
                        toolContinuation: Self.isToolContinuation(parsed))
                }
            }
            pendingInformationTurn = information.turn
            let turnMessages = information.messages

            // Most Agents stream by default, so the zero-call reuse has to exist
            // on this wire too: the client receives the same event sequence a
            // generated turn produces, carrying the settled text and a `simigo`
            // block that names the source settlement (see the non-streaming path
            // for the gate's contract).
            let reuseCandidate: ReusableAnswer?
            if hoistedInformation != nil {
                reuseCandidate = hoistedReuse
            } else if !Self.isToolContinuation(parsed), let turn = information.turn {
                reuseCandidate = try reusableAnswer(for: turn)
            } else {
                reuseCandidate = nil
            }
            if let turn = information.turn,
                let reuse = reuseCandidate,
                recordReusedAnswer(reuse, turn: turn) {
                var events = streamState.appendAssistantText(reuse.text)
                events.append(contentsOf: streamState.closeAssistantMessage())
                let output = streamState.snapshotOutputItems()
                var response = makeResponseObject(
                    responseId: parsed.responseId,
                    created: created,
                    json: json,
                    output: output,
                    usage: nil,
                    completion: .complete)
                response["simigo"] = answerReuseBlock(reuse)
                addContinuationAdmissionMetadata(to: &response, context: context)
                storeReusedResponsesAnswer(
                    reuse, parsed: parsed, json: json,
                    output: output, response: response)
                events.append([
                    "type": "response.completed",
                    "sequence_number": streamState.nextSequence(),
                    "response": response
                ])
                enqueueResponsesEvents(
                    context: context,
                    events: events,
                    close: true
                )
                isSuccess = true
                return
            }

            // A verified continuation executes under its child ES identity.
            let executionBranchID = await continuationExecutionBranch(
                parsed: parsed,
                context: context
            )

            modelCallAttempted = true
            let result = try await generateHandler(
                context.requestId,
                parsed.agentId,
                parsed.sessionId,
                executionBranchID,
                turnMessages,
                parsed.tools,
                parsed.config,

                { [weak self, weak context] text in
                    if let self, let context {
                        self.stopDetachedOrphanIfContended(context)
                    }

                    guard
                        let self,
                        let context,
                        !text.isEmpty
                    else {
                        return
                    }

                    // Accumulate the full answer for settlement even after the
                    // peer closed; only the outbound events stay blocked.
                    let events =
                        streamState
                            .appendAssistantText(text)

                    guard !context.closed else { return }

                    self.enqueueResponsesEvents(
                        context: context,
                        events: events,
                        close: false
                    )
                },
                { [weak self, weak context] call in
                    guard let self, let context else {
                        return
                    }

                    toolCalls.mutate {
                        $0.append(call)
                    }

                    let events =
                        streamState
                            .appendToolCall(call)

                    guard !context.closed else { return }

                    self.enqueueResponsesEvents(
                        context: context,
                        events: events,
                        close: false
                    )
                },

                { _ in }
            )

            guard !Task.isCancelled,
                  context.claimCompletedTurnSettlement() else {
                let refusal = Task.isCancelled
                    ? "task_cancelled" : context.settlementClaimRefusal()
                let scope = RuntimeTraceLogger.short(information.turn?.sessionID ?? "-")
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_ABORT] wire=responses reason=\(refusal) "
                        + "turn=\(information.turn != nil) session=\(scope)")
                return
            }

            // Close the message (output_item.done + content filled) before snapshot —
            // else response.completed output carries stale in_progress/content=[] state.
            var completionEvents =
                streamState.closeAssistantMessage()

            let finalOutput =
                streamState.snapshotOutputItems()

            let finalContent =
                extractAssistantText(from: finalOutput)

            if let turn = information.turn {
                warmDigestJob = try settleResponsesInformationTurn(
                    turn,
                    assistantText: finalContent,
                    settlementID: nil,
                    stateID: nil,
                    completion: result.completion,
                    producedToolCalls: !toolCalls.value.isEmpty)
            } else {
                let scope = RuntimeTraceLogger.short(
                    responsesInformationScope(parsed: parsed, json: json, headers: headers))
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_ABORT] wire=responses reason=no_information_turn "
                        + "content=\(finalContent.count)B session=\(scope)")
            }

            let finalCalls =
                toolCalls.value

            let currentHistory =
                appendResponsesAssistantOutput(
                    historyMessages:
                        parsed.currentHistoryMessages,
                    content: finalContent,
                    calls: finalCalls
                )

            let finalHistory =
                appendParentHistory(
                    parent: parsed.parent,
                    currentHistory: currentHistory
                )

            var completedResponse = makeResponseObject(
                responseId: parsed.responseId,
                created: created,
                json: json,
                output: finalOutput,
                usage: result.usage,
                completion: result.completion
            )
            addContinuationAdmissionMetadata(to: &completedResponse, context: context)

            if shouldStoreResponse(json) {
                storeResponse(
                    responseId: parsed.responseId,
                    agentId: parsed.agentId,
                    sessionId: parsed.sessionId,
                    logicalBranchId: parsed.logicalBranchId,
                    preambleMessages:
                        parsed.preambleMessages,
                    historyMessages:
                        finalHistory,
                    output: finalOutput,
                    response: completedResponse
                )
            }

            // Lifecycle success is a post-persistence fact. A failed ES/IS or
            // chat commit must continue through the failure path.
            isSuccess = true

            // An unfinished turn ends the event chain with the incomplete
            // terminal, so a stream client cannot read it as a finished answer.
            completionEvents.append([
                "type": result.completion == .complete
                    ? "response.completed" : "response.incomplete",
                "sequence_number":
                    streamState.nextSequence(),
                "response": completedResponse
            ])

            enqueueResponsesEvents(
                context: context,
                events: completionEvents,
                close: true
            )

            // response.completed is enqueued before warm work; the network send
            // queue remains independent while the digest lane runs.
            if let job = warmDigestJob {
                await produceWarmDigest(job)
            }

        } catch is CancellationError {
            // Cancellation contract:
            // client disconnected (closed) → stay silent; client still connected →
            // must deliver a terminal event and close the stream,
            // otherwise the client waits forever for this response.
            chatTurnTerminal = Self.chatTurnTerminalForCancellation(context)
            let terminal = context.cancellationFailureReason()
            failureReason = terminal
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "responses.stream",
                terminal: terminal,
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else {
                return
            }

            let cancelledResponse: [String: Any] = [
                "id": parsed.responseId,
                "object": "response",
                "status": "failed",
                "error": [
                    "message":
                        "Generation cancelled",
                    "type":
                        "cancelled"
                ]
            ]

            let event: [String: Any] = [
                "type": "response.failed",
                "sequence_number":
                    streamState.nextSequence(),
                "response": cancelledResponse
            ]

            enqueueResponsesEvents(
                context: context,
                events: [event],
                close: true
            )
        } catch NativeMLXValidationError.contextDemandExceeded(let demand, let budget) {
            // CONTEXT SAFETY: SSE headers are sent; end with a recognizable error type
            // so clients (Codex etc.) compress context and retry, not wait forever.
            failureReason = "context_demand_exceeded: \(demand)>\(budget)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "responses.stream",
                terminal: "context_demand_exceeded",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: ["demand_tokens": String(demand), "budget_tokens": String(budget)])
            guard !context.closed else {
                return
            }

            let failedResponse: [String: Any] = [
                "id": parsed.responseId,
                "object": "response",
                "status": "failed",
                "error": [
                    "message":
                        "context_length_exceeded: prompt content \(demand) tokens exceeds context budget \(budget); compact the conversation and retry",
                    "type":
                        "context_length_exceeded"
                ]
            ]

            let event: [String: Any] = [
                "type": "response.failed",
                "sequence_number":
                    streamState.nextSequence(),
                "response": failedResponse
            ]

            enqueueResponsesEvents(
                context: context,
                events: [event],
                close: true
            )
        } catch let error as RuntError where error.toolChoiceFailureCode != nil {
            let code = error.toolChoiceFailureCode ?? "tool_choice_not_satisfied"
            failureReason = "\(code): \(error.localizedDescription)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "responses.stream",
                terminal: code,
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else { return }
            let failedResponse: [String: Any] = [
                "id": parsed.responseId,
                "object": "response",
                "status": "failed",
                "error": ["message": error.localizedDescription, "type": code]
            ]
            let event: [String: Any] = [
                "type": "response.failed",
                "sequence_number": streamState.nextSequence(),
                "response": failedResponse
            ]
            enqueueResponsesEvents(context: context, events: [event], close: true)
        } catch {
            failureReason = "model_execution_error: \(error.localizedDescription)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "responses.stream",
                terminal: "model_execution_error",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else {
                return
            }

            let failure = Self.clientFacingFailure(error)
            let failedResponse: [String: Any] = [
                "id": parsed.responseId,
                "object": "response",
                "status": "failed",
                "error": [
                    "message": failure.message,
                    "type": failure.type
                ]
            ]

            let event: [String: Any] = [
                "type": "response.failed",
                "sequence_number":
                    streamState.nextSequence(),
                "response": failedResponse
            ]

            enqueueResponsesEvents(
                context: context,
                events: [event],
                close: true
            )
        }
    }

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
        "previous_es_state_id", "accept_invalidated_dependency", "continuation_settle",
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
        // (e.g. a desktop sends a bailian slug to provider=simigo and gets a 400).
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

    /// What is refused here is a *contradiction*, not a value SimiGo merely
    /// cannot honour. A tier, a summary request or an `include` list is
    /// advisory: the provider decides what to honour, and SimiGo records what
    /// it actually did. Refusing those rejects real clients — codex sends
    /// `effort: high`, `summary: auto` and `include: reasoning.encrypted_content`
    /// on every turn, so each such rule is one more gate that makes a local
    /// model unusable.
    static func responsesAdvisoryFieldsSupported(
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
            // `include` lists response fields the provider should add. SimiGo
            // adds none of them, and every client must tolerate their absence;
            // refusing the turn over a field SimiGo does nothing with rejects
            // clients that always send `reasoning.encrypted_content`.
            if !list.isEmpty {
                RuntimeTraceLogger.shared.trace(
                    "[PROTOCOL] responses_include ignored=\(list) "
                        + "route=\(requestedModelID)")
            }
        }
        // Cache keys are advisory; SimiGo's identity-bound prefix keys stay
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
              Self.responsesAdvisoryFieldsSupported(
                in: json, requestedModelID: selectedModelID, primaryModelID: modelId),
              !requestUsesLocalSnapshotFeatures(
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
            conversation = try ResponsesIngressAdapter().adapt(
                input: rawInput.map { JSONValue.any($0) } ?? .null,
                instructions: json["instructions"] as? String,
                tools: (json["tools"] as? [Any]).map { $0.map { JSONValue.any($0) } })
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] responses_ir_rejected error=\(error) route=\(selectedModelID)")
            return nil
        }
        IngressIRTrace.emit("responses", .success(conversation))
        let currentInputMessages = conversation.renderResponsesChatMessages()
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
                config.disableThinking = true
                Self.traceResponsesReasoning(
                    requested: effort,
                    applied: "disableThinking=true",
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
                "[SimiGo Protocol] " +
                "[RESPONSES] identity resolution failed"
            )

            return nil
        }

        let ingress = IngressNormalization(surface: .responses, conversation: conversation)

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
            "[SimiGo Protocol] " +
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
        let riskAcceptanceFlagPresent = json.keys.contains("accept_invalidated_dependency")
        let riskAcceptanceNumber = json["accept_invalidated_dependency"] as? NSNumber
        let riskAcceptanceIsBoolean = riskAcceptanceNumber.map {
            CFGetTypeID($0) == CFBooleanGetTypeID()
        } ?? false
        let acceptInvalidatedDependency = riskAcceptanceIsBoolean
            ? (riskAcceptanceNumber?.boolValue ?? false) : false
        let settleFlagPresent = json.keys.contains("continuation_settle")
        let settleFlagNumber = json["continuation_settle"] as? NSNumber
        let settleFlagIsBoolean = settleFlagNumber.map {
            CFGetTypeID($0) == CFBooleanGetTypeID()
        } ?? false
        let esSettleRequested = settleFlagIsBoolean
            ? (json["continuation_settle"] as? Bool ?? false) : false
        let managedFields = ManagedContinuationFields.parse(json)
        let riskAcceptanceScopeInvalid = acceptInvalidatedDependency
            && (!esAnchorPresent || json.keys.contains("settlement_consumption")
                || managedFields.policyPresent || managedFields.hasCScopeFields)
        let requestShapeError: ContinuationTerminal?
        if settleFlagPresent && !settleFlagIsBoolean {
            requestShapeError = .invalidContinuationSettle
        } else if riskAcceptanceFlagPresent && !riskAcceptanceIsBoolean {
            requestShapeError = .invalidRiskAcceptance
        } else if riskAcceptanceScopeInvalid {
            requestShapeError = esAnchorPresent
                ? .invalidRiskAcceptance : .riskAcceptanceWithoutAnchor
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
            acceptInvalidatedDependency: acceptInvalidatedDependency,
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
    /// authorize a settlement: strict-decodable `simigo.result-contract/v1`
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

    // MARK: - Responses Identity

    func resolveResponsesIdentity(
        from json: [String: Any],
        headers: [String: String],
        responseId: String
    ) -> ResponsesIdentity? {

        let explicitAgent =
            resolveExplicitAgentId(
                from: json,
                headers: headers
            )

        // 1. Explicit parent response chain.
        //
        // Responses parent linkage is explicit,
        // so inherit parent.sessionId here.
        if let previousId =
            normalizeIdentifier(
                json["previous_response_id"] as? String
            ) {

            guard
                let parent =
                    responsesStore.get(previousId)
            else {
                print(
                    "[SimiGo Protocol] " +
                    "[RESPONSES] unknown previous_response_id=" +
                    "\(previousId)"
                )

                return nil
            }

            if let requestAgent = explicitAgent,
               let parentAgent = parent.agentId,
               requestAgent != parentAgent {

                print(
                    "[SimiGo Protocol] " +
                    "[RESPONSES] agent mismatch " +
                    "previous=\(previousId) " +
                    "parent=\(parentAgent) " +
                    "request=\(requestAgent)"
                )

                return nil
            }

            if let explicitSession =
                resolveExplicitSession(
                    from: json,
                    headers: headers
                ) {

                let normalizedExplicit =
                    normalizedSessionTopology(
                        explicitSession
                    ).sessionId

                if normalizedExplicit != parent.sessionId {
                    print(
                        "[SimiGo Protocol] " +
                        "[RESPONSES] session mismatch " +
                        "previous=\(previousId) " +
                        "parent=\(parent.sessionId) " +
                        "request=\(normalizedExplicit)"
                    )

                    return nil
                }
            }

            if let explicitBranch =
                resolveExplicitBranch(
                    from: json,
                    headers: headers
                ),
               explicitBranch != parent.logicalBranchId {

                print(
                    "[SimiGo Protocol] " +
                    "[RESPONSES] branch mismatch " +
                    "previous=\(previousId) " +
                    "parent=\(parent.logicalBranchId) " +
                    "request=\(explicitBranch)"
                )

                return nil
            }

            return ResponsesIdentity(
                agentId:
                    parent.agentId ?? explicitAgent,
                sessionId:
                    parent.sessionId,
                logicalBranchId:
                    parent.logicalBranchId,
                source:
                    "previous_response_id",
                parentResponseId:
                    parent.responseId
            )
        }

        // 2. Explicit client session.
        //
        // No canonical merge; normalize only.
        if let explicitSession =
            resolveExplicitSession(
                from: json,
                headers: headers
            ) {

            let topology =
                normalizedSessionTopology(
                    explicitSession
                )

            return ResponsesIdentity(
                agentId: explicitAgent,
                sessionId: topology.sessionId,
                logicalBranchId:
                    resolveExplicitBranch(
                        from: json,
                        headers: headers
                    )
                    ?? topology.branchId
                    ?? "main",
                source:
                    topology.branchId == nil
                    ? "explicit_session"
                    : "explicit_session_topology",
                parentResponseId: nil
            )
        }

        // 3. Codex thread identity.
        if let threadId =
            resolveThreadId(
                from: json,
                headers: headers
            ) {

            return ResponsesIdentity(
                agentId: explicitAgent,
                sessionId:
                    "codex-thread:\(threadId)",
                logicalBranchId:
                    resolveExplicitBranch(
                        from: json,
                        headers: headers
                    )
                    ?? "main",
                source: "codex.thread_id",
                parentResponseId: nil
            )
        }

        // 4. No explicit session:
        //
        // Do not derive from user or messages.
        // This request uses an independent execution session.
        //
        // To continue the chain later, Responses must explicitly restore the parent via
        // previous_response_id.
        let requestSessionId =
            makeRequestScopedSessionId(
                requestNamespace: "responses"
            )

        return ResponsesIdentity(
            agentId: explicitAgent,
            sessionId: requestSessionId,
            logicalBranchId:
                resolveExplicitBranch(
                    from: json,
                    headers: headers
                )
                ?? "main",
            source:
                "generated_request_session",
            parentResponseId: nil
        )
    }

    func resolveThreadId(
        from json: [String: Any],
        headers: [String: String]
    ) -> String? {

        if let value =
            normalizeIdentifier(
                json["thread_id"] as? String
            ) {
            return value
        }

        if let value =
            normalizeIdentifier(
                json["threadId"] as? String
            ) {
            return value
        }

        if let metadata =
            json["client_metadata"] as? [String: Any],
           let value =
            normalizeIdentifier(
                metadata["thread_id"] as? String
            ) {
            return value
        }

        if let metadata =
            json["metadata"] as? [String: Any],
           let value =
            normalizeIdentifier(
                metadata["thread_id"] as? String
            ) {
            return value
        }

        if let raw =
            normalizedHeaderValue(
                headers["x-codex-turn-metadata"]
            ),
           let data =
            raw.data(using: .utf8),
           let object =
            try? JSONSerialization.jsonObject(
                with: data
            ) as? [String: Any],
           let value =
            normalizeIdentifier(
                object["thread_id"] as? String
            ) {
            return value
        }

        for key in [
            "thread-id",
            "x-codex-thread-id",
            "x-thread-id"
        ] {
            if let value =
                normalizeIdentifier(
                    headers[key]
                ) {
                return value
            }
        }

        return nil
    }

    func resolveExplicitSession(
        from json: [String: Any],
        headers: [String: String]
    ) -> String? {

        if let value =
            normalizeIdentifier(
                json["session_id"] as? String
            ) {
            return value
        }

        if let value =
            normalizeIdentifier(
                json["conversation_id"] as? String
            ) {
            return value
        }

        if let value =
            normalizedHeaderValue(
                headers["x-simigo-session"]
            ) {
            return value
        }

        if let value =
            normalizedHeaderValue(
                headers["x-session-id"]
            ) {
            return value
        }

        if let value =
            normalizedHeaderValue(
                headers["session-id"]
            ) {
            return value
        }

        if let metadata =
            json["client_metadata"] as? [String: Any],
           let value =
            normalizeIdentifier(
                metadata["session_id"] as? String
            ) {
            return value
        }

        if let metadata =
            json["metadata"] as? [String: Any],
           let value =
            normalizeIdentifier(
                metadata["session_id"] as? String
            ) {
            return value
        }

        return nil
    }

    func resolveExplicitBranch(
        from json: [String: Any],
        headers: [String: String]
    ) -> String? {

        if let value =
            normalizeIdentifier(
                json["logical_branch_id"] as? String
            ) {
            return value
        }

        if let value =
            normalizeIdentifier(
                json["branch_id"] as? String
            ) {
            return value
        }

        if let value =
            normalizedHeaderValue(
                headers["x-logical-branch-id"]
            ) {
            return value
        }

        if let value =
            normalizedHeaderValue(
                headers["x-branch-id"]
            ) {
            return value
        }

        return nil
    }

    func normalizedSessionTopology(
        _ raw: String
    ) -> (
        sessionId: String,
        branchId: String?
    ) {

        let normalized =
            normalizeIdentifier(raw) ?? raw

        if normalized.contains("/") {
            let parts =
                normalized.split(
                    separator: "/",
                    maxSplits: 1,
                    omittingEmptySubsequences: true
                )

            if parts.count == 2,
               !parts[0].isEmpty,
               !parts[1].isEmpty {

                return (String(parts[0]), String(parts[1]))
            }
        }

        return (
            normalized,
            nil
        )
    }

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
            "[SimiGo Protocol] " +
            "[STORE] " +
            "response=\(responseId) " +
            "agent=\(agentId ?? "default") " +
            "session=\(sessionId) " +
            "branch=\(logicalBranchId) " +
            "history=\(historyMessages.count)"
        )
    }

    // MARK: - Responses Helpers

    private static func stringifyResponsesContent(
        _ content: Any?
    ) -> String? {

        guard let content else {
            return ""
        }

        if let string =
            content as? String {
            return string
        }

        if let parts =
            content as? [Any] {

            var text: [String] = []
            for item in parts {
                guard
                    let part =
                        item as? [String: Any]
                else {
                    return nil
                }

                let type: String?
                if part.keys.contains("type") {
                    guard let value = part["type"] as? String else {
                        return nil
                    }
                    type = value
                } else {
                    type = nil
                }

                guard
                    type == nil ||
                    type == "input_text" ||
                    type == "output_text" ||
                    type == "text"
                else {
                    return nil
                }

                guard let value = part["text"] as? String else {
                    return nil
                }
                text.append(value)
            }

            return text.joined()
        }

        if let dict =
            content as? [String: Any] {

            let type: String?
            if dict.keys.contains("type") {
                guard let value = dict["type"] as? String else {
                    return nil
                }
                type = value
            } else {
                type = nil
            }
            guard
                type == nil ||
                type == "input_text" ||
                type == "output_text" ||
                type == "text"
            else {
                return nil
            }
            guard let value = dict["text"] as? String else {
                return nil
            }
            return value
        }

        return nil
    }

    private static func stringifyResponsesOutput(
        _ output: Any?
    ) -> String {

        if let string =
            output as? String {
            return string
        }

        if let dict =
            output as? [String: Any] {

            if let text = stringifyResponsesContent(
                    dict
                ), !text.isEmpty {
                return text
            }

            if let data =
                try? JSONSerialization.data(
                    withJSONObject: dict
                ),
               let encoded =
                String(
                    data: data,
                    encoding: .utf8
                ) {
                return encoded
            }
        }

        if let parts =
            output as? [[String: Any]] {

            if let text = stringifyResponsesContent(
                    parts
                ), !text.isEmpty {
                return text
            }

            if let data =
                try? JSONSerialization.data(
                    withJSONObject: parts
                ),
               let encoded =
                String(
                    data: data,
                    encoding: .utf8
                ) {
                return encoded
            }
        }

        return String(
            describing:
                output ?? ""
        )
    }

    func buildResponsesOutput(
        content: String,
        calls: [ParsedToolCall],
        toolAddresses: [String: IRToolAddress] = [:]
    ) -> [[String: Any]] {

        var items:
            [[String: Any]] = []

        if !content.isEmpty {

            items.append([
                "id":
                    "msg-\(UUID().uuidString.lowercased())",
                "type": "message",
                "status": "completed",
                "role": "assistant",
                "content": [[
                    "type": "output_text",
                    "text": content,
                    "annotations": []
                ]]
            ])
        }

        for call in calls {

            var item: [String: Any] = [
                "id":
                    "fc-\(UUID().uuidString.lowercased())",
                "type": "function_call",
                "status": "completed",
                "call_id": call.id,
                "name": call.name,
                "arguments":
                    call.argumentsJSON
            ]
            if let address = toolAddresses[call.name] {
                item["name"] = address.name
                item["namespace"] = address.namespace
            }
            items.append(item)
        }

        return items
    }

    func makeInProgressResponse(
        responseId: String,
        created: Int,
        json: [String: Any]
    ) -> [String: Any] {

        [
            "id": responseId,
            "object": "response",
            "created_at": created,
            "status": "in_progress",
            "model": requestedModelID(from: json) ?? modelId,
            "output": [],
            "error": NSNull(),
            "incomplete_details": NSNull(),
            "instructions":
                json["instructions"] ?? NSNull(),
            "metadata":
                json["metadata"] ?? [:]
        ]
    }

    /// Build the Responses body for a finished turn. `completion` is the
    /// engine's own termination verdict and decides the reported status: a
    /// turn that did not finish is `incomplete` with its reason, never
    /// `completed`. Text that was READ from a settlement (answer reuse,
    /// consumption, managed replay) carries `.complete` because the gate that
    /// served it only ever admits settled, complete conclusions.
    func makeResponseObject(
        responseId: String,
        created: Int,
        json: [String: Any],
        output: [[String: Any]],
        usage: GenerationUsageReport? = nil,
        completion: GenerationCompletion
    ) -> [String: Any] {
        // usage comes from the real token ledger passed through GenerateCompletionInfo;
        // no report falls back to all zeros for backward compatibility.
        let usagePayload: [String: Any] = [
            "input_tokens": usage?.inputTokens ?? 0,
            "input_tokens_details": [
                "cached_tokens": usage?.cachedPromptTokens ?? 0
            ],
            "output_tokens": usage?.outputTokens ?? 0,
            "output_tokens_details": [
                "reasoning_tokens": 0
            ],
            "total_tokens": usage.map { $0.totalTokens } ?? 0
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
            "instructions":
                json["instructions"] ?? NSNull(),
            "model": requestedModelID(from: json) ?? modelId,
            "output": output,
            "parallel_tool_calls":
                json["parallel_tool_calls"] ?? true,
            "previous_response_id":
                json["previous_response_id"] ?? NSNull(),
            "store":
                json["store"] ?? true,
            "temperature":
                json["temperature"] ?? 1,
            "text": [
                "format": [
                    "type": "text"
                ]
            ],
            "tool_choice":
                json["tool_choice"] ?? "auto",
            "tools":
                json["tools"] ?? [],
            "top_p":
                json["top_p"] ?? 1,
            "truncation":
                json["truncation"] ?? "disabled",
            "usage": usagePayload,
            "user":
                json["user"] ?? NSNull(),
            "metadata":
                json["metadata"] ?? [:]
        ]
    }

    func extractAssistantText(
        from outputItems: [[String: Any]]
    ) -> String {

        outputItems.compactMap {
            item -> String? in

            guard
                (item["type"] as? String)
                == "message"
            else {
                return nil
            }

            guard
                let content =
                    item["content"]
                    as? [[String: Any]]
            else {
                return nil
            }

            return content
                .compactMap {
                    $0["text"] as? String
                }
                .joined()

        }.joined()
    }

    func enqueueResponsesEvents(
        context: ConnectionContext,
        events: [[String: Any]],
        close: Bool
    ) {

        guard !events.isEmpty else {

            if close {
                terminate(
                    context,
                    cancelGeneration: false
                )
            }

            return
        }

        context.sendQueue.async {
            [weak self, weak context] in

            guard
                let self,
                let context,
                !context.closed
            else {
                return
            }

            context.touchOutboundActivity()

            for (index, event)
                in events.enumerated() {

                guard
                    let data =
                        try? JSONSerialization.data(
                            withJSONObject:
                                event
                        )
                else {
                    continue
                }

                var payload =
                    Data("data: ".utf8)

                payload.append(data)
                payload.append(
                    contentsOf:
                        "\n\n".utf8
                )

                let isLast =
                    close &&
                    index ==
                    events.count - 1

                context.connection.send(
                    content: payload,
                    isComplete: isLast,
                    completion:
                        .contentProcessed {
                            [weak self, weak context]
                            error in

                            guard
                                let self,
                                let context
                            else {
                                return
                            }

                            if error != nil {

                                self.terminateForClientGone(
                                    context
                                )

                            } else if isLast {

                                self.finish(
                                    context
                                )

                                context.connection
                                    .cancel()
                            }
                        }
                )
            }
        }
    }

}
