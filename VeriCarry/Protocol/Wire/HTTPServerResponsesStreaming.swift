import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// VeriCarry local / LAN-shared OpenAI-compatible HTTP server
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
extension HTTPServer {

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
                        + "session=\(RuntimeTraceLogger.short(parsed.sessionId))")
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
        context.sendWireChunk(Data(), isComplete: true) { [weak self, weak context] error in
            guard let self, let context else { return }
            if error != nil {
                self.terminateForClientGone(context)
            } else {
                self.finish(context)
                context.cancelWireConnection()
            }
        }
    }

    /// The request body is the client's own object, re-serialized only so the wire
    /// table can decide the path. Field-by-field rebuilding is what lost `custom`.
    /// `model` is the one field rewritten: the client names a VeriCarry route, the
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
        context.sendWireChunk(payload, isComplete: false) { _ in }
    }

    /// A complete Responses stream for text vericarry composed itself: created,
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

    /// Pre-head gates of a streaming Responses turn. Every refusal is decided
    /// and answered BEFORE the SSE `200 text/event-stream` head is committed,
    /// in this order:
    ///
    /// 1. C-scope managed continuation shape/policy (refused before any 200).
    /// 2. `continuation_settle` — unsupported on the streaming path; a real
    ///    client observes HTTP 501, never a 200 that carries a mid-stream 501.
    /// 3. settlement consumption — zero-call, no SSE semantics; refused before
    ///    the 200 head.
    /// 4. the continuation gate — every request, including an ES-anchored
    ///    continuation, must finish admission before the 200 head, so a
    ///    rejected anchor or unavailable admission engine is reported as a
    ///    status line and never inside an already-started stream.
    ///
    /// Returns nil when the request was refused (the refusal has been sent);
    /// otherwise the continuation-hoisted messages that the rest of the handler
    /// prepares IS context from.
    func streamingResponsesGate(
        parsed: ResponsesParsedRequest,
        context: ConnectionContext
    ) async -> [JSONValue]? {
        // C-scope managed continuation is not available on the streaming path
        // in v1. Shape/policy refusals keep their precise terminal; a
        // well-formed C request is refused BEFORE the SSE 200 head, so a real
        // client never sees a 200 that carries a mid-stream refusal.
        switch managedContPreflight(parsed: parsed, context: context) {
        case .refused:
            return nil
        case .inert:
            break
        case .managed:
            sendTerminal(
                ManagedContinuationFailure.unsupportedOnStream.terminal,
                context: context)
            return nil
        }

        // Contract fix A: `continuation_settle` is an unsupported combination on
        // the streaming Responses path. Reject it at the TRANSPORT level BEFORE
        // committing the SSE `200 text/event-stream` header, so a real client
        // observes HTTP 501 (never a 200 that carries a mid-stream 501). This
        // refuses before any generation and before any settlement authority runs.
        if parsed.continuationSettle {
            sendTerminal(.settlementUnsupportedOnStream, context: context)
            return nil
        }
        // Consumption is a zero-call, completed-response operation; the SSE
        // contract has no semantics for it. Refuse BEFORE the 200 stream head.
        if parsed.settlementConsumptionPresent {
            sendTerminal(.consumptionUnsupportedOnStream, context: context)
            return nil
        }

        // Every request, including an ES-anchored continuation, must finish
        // admission before the SSE 200 head is committed. Otherwise a rejected
        // anchor or unavailable admission engine can only be reported as a
        // second HTTP status line inside an already-started 200 stream.
        guard let hoistedContinuationMessages = await continuationGate(
            parsed: parsed,
            context: context
        ) else {
            return nil
        }
        return hoistedContinuationMessages
    }

    func handleResponsesStreaming(
        _ json: [String: Any],
        headers: [String: String],
        context: ConnectionContext
    ) async {
        if let refusal = await resolveRequestedModelRefusal(json) {
            sendError(
                refusal.message, status: refusal.status,
                on: context.connection, context: context)
            return
        }

        // A same-wire upstream receives the client's own request and returns its own
        // events. VeriCarry writes those bytes through untouched and reads only what the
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
            terminalizePendingInfoTurn(
                pendingInformationTurn, terminal: chatTurnTerminal, context: context)
        }
        // A failed round must be on the ledger before the client can read the
        // terminal event: the defer above runs after the stream is already
        // closed, so a client that retries on EOF would otherwise find the
        // ledger one round behind. Idempotent — the defer finds nothing left.
        func closePendingTurn() {
            terminalizePendingInfoTurn(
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

        guard let hoistedContinuationMessages = await streamingResponsesGate(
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
                information = try Self.prepareInfoTurnDegrading(
                    hoistedContinuationMessages
                ) {
                    try prepareInfoTurn(
                        json: json,
                        headers: headers,
                        agentId: parsed.agentId,
                        messages: hoistedContinuationMessages,
                        sessionID: responsesInfoScope(
                            parsed: parsed, json: json, headers: headers),
                        queryOverride: Self.lastGenuineUserText(parsed.currentInputMessages)
                            ?? Self.lastGenuineUserText(parsed.canonicalMessages),
                        clientIdentityID: context.clientIdentityID ?? ESISDatabase.ownerNamespace,
                        toolChoice: parsed.config.toolChoice, tools: parsed.tools,
                        toolCont: Self.isToolCont(parsed))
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
                if !Self.isToolCont(parsed), let turn = information.turn {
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
                information = try Self.prepareInfoTurnDegrading(continuationMessages) {
                    try prepareInfoTurn(
                        json: json,
                        headers: headers,
                        agentId: parsed.agentId,
                        messages: continuationMessages,
                        sessionID: responsesInfoScope(
                            parsed: parsed, json: json, headers: headers),
                        queryOverride: Self.lastGenuineUserText(parsed.currentInputMessages)
                            ?? Self.lastGenuineUserText(parsed.canonicalMessages),
                        clientIdentityID: context.clientIdentityID ?? ESISDatabase.ownerNamespace,
                        toolChoice: parsed.config.toolChoice, tools: parsed.tools,
                        toolCont: Self.isToolCont(parsed))
                }
            }
            pendingInformationTurn = information.turn
            let turnMessages = information.messages

            // Most Agents stream by default, so the zero-call reuse has to exist
            // on this wire too: the client receives the same event sequence a
            // generated turn produces, carrying the settled text and a `vericarry`
            // block that names the source settlement (see the non-streaming path
            // for the gate's contract).
            let reuseCandidate: ReusableAnswer?
            if hoistedInformation != nil {
                reuseCandidate = hoistedReuse
            } else if !Self.isToolCont(parsed), let turn = information.turn {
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
                response["vericarry"] = answerReuseBlock(reuse)
                addContAdmitMetadata(to: &response, context: context)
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
                        self.stopDetachedOrphanIfBusy(context)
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
                  context.claimTurnSettle() else {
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
                warmDigestJob = try settleResponsesInfoTurn(
                    turn,
                    assistantText: finalContent,
                    settlementID: nil,
                    stateID: nil,
                    completion: result.completion,
                    producedToolCalls: !toolCalls.value.isEmpty)
            } else {
                let scope = RuntimeTraceLogger.short(
                    responsesInfoScope(parsed: parsed, json: json, headers: headers))
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_ABORT] wire=responses reason=no_information_turn "
                        + "content=\(finalContent.count)B session=\(scope)")
            }

            let finalCalls =
                toolCalls.value

            let currentHistory =
                appendResponsesOutput(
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
            addContAdmitMetadata(to: &completedResponse, context: context)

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
            chatTurnTerminal = Self.chatTurnTerminalOnCancel(context)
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

            closePendingTurn()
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

            closePendingTurn()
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
            closePendingTurn()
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

            closePendingTurn()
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

}
