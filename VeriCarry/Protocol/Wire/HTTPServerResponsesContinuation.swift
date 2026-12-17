import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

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
            let outcome = try await admission(anchor)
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
                    riskNotices: outcome.riskNotices))
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] continuation_admitted"
                + " r=\(RuntimeTraceLogger.short(context.requestId))"
                + " parent=\(anchor) child=\(childESStateID)"
                + " bindings=\(outcome.verifiedBindings.count)")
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
    func sendSettleConsumeResponse(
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
    func sendManagedContResponse(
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
    func addContAdmitMetadata(
        to response: inout [String: Any],
        context: ConnectionContext
    ) {
        guard let binding = context.continuationBinding else { return }
        response["continuation_admission"] = [
            "outcome": binding.riskNotices.isEmpty ? "verified" : "accepted_with_risk",
            "parent_es_state_id": binding.parentESStateID,
            "parent_settlement_id": binding.parentSettlementID,
            "risk_notices": binding.riskNotices.map { notice -> [String: Any] in
                [
                    "code": notice.code,
                    "settlement_id": notice.settlementID,
                    "detail": notice.detail,
                ]
            },
        ]
    }


}
