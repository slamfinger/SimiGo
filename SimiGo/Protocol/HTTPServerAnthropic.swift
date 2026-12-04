import Foundation

/// The Anthropic Messages surface.
///
/// It is a wire, not a second server: a request is read once through the IR (the
/// same adapters the chat and Responses surfaces use), the host half runs through
/// `withHostTurn`, and only the bytes change. A cloud profile that declares the
/// `anthropic` wire receives the client's own request and returns its own events
/// untouched; a local model answers in the same vocabulary from chat-shaped output.
extension HTTPServer {
    func handleAnthropicMessages(
        _ json: [String: Any],
        headers: [String: String],
        context: ConnectionContext
    ) async {
        guard json["messages"] is [Any] else {
            sendAnthropicError(
                "invalid_request_error", "messages must be an array",
                status: 400, context: context)
            return
        }
        let requested = requestedModelID(from: json) ?? modelId
        if let route = passthroughProfileProvider?(requested) {
            // The body speaks Anthropic; another wire cannot read it. Refusing here
            // names the endpoint that can instead of forwarding a wrong body.
            guard route.profile.wire == .anthropic else {
                sendAnthropicError(
                    "invalid_request_error",
                    "Model \"\(requested)\" is served by a "
                        + "\(route.profile.wire.rawValue) upstream; "
                        + "use /v1/responses or /v1/chat/completions",
                    status: 400, context: context)
                return
            }
            if (json["stream"] as? Bool) == true {
                await handleAnthropicPassthroughStreaming(
                    json, route: route, headers: headers, context: context)
            } else {
                await handleAnthropicPassthroughWholeBody(
                    json, route: route, headers: headers, context: context)
            }
            return
        }
        await handleAnthropicLocal(
            json, headers: headers, requested: requested, context: context)
    }

    // MARK: - Cloud relay

    /// Same-wire relay. The turn is settled from a read-only tap on the upstream's
    /// events; the client's bytes are never decoded and re-encoded.
    private func handleAnthropicPassthroughStreaming(
        _ json: [String: Any],
        route: PassthroughRoute,
        headers: [String: String],
        context: ConnectionContext
    ) async {
        let turn = anthropicHostTurn(json, headers: headers, context: context)

        await withHostTurn(
            json: json, headers: headers,
            modelID: turn.modelID,
            agentId: turn.agentId,
            sessionId: turn.sessionId,
            logicalBranchId: turn.logicalBranchId,
            messages: turn.messages,
            currentInput: turn.messages,
            tools: turn.tools,
            toolChoice: turn.toolChoice,
            toolContinuation: turn.toolContinuation,
            informationScope: Self.informationScope(
                agentId: turn.agentId, messages: turn.messages),
            endpoint: "anthropic", context: context
        ) { sink in
            guard sendAnthropicStreamHead(context: context) else {
                return .failed("stream_head_refused")
            }
            guard var request = try? Self.passthroughRequest(
                json: json, profile: route.profile, apiKey: route.apiKey)
            else {
                _ = sink.emit(AnthropicStreamEncoder.errorEvent(
                    "api_error", "云端凭证不可用"))
                closeStream(context)
                return .failed("credential_unavailable")
            }
            request.timeoutInterval = 3600

            do {
                let summary = try await ResponsesPassthrough.relay(
                    request: request,
                    dialect: .anthropic,
                    forward: { chunk in _ = sink.emit(chunk) })
                sink.settle(
                    summary.text,
                    summary.finished && summary.errorMessage == nil
                        ? .complete : .unconfirmed,
                    !summary.toolCalls.isEmpty)
                closeStream(context)
                return TurnOutcome(
                    success: summary.finished && summary.errorMessage == nil, reason: nil)
            } catch {
                _ = sink.emit(AnthropicStreamEncoder.errorEvent(
                    "api_error", "上游流中断：\(error)"))
                closeStream(context)
                return .failed("passthrough_failed: \(error)")
            }
        }
    }

    /// A non-streaming request is answered with one JSON body; it is forwarded
    /// unchanged and summarized from the message object it already is.
    private func handleAnthropicPassthroughWholeBody(
        _ json: [String: Any],
        route: PassthroughRoute,
        headers: [String: String],
        context: ConnectionContext
    ) async {
        let turn = anthropicHostTurn(json, headers: headers, context: context)

        await withHostTurn(
            json: json, headers: headers,
            modelID: turn.modelID,
            agentId: turn.agentId,
            sessionId: turn.sessionId,
            logicalBranchId: turn.logicalBranchId,
            messages: turn.messages,
            currentInput: turn.messages,
            tools: turn.tools,
            toolChoice: turn.toolChoice,
            toolContinuation: turn.toolContinuation,
            informationScope: Self.informationScope(
                agentId: turn.agentId, messages: turn.messages),
            endpoint: "anthropic", context: context
        ) { sink in
            guard var request = try? Self.passthroughRequest(
                json: json, profile: route.profile, apiKey: route.apiKey)
            else {
                sendAnthropicError(
                    "api_error", "云端凭证不可用", status: 500, context: context)
                return .failed("credential_unavailable")
            }
            request.timeoutInterval = 3600

            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200 else {
                    sendAnthropicError(
                        "api_error", "上游返回 \(status)", status: status, context: context)
                    return .failed("upstream_status_\(status)")
                }
                let summary = ResponsesPassthrough.summarizeAnthropicBody(data)
                guard !context.closed else { return .failed("client_gone") }
                var responseHeaders = corsHeaders()
                responseHeaders["Content-Type"] = "application/json; charset=utf-8"
                responseHeaders["X-Request-Id"] = context.requestId
                guard sendResponse(
                    status: 200, headers: responseHeaders, body: data,
                    on: context.connection, context: context, close: true)
                else { return .failed("head_refused") }
                sink.settle(
                    summary.text,
                    summary.finished ? .complete : .unconfirmed,
                    !summary.toolCalls.isEmpty)
                return TurnOutcome(success: summary.finished, reason: nil)
            } catch {
                sendAnthropicError(
                    "api_error", "上游请求失败：\(error)", status: 502, context: context)
                return .failed("passthrough_failed: \(error)")
            }
        }
    }

    // MARK: - Local answer

    /// The local engine speaks chat. The request is read into IR, rendered down to
    /// the chat form the engine already accepts, and the produced deltas are
    /// written back in the Anthropic vocabulary.
    private func handleAnthropicLocal(
        _ json: [String: Any],
        headers: [String: String],
        requested: String,
        context: ConnectionContext
    ) async {
        guard let turn = anthropicLocalTurn(
            json, headers: headers, requested: requested, context: context)
        else { return }
        let streaming = (json["stream"] as? Bool) == true

        await withHostTurn(
            json: json, headers: headers,
            modelID: turn.modelID,
            agentId: turn.agentId,
            sessionId: turn.sessionId,
            logicalBranchId: turn.logicalBranchId,
            messages: turn.messages,
            currentInput: turn.messages,
            tools: turn.tools,
            toolChoice: turn.toolChoice,
            toolContinuation: turn.toolContinuation,
            informationScope: Self.informationScope(
                agentId: turn.agentId, messages: turn.messages),
            endpoint: "anthropic", context: context
        ) { sink in
            if streaming {
                return await self.answerAnthropicStreaming(
                    turn: turn, context: context, sink: sink)
            }
            return await self.answerAnthropicWhole(
                turn: turn, context: context, sink: sink)
        }
    }

    private func answerAnthropicStreaming(
        turn: AnthropicTurn,
        context: ConnectionContext,
        sink: TurnSink
    ) async -> TurnOutcome {
        guard sendAnthropicStreamHead(context: context) else {
            return .failed("stream_head_refused")
        }
        let encoder = Locked(AnthropicStreamEncoder(
            modelID: turn.modelID,
            messageID: "msg_" + UUID().uuidString.lowercased()))
        _ = sink.emit(encoder.mutateReturning { $0.start() })

        let heartbeat = startSSEHeartbeat(for: context, makeEvent: {
            AnthropicStreamEncoder.pingEvent()
        })
        defer { heartbeat.cancel() }

        let hadTools = Locked(false)
        do {
            try await context.transitionToQueued()
            guard !context.closed, !Task.isCancelled else {
                return .failed("client_gone")
            }
            let result = try await generateHandler(
                context.requestId,
                turn.agentId,
                turn.sessionId,
                turn.logicalBranchId,
                turn.messages,
                turn.tools,
                turn.config,
                { text in
                    _ = sink.emit(encoder.mutateReturning { $0.text(text) })
                },
                { call in
                    hadTools.set(true)
                    _ = sink.emit(encoder.mutateReturning { $0.toolCall(call) })
                },
                { _ in })
            _ = sink.emit(encoder.mutateReturning {
                $0.finish(
                    stopReason: hadTools.value ? "tool_use" : "end_turn",
                    outputTokens: result.usage?.generationTokens ?? 0)
            })
            sink.settle(result.text, result.completion, hadTools.value)
            closeStream(context)
            return TurnOutcome(success: true, reason: nil)
        } catch {
            _ = sink.emit(AnthropicStreamEncoder.errorEvent(
                "api_error", Self.clientFacingFailure(error).message))
            closeStream(context)
            return .failed("generation_failed: \(error)")
        }
    }

    private func answerAnthropicWhole(
        turn: AnthropicTurn,
        context: ConnectionContext,
        sink: TurnSink
    ) async -> TurnOutcome {
        let toolCalls = Locked<[ParsedToolCall]>([])
        do {
            try await context.transitionToQueued()
            guard !context.closed, !Task.isCancelled else {
                return .failed("client_gone")
            }
            let result = try await generateHandler(
                context.requestId,
                turn.agentId,
                turn.sessionId,
                turn.logicalBranchId,
                turn.messages,
                turn.tools,
                turn.config,
                { _ in },
                { call in toolCalls.mutate { $0.append(call) } },
                { _ in })
            let body = AnthropicMessageBody.message(
                modelID: turn.modelID,
                messageID: "msg_" + UUID().uuidString.lowercased(),
                text: result.text,
                toolCalls: toolCalls.value,
                promptTokens: result.usage?.promptTokens,
                outputTokens: result.usage?.generationTokens)
            guard !context.closed,
                  let data = try? JSONSerialization.data(withJSONObject: body)
            else { return .failed("client_gone") }
            var responseHeaders = corsHeaders()
            responseHeaders["Content-Type"] = "application/json; charset=utf-8"
            responseHeaders["X-Request-Id"] = context.requestId
            guard sendResponse(
                status: 200, headers: responseHeaders, body: data,
                on: context.connection, context: context, close: true)
            else { return .failed("head_refused") }
            sink.settle(result.text, result.completion, !toolCalls.value.isEmpty)
            return TurnOutcome(success: true, reason: nil)
        } catch {
            sendAnthropicError(
                "api_error", Self.clientFacingFailure(error).message,
                status: Self.clientFacingFailure(error).status, context: context)
            return .failed("generation_failed: \(error)")
        }
    }
}

// MARK: - Request reading

/// What a Messages turn is, once read: identity and the chat-form material the
/// host half and the local engine need. Nothing here is wire-specific.
struct AnthropicTurn {
    let modelID: String
    let agentId: String?
    let sessionId: String
    let logicalBranchId: String
    let messages: [JSONValue]
    let tools: [JSONValue]?
    let toolChoice: ToolChoiceSelection?
    let toolContinuation: Bool
    let config: ModelConfig
}

extension HTTPServer {
    /// Cloud relay admits the client's own body; reading it through IR is a
    /// ledger convenience, so an unreadable shape falls back to an empty history
    /// instead of refusing a request the upstream may still accept.
    func anthropicHostTurn(
        _ json: [String: Any],
        headers: [String: String],
        context: ConnectionContext
    ) -> AnthropicTurn {
        let rawMessages = json["messages"] as? [Any] ?? []
        let ir = IngressNormalization.anthropic(
            system: json["system"].map { JSONValue.any($0) },
            messages: rawMessages.map { JSONValue.any($0) },
            tools: (json["tools"] as? [Any])?.map { JSONValue.any($0) })
        let identity = resolveExecutionIdentity(from: json, headers: headers)
        let tools: [JSONValue]?
        if let ir, !ir.conversation.tools.isEmpty {
            tools = ir.conversation.renderChatTools()
        } else {
            tools = nil
        }
        return AnthropicTurn(
            modelID: requestedModelID(from: json) ?? modelId,
            agentId: identity.agentId,
            sessionId: identity.sessionId,
            logicalBranchId: identity.logicalBranchId,
            messages: ir?.conversation.renderResponsesChatMessages() ?? [],
            tools: tools,
            toolChoice: Self.anthropicToolChoice(json["tool_choice"]),
            toolContinuation: ir?.conversation.continuesToolExchange ?? false,
            config: extractConfig(from: json))
    }

    /// The local engine reads chat-form material, so the same IR is rendered down
    /// instead of relayed; a shape IR cannot model is a request this engine cannot
    /// run, and it says so.
    private func anthropicLocalTurn(
        _ json: [String: Any],
        headers: [String: String],
        requested: String,
        context: ConnectionContext
    ) -> AnthropicTurn? {
        let rawMessages = json["messages"] as? [Any] ?? []
        guard let ir = IngressNormalization.anthropic(
            system: json["system"].map { JSONValue.any($0) },
            messages: rawMessages.map { JSONValue.any($0) },
            tools: (json["tools"] as? [Any])?.map { JSONValue.any($0) })
        else {
            sendAnthropicError(
                "invalid_request_error", "invalid messages payload",
                status: 400, context: context)
            return nil
        }
        let messages = ir.conversation.renderResponsesChatMessages()
        guard !messages.isEmpty else {
            sendAnthropicError(
                "invalid_request_error", "messages must not be empty",
                status: 400, context: context)
            return nil
        }
        let tools = ir.conversation.tools.isEmpty
            ? nil : ir.conversation.renderChatTools()
        guard let toolChoice = Self.anthropicToolChoice(json["tool_choice"]),
              isToolChoiceSelectionValid(toolChoice, tools: tools)
        else {
            sendAnthropicError(
                "invalid_request_error", "tool_choice does not match tools",
                status: 400, context: context)
            return nil
        }
        var config = extractConfig(from: json)
        config.toolChoice = toolChoice
        config.reasoningEffort = nil
        if (json["thinking"] as? [String: Any])?["type"] as? String == "disabled" {
            config.disableThinking = true
        }
        let identity = resolveExecutionIdentity(from: json, headers: headers)
        return AnthropicTurn(
            modelID: requested,
            agentId: identity.agentId,
            sessionId: identity.sessionId,
            logicalBranchId: identity.logicalBranchId,
            messages: messages,
            tools: tools,
            toolChoice: toolChoice,
            toolContinuation: ir.conversation.continuesToolExchange,
            config: config)
    }

    /// `auto` / `any` / `tool` / `none`; nil keeps the OpenAI default, an unknown
    /// shape is refused by the caller rather than silently coerced.
    static func anthropicToolChoice(_ raw: Any?) -> ToolChoiceSelection? {
        guard let raw, !(raw is NSNull) else {
            return ToolChoiceSelection(mode: .auto)
        }
        guard let object = raw as? [String: Any],
              let type = object["type"] as? String
        else { return nil }
        switch type {
        case "auto": return ToolChoiceSelection(mode: .auto)
        case "any": return ToolChoiceSelection(mode: .required)
        case "none": return ToolChoiceSelection(mode: .none)
        case "tool":
            guard let name = object["name"] as? String,
                  !name.isEmpty
            else { return nil }
            return ToolChoiceSelection(mode: .function, functionName: name)
        default:
            return nil
        }
    }

    private func sendAnthropicStreamHead(context: ConnectionContext) -> Bool {
        var headers = corsHeaders()
        headers["Content-Type"] = "text/event-stream; charset=utf-8"
        headers["Cache-Control"] = "no-cache, no-store, must-revalidate"
        headers["X-Accel-Buffering"] = "no"
        headers["X-Request-Id"] = context.requestId
        return sendResponse(
            status: 200, headers: headers, body: Data(),
            on: context.connection, context: context, close: false)
    }

    func sendAnthropicError(
        _ type: String,
        _ message: String,
        status: Int,
        context: ConnectionContext
    ) {
        let body: [String: Any] = [
            "type": "error",
            "error": ["type": type, "message": message],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        var headers = corsHeaders()
        headers["Content-Type"] = "application/json; charset=utf-8"
        _ = sendResponse(
            status: status, headers: headers, body: data,
            on: context.connection, context: context, close: true)
    }
}
