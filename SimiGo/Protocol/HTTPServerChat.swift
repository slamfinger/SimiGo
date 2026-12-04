import Foundation
import SimiGoRuntimeContract
import CryptoKit
import Network

extension HTTPServer {
    /// The client-facing shape of a turn failure. Internal error text (module,
    /// type, associated values) belongs in the failure audit, never in the
    /// response body: a typed refusal is mapped to a stable, retryable code and
    /// everything else collapses to one generic server error.
    nonisolated static func clientFacingFailure(
        _ error: Error
    ) -> (status: Int, type: String, message: String) {
        if let demand = error as? ESISDatabase.InformationDemandError {
            switch demand {
            case .invalidTransition, .advancementConflict, .retrievalPayloadConflict:
                return (
                    409, "information_demand_conflict",
                    "information_demand_conflict: the information space changed while this turn was prepared; retry with a new request id")
            default:
                // owner 2026-12-03：IS 读不出来不拒绝这一轮。「门」已删除——
                // 生成前的 IS 读取全部走 prepareInformationTurnDegrading 和
                // 复用查询降级（读不到就没有可复用答案，照常生成），这里只剩
                // 生成后的落账失败，按 server_error 报即可，不再回 503 让 agent
                // 反复重连。
                break
            }
        }
        // These two families carry deliberate, user-facing text ("模型未加载"
        // is the measurable P1 signature). Keep the message, drop only the
        // module/type envelope that the default bridged description adds.
        if let runt = error as? RuntError {
            return (500, "server_error", runt.localizedDescription)
        }
        if let validation = error as? NativeMLXValidationError {
            return (500, "server_error", validation.localizedDescription)
        }
        if let tool = error as? MCPToolError,
           case .invalidArguments(let message) = tool {
            return (400, "invalid_request_error", message)
        }
        // 启动窗口：:8000 先由信息空间宿主占位（Service.swift:871，
        // [READY] host=informationSpace→模型就绪后再切换），此窗口内的推理
        // 请求拿到的 backendNotAvailable 是"稍后重试即可"，按 503 回给 agent
        // 而不是 500 硬错（2026-11-27 19:28 实测 qoder 因此失败 1 次）。
        if let service = error as? ServiceError,
            case .backendNotAvailable(let message) = service {
            return (503, "backend_unavailable", message)
        }
        return (
            500, "server_error",
            "server_error: the request failed before completion")
    }
}

/// SimiGo 本机 / 局域网共享 OpenAI-compatible HTTP Server
///
/// 设计边界：
/// - 负责 HTTP/TCP、OpenAI JSON、SSE、连接生命周期、Responses 状态链与请求取消。
/// - 不负责 generation queue / KV cache / prefix cache / tool execution。
/// - NativeMLX.generate(...) 是唯一推理入口。
/// - 同一 Session 的并发一致性由 NativeMLX.SessionGenerationGate 负责。
///
/// Session / KV 分层原则：
///
/// 1. HTTPServer 只负责确定“这个请求属于哪个逻辑 Session”。
/// 2. HTTPServer 不根据 messages 猜测 Session。
/// 3. HTTPServer 不为了 KV reuse 主动压缩不同请求的 SessionId。
/// 4. Physical KV 是否复用，由 NativeMLX / KV Runtime 根据真实 token prefix、
///    tool fingerprint、runtime lineage 等条件决定。
///
/// OpenAI Chat / Completions：
///
///     explicit session
///             ↓
///     preserve client identity
///             ↓
///     no explicit session
///             ↓
///     request-scoped session
///
/// 不再存在：
///
///     messages
///        ↓
///     deriveStableSessionId()
///        ↓
///     强行合并 Session
///
/// Responses：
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
/// StoredResponse 只保存协议层逻辑历史，不保存 Physical KV。
/// Physical KV 是否复用由 NativeMLX 自己依据真实 token prefix /
/// tool fingerprint / runtime lineage 决定。

extension HTTPServer {

    // MARK: - Information turn (ES demand → IS → settlement)

    /// The pre-substitution rendering snapshot (IS blocks already attached),
    /// carried so the handler can re-run the substitution gate AFTER admission
    /// without re-rendering. See `refreshedDigestMessages`.
    struct PresubstitutionRender {
        let original: [JSONValue]
        let augmented: [JSONValue]
        let needIndex: Int
    }

    struct InformationTurn {
        let db: ESISDatabase
        let loop: InformationLoop
        let sessionID: String
        let clientIdentityID: String
        let query: String
        let modelID: String
        let userMessageID: Int64
        /// Latest retrieval candidate for this request. It may differ from the
        /// frozen snapshot while an engine prefix must remain byte-identical.
        let candidateResolution: InformationLoop.Resolution?
        /// The demand represented by the exact Information-Space bytes rendered
        /// into the model input. Reuse and settlement must bind to this demand.
        let renderedResolution: InformationLoop.Resolution
        let modelIdentity: String
        let identity: SettlementIdentityBinding.Identity
        let parentStateID: String?
        let position: Int
        let eligibility: ESISDatabase.ChatTurnEligibility
        let sourceIdentity: ESISDatabase.DeclaredSourceIdentity
        let operationKey: String?
        /// Ledger request id pairing this turn's chat rows for the digest
        /// scheduler's source verification. nil whenever substitution is OFF
        /// (or the turn is internal bookkeeping), keeping the OFF path
        /// byte-identical to the historical write shape.
        let requestID: String?
        let auxDeclared: Bool
        let transcriptAuxiliary: Bool
        /// Fix 1: pre-substitution snapshot for the post-admission coverage
        /// refresh. nil when substitution is OFF or there is no genuine need.
        var presubstitution: PresubstitutionRender?
        var consumptionContractV0Requested = false
    }

    static let consumptionContractV0SystemInstruction =
        "你是资料消费器。只依据给定源记录判断当前口径，并输出一个裸 JSON 对象，不要代码围栏或额外文字。"
        + "输出必须且只能含 case_id、current_values、insufficient_needles 三个字段。"
        + "current_values 必须恰有一个对象，字段必须且只能含 needle_id、value、source_id、version、dependency_refs；"
        + "version 为整数，dependency_refs 为仅含 source_id 与 version 的对象数组。"
        + "value 必须逐字使用源记录中的当前值，source_id/version/dependency_refs 指向你采用的那条源记录。"
        + "不要把历史记录或已明确被取代的值放进 current_values。无法确定精确当前值时使用 insufficient_needles。"
    static let consumptionContractV0DependencyInstruction =
        " dependency_refs 必须为非空数组且恰有一个对象，该对象的 source_id 与 version "
        + "必须逐字等于你所采用源记录的 source_id 与 version；不得省略或留空。"

    static var consumptionContractV0Enabled: Bool {
        ProcessInfo.processInfo.environment["SIMIGO_CONSUMPTION_CONTRACT_V0"] == "1"
    }

    static func consumptionContractV0Messages(
        _ messages: [JSONValue], needIndex: Int
    ) -> [JSONValue] {
        var rendered = messages
        var targetIndex = needIndex
        if let systemIndex = rendered.firstIndex(where: {
            $0.object?["role"]?.string == "system"
        }), var object = rendered[systemIndex].object {
            let content = object["content"]?.messageText ?? ""
            if !content.contains(Self.consumptionContractV0SystemInstruction) {
                object["content"] = .string(
                    content + "\n\n" + consumptionContractV0SystemInstruction)
                rendered[systemIndex] = .object(object)
            }
        } else {
            rendered.insert(
                .object([
                    "role": .string("system"),
                    "content": .string(consumptionContractV0SystemInstruction),
                ]), at: 0)
            targetIndex += 1
        }
        guard rendered.indices.contains(targetIndex),
              var object = rendered[targetIndex].object,
              object["role"]?.string == "user"
        else { return rendered }
        let content = object["content"]?.messageText ?? ""
        if !content.contains(consumptionContractV0DependencyInstruction) {
            object["content"] = .string(content + consumptionContractV0DependencyInstruction)
            rendered[targetIndex] = .object(object)
        }
        return rendered
    }

    /// Close only an uncompleted local user row. Successful settlement, reuse,
    /// incomplete and tool-loop chat writes have already moved the row out of
    /// pending, so this terminalization is intentionally idempotent.
    func terminalizePendingInformationTurn(
        _ turn: InformationTurn?,
        terminal: ESISDatabase.ChatTurnTerminal?,
        context: ConnectionContext
    ) {
        guard let turn else { return }
        let reason = terminal ?? (
            context.detachedByClient ? .detached : (context.closed ? .cancelled : .failed))
        do {
            guard try turn.db.closePendingChatTurn(
                sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                terminal: reason) else { return }
            RuntimeTraceLogger.shared.trace(
                "[CHAT_TURN_TERMINAL] session="
                    + RuntimeTraceLogger.short(turn.sessionID)
                    + " state=" + reason.rawValue + " committed=0")
            recordNoReplyTurn(turn)
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[CHAT_TURN_TERMINAL] session="
                    + RuntimeTraceLogger.short(turn.sessionID)
                    + " state=" + reason.rawValue + " persisted=0")
        }
    }

    /// A closed pending row is a round the client asked for and got nothing
    /// back from. It is recorded NOW, not whenever a retry happens to arrive:
    /// the ledger must never lag the client's own history, or the digest
    /// substitution is one round behind. What stands in for the round is the
    /// empty digest — the cause is not distinguished, because a skipped retry,
    /// a cancelled generation and a detached client all mean the same thing.
    /// Nothing is settled, so a repeat of that question is inferred again.
    func recordNoReplyTurn(_ turn: InformationTurn) {
        guard Self.digestPrefixSubstitutionEnabled,
              turn.eligibility == .ordinary,
              let requestID = turn.requestID else { return }
        let scope = RuntimeTraceLogger.short(turn.sessionID)
        do {
            guard let index = try turn.db.recordNoReplyTurn(
                sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                requestID: requestID, question: turn.query, model: turn.modelID)
            else { return }
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_NOREPLY] session=\(scope) turn=\(index) digest=empty")
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_NOREPLY] session=\(scope) recorded=0 error=\"\(error)\"")
        }
    }

    /// Preserve the terminal distinction for a detached generation that is later
    /// cancelled by orphan-yield. Runtime shutdown and ordinary/manual cancellation
    /// still take the cancelled standing.
    static func chatTurnTerminalForCancellation(
        _ context: ConnectionContext
    ) -> ESISDatabase.ChatTurnTerminal {
        context.cancellationFailureReason() == "detached_by_client" ? .detached : .cancelled
    }

    /// Cross-path source identity: every wire accepts the same declaration, so
    /// a result submitted through the model API and the same result submitted
    /// through MCP resolve to one settlement. A partial declaration is passed
    /// through unchanged and refused by the common settlement entrance — the
    /// protocol layer never decides on its own which fields it has.
    static func auxiliaryDeclared(
        json: [String: Any], headers: [String: String]
    ) throws -> Bool {
        let header = headers.first { $0.key.lowercased() == "x-simigo-aux" }?.value
        let candidates: [Any?] = [
            header,
            (json["metadata"] as? [String: Any])?["simigo_aux"],
            (json["client_metadata"] as? [String: Any])?["simigo_aux"],
        ]
        for candidate in candidates {
            guard let candidate else { continue }
            if let value = candidate as? Bool { return value }
            if let value = candidate as? String {
                switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "1", "true", "yes": return true
                case "0", "false", "no": return false
                default:
                    throw MCPToolError.invalidArguments("x-simigo-aux must be a boolean")
                }
            }
            throw MCPToolError.invalidArguments("x-simigo-aux must be a boolean")
        }
        return false
    }

    /// No assistant or tool message means the request carries no conversation: every
    /// real turn resends at least one earlier reply. Structural, not a token threshold.
    static func carriesNoConversation(_ messages: [JSONValue]) -> Bool {
        !messages.contains { message in
            let role = message.object?["role"]?.string
            return role == "assistant" || role == "tool"
        }
    }

    /// True when the assistant text is one of the tool calls' arguments, so it answers
    /// nothing on its own. Compared as JSON, not bytes: the same object can be rendered
    /// with different whitespace or key order.
    static func echoesToolCall(_ text: String, _ arguments: [String]) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let field = trimmed.data(using: .utf8),
              let echoed = try? JSONDecoder().decode(JSONValue.self, from: field)
        else { return false }
        for raw in arguments {
            let call = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if call == trimmed { return true }
            guard !call.isEmpty, let data = call.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(JSONValue.self, from: data)
            else { continue }
            if decoded == echoed { return true }
        }
        return false
    }

    static func embeddedPrimaryQuestion(_ text: String) -> String? {
        let lines = text.components(separatedBy: .newlines)
        var question: [String] = []
        var collecting = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "Assistant:" || trimmed.hasPrefix("Assistant: ") {
                if collecting { break }
            } else if trimmed.hasPrefix("User:") {
                if collecting { break }
                collecting = true
                question.append(String(trimmed.dropFirst("User:".count)))
            } else if collecting {
                question.append(line)
            }
        }
        let value = question.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collecting && !value.isEmpty ? value : nil
    }

    static func settlementDeclaration(
        from json: [String: Any], headers: [String: String]
    ) -> (identity: ESISDatabase.DeclaredSourceIdentity, key: String?) {
        let metadata = json["metadata"] as? [String: Any]
        let clientMetadata = json["client_metadata"] as? [String: Any]
        func declared(_ field: String) -> String? {
            let header = headers["x-simigo-" + field.replacingOccurrences(of: "_", with: "-")]
            let candidates: [Any?] = [
                metadata?["simigo_" + field], clientMetadata?["simigo_" + field], header,
            ]
            for candidate in candidates {
                if let text = candidate as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                } else if let number = candidate as? NSNumber {
                    return number.stringValue
                }
            }
            return nil
        }
        let identity = ESISDatabase.DeclaredSourceIdentity(
            sourceType: declared("source_type"),
            sourceSessionID: declared("source_session_id"),
            sourceTurnID: declared("source_turn_id"),
            sourceMessageID: declared("source_message_id"),
            sourceRevision: declared("source_revision"))
        return (identity, declared("idempotency_key"))
    }

    /// Semantic eligibility is declared by the client, never inferred from the
    /// wire, the session, or the content. `metadata.simigo_request_scope` (or
    /// the `X-SimiGo-Request-Scope` header) set to `internal` marks a client
    /// bookkeeping call — rollout analysis, title generation, memory extraction
    /// — which never becomes ordinary conversation memory or a settled result.
    /// Such a call is not recorded as a turn at all: it is not a conversation,
    /// and storing it produced fake question/answer pairs in the space.
    /// Anything else stays an ordinary turn.
    static func turnEligibility(
        from json: [String: Any], headers: [String: String]
    ) -> ESISDatabase.ChatTurnEligibility {
        let declared = [
            (json["metadata"] as? [String: Any])?["simigo_request_scope"] as? String,
            (json["client_metadata"] as? [String: Any])?["simigo_request_scope"] as? String,
            headers["x-simigo-request-scope"],
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .first { !$0.isEmpty }
        switch declared {
        case "internal", "internal_operation", "internal-op":
            return .internalOperation
        default:
            return .ordinary
        }
    }

    /// Env-gated provenance capture used to find a real client's per-request
    /// declaration channel. Default off. Header names are safe to record;
    /// values are limited to a non-sensitive allowlist and never include
    /// credentials, cookies, or arbitrary client metadata.
    static func traceClientProvenance(headers: [String: String]) {
        guard ProcessInfo.processInfo.environment["SIMIGO_TRACE_CLIENT_HEADERS"] == "1"
        else { return }
        func clean(_ raw: String) -> String {
            let flattened = raw
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\"", with: "'")
            return flattened.count <= 160
                ? flattened : String(flattened.prefix(160)) + "…"
        }
        let names = headers.keys.sorted().joined(separator: ",")
        let picked = ["originator", "user-agent", "x-codex-turn-metadata",
                      "x-simigo-request-scope"]
            .compactMap { name -> String? in
                guard let value = headers[name] else { return nil }
                return "\(name)=\"\(clean(value))\""
            }
            .joined(separator: " ")
        RuntimeTraceLogger.shared.trace(
            "[CLIENT] headers=\(names)" + (picked.isEmpty ? "" : " " + picked))
    }

    private func recordReuseStageGaps(
        requestID: String,
        turn: InformationTurn,
        admissionCompleted: Bool
    ) {
        guard MessageSignatureDiagnostics.enabled else { return }
        let diagnosticSessionID = MessageSignatureDiagnostics.diagnosticSessionID(turn.sessionID)
        if !admissionCompleted {
            MessageSignatureDiagnostics.recordMissing(
                stage: "B4", requestID: requestID,
                sessionID: diagnosticSessionID, reason: "answer_reuse", previousStage: "B3")
        }
        MessageSignatureDiagnostics.recordMissing(
            stage: "B5", requestID: requestID,
            sessionID: diagnosticSessionID, reason: "answer_reuse", previousStage: "B4")
        MessageSignatureDiagnostics.recordMissing(
            stage: "B6", requestID: requestID,
            sessionID: diagnosticSessionID, reason: "answer_reuse", previousStage: "B5")
    }

    static func isCurrentToolContinuation(_ messages: [JSONValue]) -> Bool {
        let tail: ArraySlice<JSONValue>
        if let lastUser = messages.lastIndex(where: { $0.object?["role"]?.string == "user" }) {
            tail = messages[(lastUser + 1)...]
        } else {
            tail = messages[...]
        }
        return tail.contains(where: { message in
            let object = message.object
            if object?["role"]?.string == "tool" { return true }
            if case .array(let calls)? = object?["tool_calls"] {
                return !calls.isEmpty
            }
            return false
        })
    }

    /// 工具续跑判定：优先用 ingress 归一化后的语义面（三面共用同一实现），
    /// 仅当该请求的形状不在 IR 最小集内（`ingress == nil`）时回落到 wire 判定。
    static func toolContinuation(
        _ messages: [JSONValue], ingress: IngressNormalization?
    ) -> Bool {
        ingress?.conversation.continuesToolExchange ?? isCurrentToolContinuation(messages)
    }

    /// Resolve the turn's information demand BEFORE generation and persist the
    /// user message. The returned messages may carry a bounded, digest-verified
    /// Information-Space context block. A stable information scope is used when
    /// the client supplies no session: it groups stored chat only and never
    /// changes the protocol execution session feeding the model runtime.
    /// 生成前读 IS 失败不再拒绝这一轮（owner 2026-12-03：受门控制就出错，门要拆）。
    ///
    /// 读不出来就没有可注入的块——退回客户端原始数组继续生成，这正是
    /// 「不满足条件时恢复完整上下文」的意思。只吞载体/需求两类错误：
    /// 参数错误（root_ids 不合法等）仍然照抛，那是客户端该修的东西。
    ///
    /// detail 用 `String(describing:)`，不是 `localizedDescription`：后者把
    /// `.sql("FOREIGN KEY constraint failed")` 压成一句 `DatabaseError error 2`，
    /// 于是 503 现场只剩一个序号，查不出是哪条语句。
    nonisolated static func prepareInformationTurnDegrading(
        _ fallback: [JSONValue],
        _ prepare: () throws -> (messages: [JSONValue], turn: InformationTurn?)
    ) throws -> (messages: [JSONValue], turn: InformationTurn?) {
        do {
            return try prepare()
        } catch let error as ESISDatabase.DatabaseError {
            RuntimeTraceLogger.shared.trace(
                "[IS_DEGRADED] reason=carrier detail=\(String(describing: error))"
                    + " action=forward_without_block")
            return (fallback, nil)
        } catch let error as ESISDatabase.InformationDemandError {
            RuntimeTraceLogger.shared.trace(
                "[IS_DEGRADED] reason=demand detail=\(String(describing: error))"
                    + " action=forward_without_block")
            return (fallback, nil)
        }
    }

    func prepareInformationTurn(
        json: [String: Any],
        headers: [String: String],
        agentId: String?,
        messages: [JSONValue],
        sessionID: String? = nil,
        queryOverride: String? = nil,
        clientIdentityID: String = ESISDatabase.ownerNamespace,
        diagnosticRequestID: String? = nil,
        toolChoice: ToolChoiceSelection? = nil,
        tools: [JSONValue]? = nil,
        toolContinuation: Bool = false
    ) throws -> (messages: [JSONValue], turn: InformationTurn?) {
        // Stage timing for the pre-generation half of a turn. Without it a slow
        // turn is indistinguishable from slow inference: the trace only records
        // the moment the context is finally injected.
        let perfT0 = DispatchTime.now()
        var perfMarks: [String] = []
        func perfMark(_ label: String) {
            let ms = DispatchTime.now().uptimeNanoseconds &- perfT0.uptimeNanoseconds
            perfMarks.append("\(label)=\(ms / 1_000_000)ms")
        }
        if json["turn_index"] != nil {
            throw MCPToolError.invalidArguments(
                "turn_index is server-owned and must not be supplied by the client")
        }
        let selectedModelID = requestedModelID(from: json) ?? modelId
        // The information need is the genuine user question, never a continuation
        // envelope. A trailing user message that is pure envelope (system-reminder
        // / user_info / environment_context with no question left after stripping)
        // is a tool-loop continuation: it carries no new demand and must not be
        // rendered into the KV prefix at the advancing tail. Retarget retrieval and
        // injection to the last genuine question, whose frozen block replays
        // byte-identical at a stable mid-chain index; the envelope stays
        // un-augmented and the prefix holds.
        // See docs/decisions/ADR_IS_RENDERING_KV_DECOUPLING_20261121.md.
        let userIndices = messages.indices.filter {
            messages[$0].object?["role"]?.string == "user"
        }
        let needIndex = userIndices.last { index in
            !InformationLoop.envelopeStripped(
                messages[index].object?["content"]?.questionText ?? "").isEmpty
        }
        let lastUser = needIndex.flatMap {
            messages[$0].object?["content"]?.questionText
        }
        let querySource = queryOverride ?? lastUser
        let rawQuery = querySource?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if MessageSignatureDiagnostics.enabled, let diagnosticRequestID, rawQuery.isEmpty {
            MessageSignatureDiagnostics.record(
                stage: "B1", requestID: diagnosticRequestID,
                sessionID: MessageSignatureDiagnostics.diagnosticSessionID(sessionID), messages: messages, previousMessages: messages,
                fields: [
                    "applied": false,
                    "reason": "no_genuine_question",
                    "need_index": needIndex.map { $0 as Any } ?? NSNull(),
                ])
        }
        guard !rawQuery.isEmpty else { return (messages, nil) }
        // Retrieval, the demand row and the reuse key all see the question, not
        // the client's per-turn envelope. Measured 2026-10-29: the envelope owned
        // every extracted term, so 30 hits were greetings and LUA sources and the
        // answer never used the information space it had just searched.
        let embeddedQuestion = Self.embeddedPrimaryQuestion(rawQuery)
        let query = InformationLoop.retrievalQuery(from: embeddedQuestion ?? rawQuery)
        let auxDeclared = try Self.auxiliaryDeclared(json: json, headers: headers)
        let db = try ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: true)
        try db.runMigrations()
        perfMark("db")

        let requestedInfoSession = sessionID
            ?? resolveExplicitSession(from: json, headers: headers)
            ?? resolveThreadId(from: json, headers: headers).map { "codex-thread:\($0)" }
            ?? Self.informationScope(agentId: agentId, messages: messages)
        let infoSession = Self.scopedClientSessionID(
            requestedInfoSession, clientIdentityID: clientIdentityID)
        let eligibility = Self.turnEligibility(from: json, headers: headers)
        if MessageSignatureDiagnostics.enabled, let diagnosticRequestID {
            let envelopeIndices = userIndices.filter { index in
                InformationLoop.envelopeStripped(
                    messages[index].object?["content"]?.messageText ?? "").isEmpty
            }
            MessageSignatureDiagnostics.record(
                stage: "B1", requestID: diagnosticRequestID,
                sessionID: MessageSignatureDiagnostics.diagnosticSessionID(infoSession), messages: messages, previousMessages: messages,
                fields: [
                    "applied": !eligibility.skipsContextAssembly,
                    "eligibility": String(describing: eligibility),
                    "information_session_fingerprint": MessageSignatureDiagnostics.fingerprint(infoSession) ?? "none",
                    "need_index": needIndex.map { $0 as Any } ?? NSNull(),
                    "envelope_indices": envelopeIndices,
                    "query_bytes": query.utf8.count,
                ])
        }
        // 内部动作不检索、也不落成会话。
        //
        // 轮次摘要、标题、记忆抽取问的不是「空间里有什么」，而是「这段文本
        // 说了什么」。实测每次照样注入 7,550 B 上下文（≈2,500 tokens，约 7 s
        // 冷预填）加 2 s 检索，全部与摘要无关；落成会话还会给每条摘要留一对
        // 假问答（实测 394 行 info-* 会话就是这么来的）。
        //
        // 判定在 `ChatTurnEligibility.skipsContextAssembly` 上，不在这一行
        // 里猜——同一个 standing 在导入路径上只有审计含义。
        if eligibility.skipsContextAssembly { return (messages, nil) }
        // A side call (suggestions, titles) can arrive on an established session id
        // with no conversation in it. As a turn its empty element set prunes every
        // digest of the session, so the next real turn resends all legs raw and moves
        // the KV prefix. It is not a turn: no number, no rows, no prune.
        let priorTurns = try db.turnLedger(sessionID: infoSession).highest
        if priorTurns > 0, Self.carriesNoConversation(messages) {
            RuntimeTraceLogger.shared.trace(
                "[SIDE_CALL] scope=\(RuntimeTraceLogger.short(infoSession))"
                    + " messages=\(messages.count) action=no_turn")
            return (messages, nil)
        }
        let declaration = Self.settlementDeclaration(from: json, headers: headers)
        Self.traceClientProvenance(headers: headers)
        // 秒表：一条 `[IS_PHASE]` 行说清这一轮的 resolve 花在哪个来源上。
        let phaseMarks = ISPhaseMarks()
        let loop = InformationLoop(database: db) { phase, ms in
            phaseMarks.items.append("\(phase)=\(ms)ms")
        }
        let producer = selectedModelID == modelId ? informationTurnProducer?() : nil
        // Exclude this demand's own footprint from the freshness snapshot: its
        // answered settlement summaries plus its own question rows and the
        // assistant output under them, answered or not (a tool loop's narration
        // is its own output, not new knowledge). New information in any other
        // session, file, or settlement remains part of the demand, so the reuse
        // gate still sees a genuinely changed scope. See answerReuseExclusions.
        let reuseExclusions = try loop.answerReuseExclusions(
            sessionID: infoSession, query: query)
        perfMark("excl")
        let rootIDs: [String]
        if let rawRootIDs = json["root_ids"] {
            guard clientIdentityID == ESISDatabase.ownerNamespace,
                  let values = rawRootIDs as? [String],
                  values.allSatisfy({ !$0.isEmpty }),
                  Set(values).count == values.count else {
                throw MCPToolError.invalidArguments(
                    "root_ids must be a unique string array in the owner IS namespace")
            }
            rootIDs = values
        } else if let rawRootID = json["root_id"] {
            guard clientIdentityID == ESISDatabase.ownerNamespace,
                  let value = rawRootID as? String, !value.isEmpty else {
                throw MCPToolError.invalidArguments(
                    "root_id must be a non-empty string in the owner IS namespace")
            }
            rootIDs = [value]
        } else {
            rootIDs = []
        }
        // The turn this block is attached to: the genuine information need, not the
        // trailing envelope. With queryOverride the caller names the question
        // explicitly, so fall back to the trailing user position; otherwise use the
        // genuine need index — a stable mid-chain position the engine already
        // committed, so the frozen block replays byte-identical and the prefix holds.
        let target = queryOverride != nil
            ? messages.lastIndex(where: { $0.object?["role"]?.string == "user" })
            : needIndex
        let turnText = target.flatMap { messages[$0].object?["content"]?.messageText } ?? query
        // The occurrence the block is rendered into. A nil target appends a new
        // message at the end, so its index is the original message count.
        let contextIndex = target ?? messages.count
        _ = Self.renderSnapshotStoreInstalled

        // The bytes this occurrence already committed, if any. Retrieval still
        // runs: a repeated question must reach generation when the space moved on
        // (ResponsesAnswerReuseHTTPTests pins that). What must NOT happen is this
        // resolve retiring the demand those committed bytes settle against.
        let held = Self.contextFreezingEnabled
            ? ISContextLedger.shared.frozenSnapshot(
                scope: infoSession, userText: turnText, index: contextIndex)
            : nil
        // A freeze may only be replayed while its demand can still be advanced.
        // A row another request retired (or one the durable store handed back
        // after it was superseded) would replay bytes that can never settle, so
        // it is dropped here and the occurrence re-earned below.
        let retained = held.flatMap { frozen -> String? in
            guard let row = try? db.informationDemand(demandID: frozen.resolution.demandID),
                  row.state == "RESOLVED" || row.state == "ADVANCED"
            else { return nil }
            return frozen.resolution.demandID
        }
        let candidateResolution = try loop.resolve(.init(
            sessionID: infoSession, clientIdentityID: clientIdentityID,
            query: query, rootIDs: rootIDs,
            includeRoots: clientIdentityID == ESISDatabase.ownerNamespace,
            includeChat: true,
            chatSessionIDs: [], excludeItemIDs: reuseExclusions, limit: 30,
            retainingDemandID: retained))
        perfMark("resolve")
        RuntimeTraceLogger.shared.trace(
            "[IS_PHASE] scope=\(RuntimeTraceLogger.short(infoSession)) "
                + phaseMarks.items.joined(separator: " "))
        var candidate = loop.contextBlock(candidateResolution)
        // The Brief is read directly from IS for every model route. MCP
        // handshake is optional; inject a bounded, source-addressable index.
        if let brief = try? db.currentProjectNote(
            kind: ESISDatabase.scopedKind("brief", scope: clientIdentityID)),
           !brief.claim.isEmpty {
            let sections = Self.parseBriefSections(brief.claim)
            var briefLines = [
                "[SimiGo Information Space Brief]",
                "note_id: \(brief.noteID)",
                "recorded_at: \(brief.recordedAt)",
                "Index only. Fetch exact text with GET /v1/simigo/brief?section=<section-number>.",
            ]
            for section in sections {
                let line = "- \(section.label) \(section.title)｜\(section.firstLine)"
                guard briefLines.joined(separator: "\n").count + line.count <= 2_200 else {
                    briefLines.append("Earlier sections omitted; retrieve them from /v1/simigo/brief.")
                    break
                }
                briefLines.append(line)
            }
            let briefBlock = briefLines.joined(separator: "\n")
            candidate = candidate.isEmpty ? briefBlock : briefBlock + "\n\n" + candidate
        }
        perfMark("render")
        var snapshot = Self.contextFreezingEnabled
            ? ISContextLedger.shared.stabilize(
                scope: infoSession, userText: turnText, index: contextIndex,
                block: candidate, resolution: candidateResolution)
            : ISContextLedger.Snapshot(
                block: candidate, resolution: candidateResolution,
                isReplay: false, candidateChanged: false)
        var refreshedFrozen = false
        if snapshot.candidateChanged || (held != nil && retained == nil) {
            // The frozen bytes no longer match what the space holds, or their
            // demand can no longer settle. Render and settle from the fresh
            // retrieval in ONE snapshot: the reuse gate, the injected context and
            // the settlement's declared demand stay mutually consistent, and the
            // next exact repeat is served from the replacement answer instead of
            // regenerating against a stale freeze.
            snapshot = ISContextLedger.shared.refresh(
                scope: infoSession, userText: turnText, index: contextIndex,
                block: candidate, resolution: candidateResolution)
            refreshedFrozen = true
        }
        perfMark("freeze")
        let context = snapshot.block
        // One readable line per turn: the landed index is the fact that decides
        // whether the committed prefix drifts — a mid-chain index sits inside
        // what the engine already rendered, `tail` does not.
        let targetIndex = target.map { String($0) } ?? "tail"
        let candidateDemandID = candidateResolution.demandID.isEmpty ? "none" : candidateResolution.demandID
        let renderedDemandID = snapshot.resolution.demandID.isEmpty
            ? "none" : snapshot.resolution.demandID
        let demandOrigin = Self.contextFreezingEnabled
            ? "rendered_snapshot" : "current_candidate"
        // 6 字符压缩（2026-11-05）：scope 与 demand 全是 32/64 位十六进制，
        // 全量只把行拉长，不增加可分辨性；两者相等时只留一份。
        let shortRenderedDemand = RuntimeTraceLogger.short(renderedDemandID)
        let shortCandidateDemand = RuntimeTraceLogger.short(candidateDemandID)
        var traceFields = [
            "[IS] contextInject scope=\(RuntimeTraceLogger.short(infoSession))",
            "index=\(targetIndex)",
            "block_index=\(contextIndex)",
            "bytes=\(context.utf8.count)",
            "candidateBytes=\(candidate.utf8.count)",
            "replay=\(snapshot.isReplay ? 1 : 0)",
            "demand=\(shortRenderedDemand)",
            "demand_origin=\(demandOrigin)"
        ]
        if refreshedFrozen { traceFields.append("frozenRefresh=1") }
        if shortCandidateDemand != shortRenderedDemand {
            traceFields.append("candidate_demand=\(shortCandidateDemand)")
        }
        if snapshot.candidateChanged { traceFields.append("frozenStale=1") }
        if eligibility == .internalOperation { traceFields.append("eligibility=internal") }
        RuntimeTraceLogger.shared.trace(traceFields.joined(separator: " "))
        RuntimeTraceLogger.shared.trace("[PERF] prepare " + perfMarks.joined(separator: " "))

        // Persist only this turn's user text, not the whole request envelope:
        // re-storing the accumulated history would make every later retrieval
        // return the same duplicated block. The row starts ineligible and is
        // promoted only when this turn's reply is committed; a declared
        // internal operation never becomes eligible at all.
        // Resolve lineage before creating the pending chat row. A failed
        // state/position read must not silently fork a new root or strand a row.
        let parent = try db.currentChatStateID(sessionID: infoSession)
        let position: Int
        if let parent {
            guard let parentPosition = try db.executionStatePosition(parent) else {
                throw ESISDatabase.DatabaseError.sql(
                    "prepareInformationTurn: parent state has no position")
            }
            let (nextPosition, overflow) = parentPosition.addingReportingOverflow(1)
            guard !overflow else {
                throw ESISDatabase.DatabaseError.sql(
                    "prepareInformationTurn: parent position overflow")
            }
            position = nextPosition
        } else {
            position = 0
        }

        // Every turn gets its own row: appendChatMessage is request-scoped.
        // The continuation adoption lookup was removed as unreachable dead code
        // (pending rows never outlive their request); see the ADR addendum.
        // Spike A: a live turn that may later be digested needs its user and
        // assistant rows joined by the ledger's request_id — the scheduler's
        // source verification refuses unpaired rows. Only ordinary turns can
        // reach the ledger, so internal bookkeeping keeps request_id NULL.
        let liveRequestID: String? =
            Self.digestPrefixSubstitutionEnabled && eligibility == .ordinary
            ? "live-\(UUID().uuidString.lowercased())" : nil
        let userMessageID = try db.appendChatMessage(
            sessionID: infoSession, role: "user", content: query,
            model: selectedModelID, createdAt: Date(), eligibility: eligibility,
            requestID: liveRequestID)
        guard userMessageID > 0 else {
            throw ESISDatabase.DatabaseError.sql(
                "prepareInformationTurn: appendChatMessage returned an invalid row ID")
        }
        // The producer fingerprint can be absent while the turn still runs
        // (e.g. an MLX snapshot whose weight identity cannot be resolved).
        // `producer?.modelIdentity ?? modelId` then recorded an EMPTY model,
        // which is why chat settlements and failed begins described the same
        // engine with different identities. Fall back to the protocol model id.
        let producerModelIdentity = producer?.modelIdentity ?? ""
        var turn = InformationTurn(
            db: db, loop: loop, sessionID: infoSession,
            clientIdentityID: clientIdentityID, query: query,
            modelID: selectedModelID,
            userMessageID: userMessageID,
            candidateResolution: candidateResolution,
            renderedResolution: snapshot.resolution,
            modelIdentity: producerModelIdentity.isEmpty ? selectedModelID : producerModelIdentity,
            identity: producer?.identity ?? .absent,
            parentStateID: parent, position: position,
            eligibility: eligibility,
            sourceIdentity: declaration.identity,
            operationKey: declaration.key,
            requestID: liveRequestID,
            auxDeclared: auxDeclared,
            transcriptAuxiliary: embeddedQuestion != nil)
        turn.consumptionContractV0Requested = Self.consumptionContractV0Enabled
            && toolChoice?.mode == ToolChoiceMode.none
            && (tools?.isEmpty ?? true)
            && !toolContinuation
        var augmented = messages
        func attach(_ block: String, at index: Int) {
            guard !block.isEmpty, var object = augmented[index].object,
                let content = object["content"]
            else { return }
            // 写回规范 .string 形态：注入点两侧（IS 冻结键 / 引擎前缀对账）
            // 必须看到同一表示，multipart 原形在此收敛。
            object["content"] = .string(content.messageText + "\n\n" + block)
            augmented[index] = .object(object)
        }
        // The block must not be re-retrieved per turn into a committed message:
        // the engine reuses its prefix only while every previously rendered
        // message stays byte-identical, and a fresh block here cost a full cold
        // prefill every turn (measured 2026-10-26/27: mode=cold, cacheHitTokens=0).
        // Older user turns already carry their frozen block in the engine's
        // ledger, so replay exactly what was committed for them.
        if Self.contextFreezingEnabled {
            let ledger = ISContextLedger.shared
            for index in augmented.indices {
                guard index != target,
                    augmented[index].object?["role"]?.string == "user",
                    let text = augmented[index].object?["content"]?.messageText,
                    let replay = ledger.frozenBlock(
                        scope: infoSession, userText: text, index: index)
                else { continue }
                attach(replay, at: index)
            }
        }
        if let target {
            attach(context, at: target)
        } else if !context.isEmpty {
            augmented.append(
                .object(["role": .string("user"), "content": .string(context)]))
        }
        if MessageSignatureDiagnostics.enabled, let diagnosticRequestID {
            MessageSignatureDiagnostics.record(
                stage: "B2", requestID: diagnosticRequestID,
                sessionID: MessageSignatureDiagnostics.diagnosticSessionID(infoSession), messages: augmented, previousMessages: messages,
                fields: [
                    "information_session_fingerprint": MessageSignatureDiagnostics.fingerprint(infoSession) ?? "none",
                    "applied": !context.isEmpty,
                    "target_index": target.map { $0 as Any } ?? NSNull(),
                    "context_index": contextIndex,
                    "context_bytes": context.utf8.count,
                    "replay": snapshot.isReplay,
                    "frozen_refresh": refreshedFrozen,
                    "demand_fingerprint": MessageSignatureDiagnostics.fingerprint(
                        snapshot.resolution.demandID) ?? "none",
                    "candidate_demand_fingerprint": MessageSignatureDiagnostics.fingerprint(
                        candidateResolution.demandID) ?? "none",
                ])
        }
        // Spike A: the digest chain replaces the settled history only after the
        // ordinary rendering is complete, so every existing attachment (frozen
        // replay, current context block) is either kept in the frontier slice or
        // deliberately discarded with the history it belonged to.
        let diagnosticsEnabled = MessageSignatureDiagnostics.enabled
            && diagnosticRequestID != nil
        let diagnosticPreSubstitution = diagnosticsEnabled ? augmented : nil
        var substitutionAttempted = false
        var substitutionReturned = false
        var substitutionChanged = false
        var substitutionFailed = false
        let consumptionNeedSuffixCount = needIndex.map { augmented.count - $0 }
        if Self.digestPrefixSubstitutionEnabled, let needIndex {
            // Carry the pre-substitution snapshot so the handler can refresh
            // coverage after admission (the previous turn's warm digest lands
            // while this request waits for the permit).
            turn.presubstitution = PresubstitutionRender(
                original: messages, augmented: augmented, needIndex: needIndex)
            if diagnosticsEnabled { substitutionAttempted = true }
            do {
                let rendered = try digestSubstitutedMessages(
                    db: db, sessionID: infoSession,
                    original: messages, messages: augmented, needIndex: needIndex,
                    declaredDefaultKeep: selectedModelID == modelId
                        ? digestCompactionDefaultKeep : 2,
                    model: selectedModelID,
                    windowTokens: ModelContextWindow.tokens(for: selectedModelID))
                if let substituted = rendered {
                    RuntimeTraceLogger.shared.trace(
                        "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(infoSession)) "
                            + "substituted=1 messages=\(substituted.count)")
                    if diagnosticsEnabled {
                        substitutionReturned = true
                        substitutionChanged = substituted != augmented
                    }
                    augmented = substituted
                }
            } catch {
                if diagnosticsEnabled { substitutionFailed = true }
            }
        }
        if turn.consumptionContractV0Requested, let consumptionNeedSuffixCount {
            let renderedNeedIndex = augmented.count - consumptionNeedSuffixCount
            augmented = Self.consumptionContractV0Messages(
                augmented, needIndex: renderedNeedIndex)
        }
        if diagnosticsEnabled, let diagnosticRequestID,
           let diagnosticPreSubstitution {
            MessageSignatureDiagnostics.record(
                stage: "B3", requestID: diagnosticRequestID,
                sessionID: MessageSignatureDiagnostics.diagnosticSessionID(infoSession), messages: augmented,
                previousMessages: diagnosticPreSubstitution,
                fields: [
                    "enabled": Self.digestPrefixSubstitutionEnabled,
                    "attempted": substitutionAttempted,
                    "render_returned": substitutionReturned,
                    "applied": substitutionChanged,
                    "render_error": substitutionFailed,
                    "need_index": needIndex.map { $0 as Any } ?? NSNull(),
                ])
        }
        return (augmented, turn)
    }

    /// Fix 1 (build19 acceptance, owner 2026-11-23): the rendering gate runs
    /// BEFORE admission, so it freezes about one warm-write early — the previous
    /// turn's digest lands while this request waits for the permit, leaving a
    /// one-turn raw tail (covered = anchored-1). That raw→digest flip one turn
    /// late rewires the committed prefix and cost a cold rebuild every turn
    /// (real session 174f54: prefixDiff index 32, raw 3813B → digest 258B,
    /// cacheEff 0.00, 37–40k tok / 45–76s and climbing). Re-run the SAME gate
    /// once the permit is held — by then the previous warm write has landed —
    /// reading fresh coverage from ISContextLedger memory. Fail-open: any gate
    /// failure keeps the frozen render. No re-render: the pre-substitution
    /// snapshot (IS blocks already attached) rides on the turn.
    func refreshedDigestMessages(
        _ turn: InformationTurn, fallback: [JSONValue]
    ) -> [JSONValue] {
        guard Self.digestPrefixSubstitutionEnabled,
              let presub = turn.presubstitution else { return fallback }
        guard let refreshed = try? digestSubstitutedMessages(
            db: turn.db, sessionID: turn.sessionID,
            original: presub.original, messages: presub.augmented,
            needIndex: presub.needIndex,
            declaredDefaultKeep: turn.modelID == modelId
                ? digestCompactionDefaultKeep : 2,
            // 准入后的重算不是一次新请求：客户端数组与刚才那次逐字节相同，
            // 探针只记一次（记两次会让「请求数」翻倍，读数按请求数说话）。
            recordShape: false, model: turn.modelID,
            windowTokens: ModelContextWindow.tokens(for: turn.modelID)) else { return fallback }
        RuntimeTraceLogger.shared.trace(
            "[DIGEST_REFRESH] session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                + "messages=\(fallback.count)->\(refreshed.count)")
        if turn.consumptionContractV0Requested {
            let needSuffixCount = presub.augmented.count - presub.needIndex
            let renderedNeedIndex = refreshed.count - needSuffixCount
            return Self.consumptionContractV0Messages(
                refreshed, needIndex: renderedNeedIndex)
        }
        return refreshed
    }

    /// Build the machine transcript from IS rather than trusting the Agent's
    /// mutable history carrier. This path is used when the client transcript can
    /// no longer be anchored (for example after Agent-side compaction). Settled
    /// history is reconstructed exclusively from the IS ledger; the client's
    /// array keeps its own shape — the index rides on the current question and
    /// the unanchorable history is folded to a pointer in place, never deleted
    /// or joined by inserted messages.
    ///
    /// The dense chain is accepted only as a contiguous prefix whose turns still
    /// have readable source rows and durable digest rows. Older covered digests
    /// become one bounded sparse Brief; the most recent turns remain dense.
    /// Missing/invalid IS coverage never falls back to the Agent's old history:
    /// it returns the current request without unverified historical text.
    private func digestISOnlyBaseline(
        db: ESISDatabase,
        sessionID: String,
        messages: [JSONValue],
        needIndex: Int,
        reason: String
    ) -> [JSONValue] {
        guard messages.indices.contains(needIndex) else { return messages }

        // Count-preserving. This path used to emit
        // `preamble + indexMessages + currentTail`, so it renumbered the
        // client's own array whenever it dropped history or added an index
        // message (measured on real qoder traffic 2026-12-01:
        // `messages=4->5`, and `kept` would have been the renderer's count, not
        // the client's). The array now keeps its shape: the index rides on the
        // current question, and history this path cannot anchor is folded to a
        // one-line pointer in place instead of being deleted.
        func foldedInPlace(_ indexText: String) -> [JSONValue] {
            var out = messages
            if !indexText.isEmpty, var need = out[needIndex].object,
               need["role"]?.string == "user" {
                let body = need["content"]?.string ?? ""
                need["content"] = .string(indexText + "\n\n" + body)
                out[needIndex] = .object(need)
            }
            for index in 0..<needIndex {
                guard var element = out[index].object else { continue }
                let role = element["role"]?.string
                guard role != "system", role != "developer" else { continue }
                element["content"] = .string("[History folded into the IS index]")
                out[index] = .object(element)
            }
            return out
        }

        do {
            let ledger = try db.turnLedger(sessionID: sessionID)
            guard ledger.highest > 0 else {
                RuntimeTraceLogger.shared.trace(
                    "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                        + "mode=is_only reason=\(reason) ledger=0 covered=0 history_kept=1")
                return messages
            }

            // turnSourceHashes is read from IS-owned chat rows and content-addressed
            // objects. It is deliberately NOT compared with the Agent's messages.
            let sourceHashes = try db.turnSourceHashes(sessionID: sessionID)
            let rows = try db.recentTurnDigests(
                sessionID: sessionID, limit: ledger.highest)
            let digestByIndex = Dictionary(
                uniqueKeysWithValues: rows.map { ($0.turnIndex, $0) })

            var covered = 0
            for index in 1...ledger.highest {
                // A no-reply round's digest is empty on purpose (owner
                // 2026-12-01) and still covers its turn; only a missing digest
                // row ends the contiguous prefix.
                guard sourceHashes[index] != nil, digestByIndex[index] != nil
                else { break }
                covered = index
            }

            let ordered: [(turnIndex: Int, digest: String)] = covered > 0
                ? (1...covered).map { index in
                    (turnIndex: index, digest: digestByIndex[index]!.digest)
                }
                : []

            // Keep a small dense window of turns; everything older is represented
            // by the bounded sparse Brief. The window is its own knob now — the
            // checkpoint interval follows the model's context, not this display
            // choice (owner 2026-12-03: 拆掉 8 轮/6000 字符的门).
            let denseKeep = min(
                covered, max(1, RuntimeTuning.digestCompactionDenseRecent))
            let briefCount = max(0, covered - denseKeep)
            var indexMessages: [JSONValue] = []

            if briefCount > 0 {
                let older = Array(ordered.prefix(briefCount)).filter {
                    !$0.digest.isEmpty
                }
                if !older.isEmpty {
                    let brief = DigestPrefixCompaction.brief(
                        older,
                        budgetChars: max(256, RuntimeTuning.digestCompactionBudgetChars))
                    indexMessages.append(.object([
                        "role": .string("user"),
                        "content": .string(
                            "[IS Brief sparse index t1..t\(briefCount)] \(brief)")
                    ]))
                }
            }

            if covered > briefCount {
                for item in ordered.dropFirst(briefCount) where !item.digest.isEmpty {
                    indexMessages.append(.object([
                        "role": .string("user"),
                        "content": .string(
                            "[IS Digest t\(item.turnIndex) dense index] \(item.digest)")
                    ]))
                }
            }

            for item in ordered {
                ISContextLedger.shared.rememberDigest(
                    scope: sessionID, turnIndex: item.turnIndex, digest: item.digest)
            }

            // 折了多少条是**实測**，不是声明：这个函数过去的日志无条件写
            // `history_folded=1`，而 Qoder 那种「一条 user 在 1 号位、后面全是
            // 工具腿」的数组，可折区间只有 system，实际折 0 条——日志却说折了
            // 1（2026-12-03 23:18 实测 session 0e124ca9：substituted=1 而
            // prompt_shapes.replaced=0）。读数要能当证据，就得数出来。
            let foldableCount = (0..<needIndex).filter { index in
                guard let role = messages[index].object?["role"]?.string else {
                    return false
                }
                return role != "system" && role != "developer"
            }.count
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                    + "mode=is_only reason=\(reason) ledger=\(ledger.highest) "
                    + "covered=\(covered) brief=\(briefCount) dense=\(max(0, covered - briefCount)) "
                    + "history_folded=\(foldableCount)")

            // Do not copy Agent user/assistant/tool history into the machine prompt.
            // The current user input (including its freshly rendered IS context)
            // and any immediately following tool-loop tail remain intact.
            let indexText = indexMessages
                .compactMap { $0.object?["content"]?.string }
                .joined(separator: "\n\n")
            // 空摘要不获得覆盖资格 (owner 2026-12-01): a round with no reply
            // carries the empty digest on purpose, so a ledger made only of
            // such rounds yields no index text at all. Folding the client's
            // history to a bare pointer then deletes the only thing left —
            // measured on session 01a230 2026-12-01 13:51: ledger=1 covered=1
            // with digest='' and every message became "[History folded into
            // the IS index]", so the next round answered from nothing. With no
            // index to substitute there is nothing to substitute *with*: hand
            // the array back untouched (fail-open, never delete).
            guard !indexText.isEmpty else {
                RuntimeTraceLogger.shared.trace(
                    "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                        + "mode=is_only reason=\(reason) ledger=\(ledger.highest) "
                        + "covered=\(covered) no_index=1 history_kept=1")
                return messages
            }
            return foldedInPlace(indexText)
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                    + "mode=is_only reason=\(reason) read_failed=1 "
                    + "history_kept=1 error=\(error)")
            return messages
        }
    }

    /// 只换文本，不动结构：`string` 直接换；纯文本 parts 合并成一段（元素数、
    /// role、tool_calls、位置都不变，渲染仍确定）；含非文本 part 的元素不换。
    static func substitutingElementText(
        _ message: JSONValue, with digest: String
    ) -> JSONValue? {
        guard var object = message.object, let content = object["content"] else {
            return nil
        }
        switch content {
        case .string:
            object["content"] = .string(digest)
            return .object(object)
        case .array(let parts):
            var head: [String: JSONValue]?
            for part in parts {
                guard let item = part.object else { return nil }
                if let type = item["type"]?.string, type != "text" { return nil }
                guard item["text"]?.string != nil else { return nil }
                if head == nil { head = item }
            }
            guard var first = head else { return nil }
            first["text"] = .string(digest)
            object["content"] = .array([.object(first)])
            return .object(object)
        default:
            return nil
        }
    }

    /// 元素键替换（owner 2026-12-02）。一个 assistant/tool 元素一条机械摘要，
    /// 键是 `sha256(role + 0x1e + sha256(text))`：客户端重发同一元素字节不变，
    /// 键与摘要都不变，所以替换本身就是前缀稳定的一部分，而不是它的例外。
    ///
    /// 问句与 system 永不改写（它们是锚点和稳定前缀）。当前问句之后的腿按
    /// 「见过才换」处理（owner 2026-12-03）：一条结果第一次进来必须是生字节
    /// ——模型要读它才知道下一步做什么；它第二次随数组进来时上一轮已经算过
    /// 摘要，才换成摘要。于是每条腿恰好被读一次生的、之后一直被读摘要。
    /// 短元素原样返回（恒等摘要），因此「元素数 == 摘要数」按构造成立。
    static func elementKey(role: String, textSHA256: String) -> String {
        TurnDigestText.sourceSHA256(role + "\u{1e}" + textSHA256)
    }

    /// 本请求里真有摘要资格的元素键：assistant/tool、文本非空。与渲染路径
    /// 用同一套键，两边不可能算出两套。
    static func elementKeys(in messages: [JSONValue]) -> Set<String> {
        var keys: Set<String> = []
        for message in messages {
            guard let role = message.object?["role"]?.string,
                  role == "assistant" || role == "tool" else { continue }
            let text = message.object?["content"]?.messageText ?? ""
            guard !text.isEmpty else { continue }
            keys.insert(elementKey(
                role: role, textSHA256: TurnDigestText.sourceSHA256(text)))
        }
        return keys
    }

    /// 探针用的角色计数：只数形状，不碰内容。
    static func roleCounts(in messages: [JSONValue]) -> [String: Int] {
        Dictionary(
            grouping: messages.compactMap { $0.object?["role"]?.string },
            by: { $0 }
        ).mapValues(\.count)
    }

    /// 这一请求里所有的「腿」：带正文的 assistant/tool 元素，以及 chat wire 上
    /// 挂在 assistant 消息里的 tool_calls。
    ///
    /// 与折叠无关——腿进没进来、属于哪次调用，是请求本身的事实（owner
    /// 2026-12-03）。不折叠也登记，于是易失表能回答「这一腿带了什么、结果
    /// 正文的实物是哪个 sha」，而不是只记得曾经折过的东西。
    static func elementLegs(in messages: [JSONValue]) -> [ESISDatabase.ElementLeg] {
        var legs: [ESISDatabase.ElementLeg] = []
        for message in messages {
            let object = message.object
            if case .array(let calls)? = object?["tool_calls"] {
                for call in calls {
                    let function = call.object?["function"]?.object
                    let arguments = function?["arguments"]?.string ?? ""
                    guard !arguments.isEmpty else { continue }
                    let sha = TurnDigestText.sourceSHA256(arguments)
                    let digest = TurnDigestText.elementDigest(
                        role: "assistant", text: arguments)
                    legs.append(ESISDatabase.ElementLeg(
                        key: elementKey(role: "assistant", textSHA256: sha),
                        role: "assistant", kind: "tool_call",
                        textSHA256: sha, digest: digest,
                        bytesIn: arguments.count, bytesOut: digest.count,
                        callID: call.object?["id"]?.string,
                        name: function?["name"]?.string))
                }
            }
            guard let role = object?["role"]?.string,
                  role == "assistant" || role == "tool" else { continue }
            let text = object?["content"]?.messageText ?? ""
            guard !text.isEmpty else { continue }
            let sha = TurnDigestText.sourceSHA256(text)
            let digest = TurnDigestText.elementDigest(role: role, text: text)
            legs.append(ESISDatabase.ElementLeg(
                key: elementKey(role: role, textSHA256: sha),
                role: role, kind: role == "tool" ? "tool_result" : "message",
                textSHA256: sha, digest: digest,
                bytesIn: text.count, bytesOut: digest.count,
                callID: object?["call_id"]?.string
                    ?? object?["tool_call_id"]?.string,
                name: object?["name"]?.string))
        }
        return legs
    }

    func elementSubstitutedMessages(
        db: ESISDatabase, sessionID: String,
        original: [JSONValue], messages: [JSONValue],
        needIndex: Int, from trunkEnd: Int, recordShape: Bool = true,
        model: String? = nil,
        observation: VolatileElementSessions.Observation? = nil,
        firstUserSHA: String = "",
        windowTokens: Int? = nil
    ) throws -> [JSONValue]? {
        let start = max(0, trunkEnd)
        let end = min(needIndex, min(original.count, messages.count))
        // 元素摘要的生命周期跟着客户端数组走（owner 2026-12-03）：agent 给出
        // 结论时往往不再重发中间工具轮，留在表里的行再没有渲染会引用。这里按
        // 「本请求里真有的键」清一遍，并把消失量作为实测读数写进 trace——
        // 这就是「多轮工具调用结束时 prompt 是否突变」的探针，不是判据。
        let liveKeys = Self.elementKeys(in: original)
        // 摘要表在「登记本请求的腿」之前读一次（owner 2026-12-03）。
        //
        // 登记会顺带把这批腿的机械摘要写进去，所以登记之后再读，就分不出
        // 「这条腿上一请求就在」和「这条腿这一请求才来」——那是「见过才换」
        // 的唯一依据。快照必须先取：快照里有的，说明上一请求已经把生字节
        // 送过一遍，可以换；快照里没有的，这一请求原样发出去，只登记。
        let knownAtEntry = try db.elementDigests(sessionID: sessionID)
        // 腿先登记（不折叠也登记）：这一请求里有哪些工具调用与结果、各自属于
        // 哪次调用、结果正文的 sha 是什么。登记不改变发出去的字节。
        let legs = Self.elementLegs(in: original)
        if !legs.isEmpty {
            // 登记失败不能是静默的（实测 2026-12-03：qoder 会话一张腿都没落进来，
            // `try?` 把原因吞了，读日志的人只看到「没登记」）。读数不是判据，
            // 只把失败说出来。
            do {
                try db.storeElementLegs(sessionID: sessionID, legs: legs)
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[ELEMENT_LEGS] session=\(RuntimeTraceLogger.short(sessionID))"
                        + " store_failed legs=\(legs.count) error=\(error)")
            }
        }
        let legKeys = Set(legs.map(\.key))
        let dropped = (try? db.pruneElementDigests(
            sessionID: sessionID,
            keeping: (observation?.firstUserChanged ?? false)
                ? [] : liveKeys.union(legKeys))) ?? 0
        let roleCounts = Self.roleCounts(in: original)
        let window: (start: Int, end: Int)? = start < end ? (start, end) : nil
        var knownCount = 0
        func emitShape(replaced: Int) {
            guard recordShape else { return }
            PromptShapeProbe.record(
                db: db, session: sessionID,
                model: model,
                messages: original.map { $0.toAny() },
                roles: roleCounts,
                liveKeys: liveKeys,
                known: knownCount,
                dropped: dropped,
                replaced: replaced,
                window: window,
                firstUser: firstUserSHA,
                previousKeys: observation?.previousKeys,
                reset: observation?.firstUserChanged ?? false,
                windowTokens: windowTokens)
        }
        RuntimeTraceLogger.shared.trace(
            "[PROMPT_SHAPE] session=\(RuntimeTraceLogger.short(sessionID))"
                + " messages=\(original.count) live_elements=\(liveKeys.count)"
                + " dropped=\(dropped)")
        // 离窗口还有多远：按 digest 替换后的字符数算（owner 2026-12-03，
        // 云端 1M）。这里只报读数，压缩动作仍跟着 agent 自己的边界走。
        if let windowTokens {
            let chars = original.reduce(0) {
                $0 + ($1.object?["content"]?.messageText.count ?? 0)
            }
            let percent = Double(chars) / (Double(windowTokens) * 2.0) * 100
            let vanished = observation?.previousKeys
                .map { $0.subtracting(liveKeys).count } ?? 0
            let agentCompacted = vanished > 0
                && !(observation?.firstUserChanged ?? false)
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_BOUNDARY] session=\(RuntimeTraceLogger.short(sessionID))"
                    + " chars=\(chars) window=\(windowTokens)"
                    + String(format: " pct=%.2f", percent)
                    + " agent_compacted=\(agentCompacted ? 1 : 0)"
                    + " elem_dropped=\(vanished)")
        }
        // 历史段没有可折的元素时（单问句会话：区间里只有 system），不早退。
        // 折叠与「问句之后的腿」是两件事：历史段为空，本请求照样有可换的腿。
        // 实测 2026-12-03 qoder：一条腿都没换，就是这个早退把尾部循环关掉了。
        // 折叠区间内的元素不受「见过才换」限制：它们在自己的那一轮已经以生
        // 字节送达过，所以这里能算就直接换。表里的摘要优先（它才是上一请求
        // 真正发出去的那串字节），本次新算的摘要只用于本请求里首次出现的元素。
        var known = knownAtEntry
        knownCount = known.count
        var fresh: [(key: String, role: String, textSHA256: String,
                     digest: String, bytesIn: Int, bytesOut: Int)] = []
        var out = messages
        var elements = 0
        var replaced = 0
        var bytesIn = 0
        var bytesOut = 0
        var legElements = 0
        var legsReplaced = 0
        var legsBytesIn = 0
        var legsBytesOut = 0
        // max(start, end)：区间空时不崩；start 恒 <= end，这一层只是兜底。
        for index in start..<max(start, end) {
            guard let role = original[index].object?["role"]?.string,
                  role == "assistant" || role == "tool" else { continue }
            let text = original[index].object?["content"]?.messageText ?? ""
            guard !text.isEmpty else { continue }
            elements += 1
            let textSHA = TurnDigestText.sourceSHA256(text)
            let key = Self.elementKey(role: role, textSHA256: textSHA)
            let digest: String
            if let existing = known[key] {
                digest = existing
            } else {
                digest = TurnDigestText.elementDigest(role: role, text: text)
                known[key] = digest
                fresh.append((key, role, textSHA, digest, text.count, digest.count))
            }
            // 渲染数组与客户端数组在这一段必须同字节，否则键对不上实物：不换。
            //
            // 判据只留结构性两条（owner 2026-12-03 拆门）：同字节、摘要非空且与
            // 原文有差异。摘要算多长、省不省得值，不归替换循环判——机械摘要确
            // 定性、毫秒级、零模型调用，哪怕只少一个字节也是白得的。「必须真缩
            // 短」（`digest.count < 折叠后字数`）是自设的门，已拆。
            guard (out[index].object?["content"]?.messageText ?? "") == text,
                  !digest.isEmpty, digest != text,
                  let rewritten = Self.substitutingElementText(out[index], with: digest)
            else { continue }
            out[index] = rewritten
            replaced += 1
            bytesIn += text.count
            bytesOut += digest.count
        }
        if !fresh.isEmpty {
            try? db.storeElementDigests(sessionID: sessionID, rows: fresh)
        }
        // 当前问句之后的腿（owner 2026-12-03：这是大头的生字节）。
        //
        // 与折叠区间同一套键、同一张易失表，只多一条时序判据：上一请求已经
        // 有这条摘要才换。没见过的这一轮原样进数组，并把它的摘要算好存下，
        // 下一请求它就在 `knownAtEntry` 里了。于是前缀里除了新生的那几条腿，
        // 其余每个字节都与上一请求相同。
        var tailFresh: [(key: String, role: String, textSHA256: String,
                         digest: String, bytesIn: Int, bytesOut: Int)] = []
        for index in end..<original.count {
            guard let role = original[index].object?["role"]?.string,
                  role == "assistant" || role == "tool" else { continue }
            let text = original[index].object?["content"]?.messageText ?? ""
            guard !text.isEmpty else { continue }
            legElements += 1
            let textSHA = TurnDigestText.sourceSHA256(text)
            let key = Self.elementKey(role: role, textSHA256: textSHA)
            guard let digest = knownAtEntry[key] else {
                let digest = TurnDigestText.elementDigest(role: role, text: text)
                if !digest.isEmpty {
                    tailFresh.append(
                        (key, role, textSHA, digest, text.count, digest.count))
                }
                continue
            }
            guard (out[index].object?["content"]?.messageText ?? "") == text,
                  !digest.isEmpty, digest != text,
                  let rewritten = Self.substitutingElementText(out[index], with: digest)
            else { continue }
            out[index] = rewritten
            replaced += 1
            legsReplaced += 1
            bytesIn += text.count
            bytesOut += digest.count
            legsBytesIn += text.count
            legsBytesOut += digest.count
        }
        if !tailFresh.isEmpty {
            try? db.storeElementDigests(sessionID: sessionID, rows: tailFresh)
        }
        guard replaced > 0 else {
            // 一个都没换也要说出来（本文件既有的口径：no more silent nil）。
            // 否则读日志的人只看到 gate 落到下一条路径，分不清「没有可折的元素」
            // 和「元素都对不上实物」。
            emitShape(replaced: 0)
            RuntimeTraceLogger.shared.trace(
                "[ELEMENT_PREFIX] session=\(RuntimeTraceLogger.short(sessionID))"
                    + " elements=\(elements) replaced=0"
                    + " legs=\(legElements) legs_replaced=0"
                    + " reason=no_foldable_element action=keep_client_bytes")
            return nil
        }
        emitShape(replaced: replaced)
        RuntimeTraceLogger.shared.trace(
            "[ELEMENT_PREFIX] session=\(RuntimeTraceLogger.short(sessionID))"
                + " elements=\(elements) replaced=\(replaced)"
                + " bytes_in=\(bytesIn) bytes_out=\(bytesOut)")
        // 腿单独一行：这是「本轮工具轮的结论进了 prompt、原文没进」的实测读数，
        // 与历史段的替换分开记，读的人不必自己相减。
        if legElements > 0 {
            RuntimeTraceLogger.shared.trace(
                "[LEG_PREFIX] session=\(RuntimeTraceLogger.short(sessionID))"
                    + " legs=\(legElements) replaced=\(legsReplaced)"
                    + " fresh=\(tailFresh.count)"
                    + " bytes_in=\(legsBytesIn) bytes_out=\(legsBytesOut)")
        }
        // 前缀稳定性的读数不能因为换了替换口径就消失：这里给出与
        // `DIGEST_SPAN` 同一含义的两个哈希。prefix 段是客户端字节原样，
        // 连续请求必须同 sha；body 段是本请求改写后的结果，元素摘要确定，
        // 所以同一份历史也必须同 sha——它变了就说明替换不稳定。
        let prefixTexts = out[..<start].compactMap { $0.object?["content"]?.messageText }
        let bodyTexts = out[start..<end].compactMap { $0.object?["content"]?.messageText }
        RuntimeTraceLogger.shared.trace(
            "[ELEMENT_SPAN] session=\(RuntimeTraceLogger.short(sessionID))"
                + " prefix_messages=\(prefixTexts.count)"
                + " prefix_chars=\(prefixTexts.reduce(0) { $0 + $1.count })"
                + " prefix_sha="
                + TurnDigestText.sourceSHA256(prefixTexts.joined(separator: "\u{1e}")).prefix(16)
                + " span_messages=\(bodyTexts.count)"
                + " span_chars=\(bodyTexts.reduce(0) { $0 + $1.count })"
                + " body_sha="
                + TurnDigestText.sourceSHA256(bodyTexts.joined(separator: "\u{1e}")).prefix(16))
        return out
    }

    /// Spike A design B: render the history segment (between the leading trunk
    /// and the current genuine question) as the session's settled digest chain,
    /// one user message per turn in turn_index order. Storage rows are never
    /// touched — this only rebuilds the rendered array the engine prefills.
    ///
    /// Identity-anchored gate (owner 2026-11-23, real-client recheck 002e68):
    /// each settled ledger turn is anchored to its real user message by the
    /// question-text SHA-256 — the same canonical text settle stored
    /// (retrievalQuery == envelopeStripped for a genuine question) and the
    /// scheduler hashes. Position counting let client noise user messages
    /// inflate the genuine count and silently wedged the gate shut for 21
    /// straight turns with a complete ledger and 21/21 digests. Anchored turns
    /// must form exactly t1..tk in array order; unmatched messages (client
    /// noise, an unsettled head turn, a settle still in flight) are not counted.
    /// They ride along inside their turn segment when it is substituted (whole
    /// turn substitution, owner Q2 ruling: tools are not conclusions) or stay
    /// raw in the kept tail / head. Substitution starts at the first ANCHORED
    /// turn, so an unsettled head (e.g. a task briefing that never settles)
    /// keeps its original text. Every gate decision traces its reason — no
    /// more silent nil.
    ///
    /// Reuse-run folding (real zcode session 174f54, 2026-11-23): an ES
    /// zero-call reuse of a retried question commits a second ledger turn with
    /// the SAME question and answer while the client shows the question once.
    /// Consecutive identical-Q+A turns collapse to one effective run so the
    /// anchor sequence stays contiguous; the run renders its head's digest and
    /// needs every constituent's digest row to count as covered. A repeat with
    /// a different answer is a distinct run (stays raw when unanchored); a
    /// non-consecutive repeat still fails closed (anti-masquerade).
    ///
    /// Count guard: k == runCount, or k == runCount - 1 with the lagging
    /// genuine turn VISIBLE after the anchored prefix (the immediately previous
    /// settle still in flight — exp-2 2026-11-23 one-behind RAW loop). A run
    /// with no question in the array and no visible lagging turn
    /// (truncated/mixed/external history) fails closed: digests never map onto
    /// the wrong questions.
    ///
    /// Bounded fail-open (h100 E2 evidence, 2026-11-22): substitute the longest
    /// CONTIGUOUS covered prefix t1..tk (capped at the anchored count) and keep
    /// the remaining turns raw. A digest coverage lag now costs O(lag window),
    /// not the O(depth) full-text re-render that hit the ctx wall at ~40 turns
    /// (36.6k→129.9k tok, tps 5.7). k==0 = full fail-open (original text);
    /// k==N = byte-identical full substitution. Kept turns retain their frozen
    /// IS blocks; occurrence keys are pre-substitution indices, so partial keeps
    /// do not shift them. The raw↔digest boundary still rewires committed bytes
    /// once per transition (engine message-prefix reuse miss) — bounding THAT
    /// cost is the token-level prefix-reuse ADR's job, not this rendering gate's.
    // internal（不是 private）：测试要能直接喂一条「数组里没有历史」的请求，
    // 证明这条路径也按数组回收摘要，而不是只在元素路径上回收。
    func digestSubstitutedMessages(
        db: ESISDatabase, sessionID: String,
        original: [JSONValue], messages: [JSONValue], needIndex: Int,
        declaredDefaultKeep: Int? = nil, recordShape: Bool = true,
        model: String? = nil, windowTokens: Int? = nil
    ) throws -> [JSONValue]? {
        // Anchoring reads the ORIGINAL client array: settle stored the question
        // from that same pre-injection text, while `messages` (the rendering
        // array) carries attached IS blocks whose bytes are not part of the
        // question hash. Indices below trunkEnd..<needIndex are identical in
        // both arrays — attach only rewrites user content in place.
        let trunkEnd = original.indices.first {
            original[$0].object?["role"]?.string == "user"
        } ?? needIndex
        // 易失记录的生死只看一件事（owner 2026-12-03）：首个 user 问句还对不对得上。
        // 对不上就是另一段对话，整表作废；对得上就按「数组里还有没有」逐条回收。
        // 不造窗口 ID：窗口是我们编的，首个问句是客户端真发来的。
        let firstUserSHA = VolatileElementSessions.firstUserSHA(in: original)
        let observation = VolatileElementSessions.note(
            session: sessionID, firstUserSHA: firstUserSHA,
            liveKeys: Self.elementKeys(in: original))
        // 元素键替换（owner 2026-12-02）：每个 assistant/tool 元素各自一条机械
        // 摘要，账与摘要一一对应。它只依赖「本请求数组里有什么」，跟历史段能
        // 不能折无关——所以排在「有没有可锚定历史」之前。单问句会话
        // （trunkEnd == needIndex）历史段没有可折的元素，但问句之后的腿照样要
        // 换；这是「每个工具轮的小结论各带一条摘要进数组」的唯一路径。实测
        // 2026-12-03 qoder：这层顺序把腿路径整条关掉，32 次请求 replaced 全 0。
        // 一个都换不掉时返回 nil，由下面的问句折段路径接手（fail-open，两套
        // 不会同时改写同一请求）。
        if let byElement = try elementSubstitutedMessages(
            db: db, sessionID: sessionID,
            original: original, messages: messages,
            needIndex: needIndex, from: trunkEnd,
            recordShape: recordShape, model: model,
            observation: observation, firstUserSHA: firstUserSHA,
            windowTokens: windowTokens) {
            return byElement
        }
        // 走到这里说明本请求没有任何可换的元素：腿登记、回收、探针都已由
        // 上面那次调用做完（含 replaced 读数），这里只决定历史段怎么渲染。
        guard trunkEnd < needIndex else {
            return digestISOnlyBaseline(
                db: db, sessionID: sessionID, messages: messages,
                needIndex: needIndex, reason: "no_anchorable_client_history")
        }
        let ledger = try db.turnLedger(sessionID: sessionID)
        func gateFail(_ reason: String) -> [JSONValue]? {
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                    + "gate=0 reason=\(reason) ledger=\(ledger.highest) "
                    + "action=keep_original")
            return nil
        }
        guard ledger.highest > 0 else { return gateFail("empty_ledger") }
        guard ledger.missing.isEmpty else { return gateFail("ledger_gap") }
        // Anchor table over EFFECTIVE runs. Consecutive ledger turns with an
        // identical question AND answer are one round seen twice: an ES
        // zero-call reuse of a retried question (`IS_REUSE model_calls=0`)
        // commits a second ledger turn while the client may show the question
        // only once (zcode retry dedup, real session 174f54 2026-11-23). Folding
        // provably identical rounds loses no information and un-wedges the gate;
        // a repeat with a DIFFERENT answer is a distinct run (handled by the
        // dedup merge below when the client collapses it). A NON-consecutive
        // repeat keeps its earliest run so a later repeat cannot masquerade as
        // an earlier one — the sequence guard below still fails closed on that
        // duplicate.
        var turnByHash: [String: Int] = [:]   // question hash -> earliest run head
        var runHeads: [Int] = []              // run head ledger indices, in order
        var runMembers: [Int: [Int]] = [:]    // run head -> constituent ledger turns
        var runQuestion: [Int: String] = [:]  // run head -> question hash
        var prevQuestion: String?
        var prevAnswer: String?
        // A round that got no reply is not a run. There is nothing to absorb
        // into a digest and nothing the client can anchor: it exists only as a
        // slot that renders as nothing. Counting it as a run would demand an
        // anchor for a reply that never existed, and wedge the gate shut for
        // the whole session the moment a generation was cancelled.
        let noReplyAnswer = TurnDigestText.sourceSHA256("")
        var noReplyTurns = 0
        for (turnIndex, hash) in try db.turnSourceHashes(sessionID: sessionID)
            .sorted(by: { $0.key < $1.key }) {
            if hash.answer == noReplyAnswer {
                noReplyTurns += 1
                continue
            }
            if hash.question == prevQuestion && hash.answer == prevAnswer,
               let head = runHeads.last {
                runMembers[head]!.append(turnIndex)
            } else {
                runHeads.append(turnIndex)
                runMembers[turnIndex] = [turnIndex]
                runQuestion[turnIndex] = hash.question
                if turnByHash[hash.question] == nil { turnByHash[hash.question] = turnIndex }
            }
            prevQuestion = hash.question
            prevAnswer = hash.answer
        }
        // Dedup merge (qoder timeout retry, real session c0d32c 2026-11-24:
        // turns 1/2, 6/7, 9/10 share question_sha256 but differ in answer). The
        // client shows a retried question ONCE carrying the LATEST answer, but a
        // different-answer retry is a distinct ledger run, so turnByHash keeps
        // the earliest head: the single display anchors the earliest run and the
        // later retry runs stay unanchored, wedging the sequence guard shut for
        // the whole session (gate=0 anchor_mismatch on every request). When the
        // client shows a question exactly ONCE while the ledger has several
        // CONSECUTIVE runs for it, collapse those runs into the latest head (the
        // answer the client displays); earlier runs are superseded. A question
        // shown TWICE is not deduped and keeps the conservative distinct-run
        // behavior (earliest anchors, later occurrence stays raw). Non-consecutive
        // question folds to the latest run when the client shows it once; phantom
        // turns are in no run (count guard).
        var clientQCount: [String: Int] = [:]
        for index in trunkEnd..<needIndex {
            guard original[index].object?["role"]?.string == "user" else { continue }
            let text = InformationLoop.envelopeStripped(
                original[index].object?["content"]?.messageText ?? "")
            guard !text.isEmpty else { continue }
            clientQCount[TurnDigestText.sourceSHA256(text), default: 0] += 1
        }
        var mergedHeads: [Int] = []
        // 同一问题在账本里可能有多次轮，而客户端只显示一条（qoder 超时重发
        // 实测：`你好` 七条轮、客户端一条）。归并条件是「客户端只显示一次」，
        // 不是「两次轮在账本里相邻」——重发会跟别的问题交错，实测 02:23 那窗
        // 账本 1/2/4/6 同题、3/5 是别的问题，锚到 [1,3,5]，恒 anchor_mismatch。
        // 合并到客户端显示的那一条：最新一次轮（客户端历史里被后来的回答覆盖）。
        // 客户端显示两次则保持分轮（保守，绝不把两次真问合成一次）。
        var runsByQuestion: [String: [Int]] = [:]
        var questionOrder: [String] = []
        for head in runHeads {
            let question = runQuestion[head]!
            if runsByQuestion[question] == nil { questionOrder.append(question) }
            runsByQuestion[question, default: []].append(head)
        }
        for question in questionOrder {
            let heads = runsByQuestion[question]!
            if heads.count > 1, clientQCount[question] == 1 {
                let latest = heads[heads.count - 1]
                var members: [Int] = []
                for head in heads {
                    members += runMembers[head]!
                    runMembers.removeValue(forKey: head)
                }
                runMembers[latest] = members
                turnByHash[question] = latest
                mergedHeads.append(latest)
            } else {
                mergedHeads.append(contentsOf: heads)
            }
        }
        runHeads = mergedHeads
        // genuineStarts: anchored runs only (run r starts at genuineStarts[r-1]).
        // allGenuineStarts: every genuine-looking user message, anchored or not —
        // the raw-tail boundary must keep unanchored genuine turns (settle lag,
        // edited question, a deduped repeat) verbatim, never delete them with a
        // substituted segment. Each run anchors at most once (consumed set), so a
        // second array occurrence of a folded question rides inside its run.
        var genuineStarts: [Int] = []
        var matchedRuns: [Int] = []
        var allGenuineStarts: [Int] = []
        var consumed: Set<Int> = []
        for index in trunkEnd..<needIndex {
            guard original[index].object?["role"]?.string == "user" else { continue }
            let text = InformationLoop.envelopeStripped(
                original[index].object?["content"]?.messageText ?? "")
            guard !text.isEmpty else { continue }
            allGenuineStarts.append(index)
            if let head = turnByHash[TurnDigestText.sourceSHA256(text)],
               !consumed.contains(head) {
                consumed.insert(head)
                genuineStarts.append(index)
                matchedRuns.append(head)
            }
        }
        let pastGenuine = genuineStarts.count
        guard pastGenuine > 0 else {
            return digestISOnlyBaseline(
                db: db, sessionID: sessionID, messages: messages,
                needIndex: needIndex, reason: "no_anchorable_client_history")
        }
        guard matchedRuns == Array(runHeads.prefix(pastGenuine)) else {
            return gateFail("anchor_mismatch anchored=\(pastGenuine) matched=\(matchedRuns)")
        }
        let lagVisible = (allGenuineStarts.last ?? -1) > genuineStarts[pastGenuine - 1]
        // Reconcile against the AUTHORITATIVE ledger count, not the run count:
        // a folded run explains several ledger turns, while a phantom ledger
        // turn (a row with no paired chat messages, e.g. an external import)
        // is in no run and must leave a gap that fails closed. Summing the
        // anchored runs' members keeps both the reuse fold and the phantom
        // guard honest.
        let anchoredLedgerCount = runHeads.prefix(pastGenuine)
            .reduce(0) { $0 + runMembers[$1]!.count }
        // No-reply rounds were skipped above and so belong to no run: the
        // anchored count reconciles against the rounds that carry content, and
        // a phantom (ledger row with no chat rows) still leaves a gap here.
        let contentLedger = ledger.highest - noReplyTurns
        guard anchoredLedgerCount == contentLedger
                || (anchoredLedgerCount == contentLedger - 1 && lagVisible) else {
            return gateFail("anchor_count anchored=\(pastGenuine) ledgerCovered=\(anchoredLedgerCount)")
        }
        // Render-side memory first (ISContextLedger), self-healing from the
        // durable rows on any gap; the ledger aggregate stays coverage authority.
        // 分段键：连续落在同一中筛话题的轮次合成 brief 的一个子项。空表 =
        // 每一轮各自成项，渲染退回改动前的形状（前缀不重算）。
        let semanticGroups = (try? db.turnSemanticGroups(sessionID: sessionID)) ?? [:]
        // A run is covered only when EVERY constituent ledger turn has a digest,
        // so a folded reuse turn still needs its own digest row. Longest
        // CONTIGUOUS covered run prefix bounds the fail-open cost (see above).
        var byIndex = ISContextLedger.shared.digestChain(scope: sessionID)
        func runCovered() -> Int {
            var count = 0
            while count < runHeads.count,
                  runMembers[runHeads[count]]!.allSatisfy({ byIndex[$0] != nil }) {
                count += 1
            }
            return count
        }
        var covered = runCovered()
        if covered < runHeads.count {
            let rows = try db.recentTurnDigests(
                sessionID: sessionID, limit: ledger.highest)
            for row in rows {
                byIndex[row.turnIndex] = row.digest
                ISContextLedger.shared.rememberDigest(
                    scope: sessionID, turnIndex: row.turnIndex, digest: row.digest)
            }
            covered = runCovered()
        }
        // A digest row alone never authorizes substitution: the chain is capped
        // at the anchored count, so a run whose ledger anchor is absent stays
        // raw even when its digest exists.
        covered = min(covered, pastGenuine)
        guard covered > 0 else { return gateFail("no_coverage") }
        var sourceBlocks: [Int: String] = [:]
        var l3Trimmed = false
        for run in 1...covered {
            let head = runHeads[run - 1]
            let text = InformationLoop.envelopeStripped(
                original[genuineStarts[run - 1]].object?["content"]?.messageText ?? "")
            do {
                let records = try TurnDigestText.sourceRecords(in: text)
                if let carrier = TurnDigestText.sourceCarrier(turnIndex: head, records: records) {
                    sourceBlocks[head] = carrier
                }
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                        + "gate=0 reason=l3_source_parse turn=\(head) error=\(error)")
                covered = run - 1
                l3Trimmed = true
                break
            }
        }
        guard covered > 0 else { return gateFail(covered == 0 ? "l3_source_parse" : "no_coverage") }
        // The rendered array keeps the client's own shape: same count, same
        // order, same roles, same tool_call ids. Only the TEXT of covered
        // elements shrinks (owner 2026-12-01). Dropping messages and inserting
        // digest rows renumbered everything after the splice and turned an
        // assistant reply into a user message, so the client's next request —
        // rebuilt from its own array — matched no element (measured on real
        // qoder traffic: 39 messages -> 22, the current question index 18 -> 1).
        //
        // The client's own questions are never touched: they are the anchors.
        // A turn's digest rides on that turn's LAST element; every other element
        // of the turn becomes a one-line pointer, so a tool leg keeps its role,
        // its tool_call_id and its position while its bytes fold away.
        //
        // The gap before the first anchor (trunk noise, the client's own
        // <environment_context> / <system-reminder> blocks, an unsettled
        // briefing turn) keeps its bytes. An earlier revision swapped that gap
        // for the consumption contract; that swap never fired on real traffic
        // (zero `contract=1` in the trace), and two requests of one measured
        // zcode session carry byte-identical gap blocks — rewriting them would
        // have destroyed 21,913 B of SessionStart context to buy a stability the
        // client already gives us. The contract now rides on the first folded
        // element instead: it costs no element and is present exactly when
        // digests are.
        func spanEnd(after turn: Int) -> Int {
            let lastStart = genuineStarts[turn - 1]
            return allGenuineStarts.first { $0 > lastStart } ?? needIndex
        }
        func digestHeader(_ turn: Int) -> String? {
            let head = runHeads[turn - 1]
            guard let text = byIndex[head], !text.isEmpty else { return nil }
            let carrier = sourceBlocks[head].flatMap { text.hasSuffix($0) ? nil : "\n" + $0 } ?? ""
            return "[Earlier turn t\(head) digest] \(text)\(carrier)"
        }
        var replacements: [Int: String] = [:]
        // Fold one turn in place: the question stays, everything after it up to
        // the next question becomes a pointer, and the last element carries the
        // digest. A round with no reply has no digest, so it is NOT folded: its
        // tool bytes stay raw. Folding it would replace a whole agent turn with
        // a pointer that summarises nothing, which is deletion, not compaction —
        // measured on real codex traffic 2026-12-01 (empty digest, covered, no
        // DIGEST_SPAN, history_folded stuck at 1 while the raw tail kept growing).
        func foldTurn(_ turn: Int, header: String?) {
            let head = runHeads[turn - 1]
            let start = genuineStarts[turn - 1]
            let end = spanEnd(after: turn)
            guard end > start + 1 else { return }
            let pointer = "[Earlier turn t\(head)]"
            for index in (start + 1)..<end { replacements[index] = pointer }
            if let header { replacements[end - 1] = header }
        }
        /// Empty digest = nothing to stand in for the turn. Keep it raw.
        func hasDigest(_ turn: Int) -> Bool {
            guard let text = byIndex[runHeads[turn - 1]] else { return false }
            return !text.isEmpty
        }
        RuntimeTraceLogger.shared.trace(
            "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                + "gate=1 anchored=\(pastGenuine) covered=\(covered) ledger=\(ledger.highest)"
                + (noReplyTurns > 0 ? " no_reply=\(noReplyTurns)" : "")
                + (runHeads.count != contentLedger ? " runs=\(runHeads.count)" : "")
                + (l3Trimmed ? " l3_raw_tail=1" : ""))
        // Form ② TRIGGERED compaction (owner 2026-11-22, model-agnostic,
        // rendering-only, zero engine change): the brief is the cold-rebuild
        // point, so compact at turn/char checkpoints derived from the h100
        // minimum cold-fill rate — NOT every turn. Between checkpoints the
        // boundary B is fixed and the raw tail appends => the engine's
        // message-prefix gate passes (append-only reuse, OFF-arm cacheEff≈0.9);
        // at a checkpoint B jumps and the bounded brief prefix cold-rebuilds
        // once, amortized over the interval. keep==0 => per-turn full chain (B).
        // Default (owner 2026-11-28, L31): explicit env wins; otherwise the
        // backend's declared default (sparse/cloud = 2, trimmable = 0); a
        // backend that cannot answer keeps the historical 0 and records it.
        let resolvedDefaultKeep = declaredDefaultKeep ?? digestCompactionDefaultKeep
        let keep = RuntimeTuning.digestCompactionKeepRecent(declared: resolvedDefaultKeep)
        if RuntimeTuning.digestCompactionKeepRecentOverride == nil,
           resolvedDefaultKeep == nil {
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_COMPACTION] default=keep0 note=no-backend-declaration "
                    + "session=\(RuntimeTraceLogger.short(sessionID))")
        }
        if keep > 0 {
            let eligible = max(0, covered - keep)
            var rawTurnChars: [Int] = []
            if eligible > 0 {
                for t in 1...eligible {
                    let start = genuineStarts[t - 1]
                    let end = t < genuineStarts.count ? genuineStarts[t] : needIndex
                    rawTurnChars.append(messages[start..<end].reduce(0) {
                        $0 + (($1.object?["content"]?.messageText ?? "").count)
                    })
                }
            }
            let triggerPolicy = RuntimeTuning.digestCompactionTriggerPolicy
            let triggerChars = RuntimeTuning.digestCompactionTriggerChars
            let triggerTurns = RuntimeTuning.digestCompactionTriggerTurns
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_COMPACTION] session=\(RuntimeTraceLogger.short(sessionID)) "
                + "policy=\(triggerPolicy.rawValue) trigger_chars=\(triggerChars) "
                + "trigger_turns=\(triggerTurns) eligible=\(eligible)")
            let boundary = DigestPrefixCompaction.boundary(
                rawTurnChars: rawTurnChars,
                triggerChars: triggerChars,
                triggerTurns: triggerTurns,
                policy: triggerPolicy)
            // No checkpoint yet used to mean "render the raw history and
            // substitute nothing". That gate made digest replacement
            // unreachable for every session shorter than one checkpoint —
            // measured on the real device 2026-12-01: nine turns of traffic,
            // zero DIGEST_SPAN until t10. Owner 2026-12-01: 门拆掉. Below a
            // checkpoint we now fall through to the per-turn chain, which folds
            // in place: same element count, same roles, stable head prefix.
            let split = max(0, boundary - keep)
            if split > 0 {
                // Only rounds that produced something are worth a brief; a
                // no-reply round contributes an empty line to it otherwise.
                let old: [(turnIndex: Int, digest: String, group: String?)] =
                    (1...split).compactMap { run in
                        let head = runHeads[run - 1]
                        guard let digest = byIndex[head], !digest.isEmpty else { return nil }
                        return (turnIndex: head, digest: digest, group: semanticGroups[head])
                    }
                let blocks = (1...split).compactMap { sourceBlocks[runHeads[$0 - 1]] }
                let budget = RuntimeTuning.digestCompactionBudgetChars
                var brief: String?
                if !old.isEmpty {
                    brief = blocks.isEmpty
                        ? DigestPrefixCompaction.brief(old, budgetChars: budget)
                        : DigestPrefixCompaction.briefPreservingSources(
                            old, sourceBlocks: blocks, budgetChars: budget)
                    guard brief != nil else { return gateFail("l3_source_budget") }
                }
                // The compacted range folds to pointers and its brief takes the
                // last slot that range owns, so nothing is inserted or cut: the
                // array the client sent keeps its shape at every depth.
                for turn in 1...split where hasDigest(turn) {
                    foldTurn(turn, header: nil)
                }
                let end = spanEnd(after: split)
                if let brief, end > genuineStarts[split - 1] + 1 {
                    replacements[end - 1] = "[Compacted turns t1..t\(split) brief] \(brief)"
                }
            }
            if boundary > split {
                for turn in (split + 1)...boundary {
                    guard let header = digestHeader(turn) else { continue }
                    foldTurn(turn, header: header)
                }
            }
            if boundary > 0 {
                RuntimeTraceLogger.shared.trace(
                    "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                        + "compacted t1..t\(boundary) keep=\(keep) covered=\(covered)")
            }
            if covered < runHeads.count {
                RuntimeTraceLogger.shared.trace(
                    "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                        + "partial covered=\(covered)/\(runHeads.count)")
            }
            // 门拆掉: a checkpoint renders here; before one we fall through to
            // the per-turn chain instead of returning the untouched history.
            if boundary > 0 {
                return renderedInPlace(
                    sessionID: sessionID, prefixEnd: genuineStarts[0],
                    replacements: replacements,
                    needIndex: needIndex, messages: messages)
            }
        }
        // keep==0: per-turn full digest chain (B bounded fail-open).
        for turn in 1...covered {
            guard let header = digestHeader(turn) else { continue }
            foldTurn(turn, header: header)
        }
        if covered < runHeads.count {
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                    + "partial covered=\(covered)/\(runHeads.count)")
        }
        return renderedInPlace(
            sessionID: sessionID, prefixEnd: genuineStarts[0],
            replacements: replacements,
            needIndex: needIndex, messages: messages)
    }

    /// The contract a substituted request carries on its first folded element.
    /// It is deliberately a *reader* contract: the cloud model cannot query the
    /// IS (it has no such tool, and giving it one would resurrect the MCP surface
    /// this change retires), so retrieval stays SimiGo's job. What the model must
    /// know is what the digests are, how far they may be relied on, and what it
    /// owes when it does use an IS result.
    static let digestConsumptionContract = """
    [SimiGo · 上下文说明]
    形如 [Earlier turn tN digest] 与 [Compacted turns t1..tK brief] 的段落，是 SimiGo 按已结算轮次生成的摘要，不是原始对话：
    形如 [Earlier turn tN] 的单行占位，是同一轮里被折叠的工具读数与中间叙述；该轮内容只以 [Earlier turn tN digest] 为准。
    · 覆盖范围内的事实可直接使用；覆盖范围外的事实按"未提供"处理，不得补写。
    · 不得逐字引用或转述为原文；只有摘要时明说"我只有摘要"，由用户决定是否展开。
    · 结论性回答前先查 IS：注入给你的算查过；需要更多用 isq "关键词"，或 /v1/simigo/search。
    · 引用 IS 成果时给出标识（note_id / object_id / demand_id），否则不得暗示用过。
    · 工具调用与文件改动以最新 <environment_context> 为准，本说明不替代环境信息。
    """

    /// Which client shapes inject their own preamble as `user` messages. This is
    /// data, not code: adding an agent is one entry in
    /// `~/.simigo/agent_context_profiles.json` after probing its real request
    /// with `tools/agent_prompt_probe.py` — the substitution rule never changes.
    /// Falls back to the two prefixes measured on real traffic (codex
    /// `<environment_context>`, zcode `<system-reminder>`).
    static var clientVolatilePrefixMarkers: [String] {
        if let raw = ProcessInfo.processInfo.environment["SIMIGO_CLIENT_PREFIX_MARKERS"] {
            let list = raw.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if !list.isEmpty { return list }
        }
        let path = ("~/.simigo/agent_context_profiles.json" as NSString)
            .expandingTildeInPath
        if let data = FileManager.default.contents(atPath: path),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let profiles = root["profiles"] as? [[String: Any]] {
            let markers = profiles.flatMap { ($0["env_prefixes"] as? [String]) ?? [] }
            if !markers.isEmpty { return markers }
        }
        return ["<environment_context>", "<system-reminder>"]
    }

    /// True when every message in `[from, to)` is a user message whose text is a
    /// client-injected preamble — the only gap material stale enough to replace.
    static func isStaleEnvironmentGap(
        _ messages: [JSONValue], from: Int, to: Int
    ) -> Bool {
        guard from < to, from >= 0, to <= messages.count else { return false }
        let markers = clientVolatilePrefixMarkers
        return messages[from..<to].allSatisfy { message in
            guard message.object?["role"]?.string == "user" else { return false }
            let body = (message.object?["content"]?.messageText ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return markers.contains { body.hasPrefix($0) }
        }
    }

    /// What a substitution changed, measured on the client's own array. The
    /// invariant prefix is `[0, prefixEnd)`: those elements are byte-identical
    /// to what the client sent, so consecutive requests must report the same
    /// `prefix_sha`. `folded` counts rewritten elements; `kept` must equal the
    /// message count, because substitution never adds or removes one.
    static func digestSpanTraceLine(
        session: String,
        prefixEnd: Int,
        folded: Int,
        kept: Int,
        needIndex: Int,
        messages: [JSONValue],
        rendered: [JSONValue]? = nil
    ) -> String {
        let prefix = messages[..<min(max(prefixEnd, 0), messages.count)]
            .compactMap { $0.object?["content"]?.messageText }
        let chars = prefix.reduce(0) { $0 + $1.count }
        let sha = TurnDigestText.sourceSHA256(prefix.joined(separator: "\u{1e}"))
        // `prefix_sha` covers only the head we never touch. Whatever this
        // rendering rewrites needs its own reading, or "the prefix is stable"
        // says nothing about the bytes that changed. That span is
        // `[prefixEnd, prefixEnd + folded)` — the elements the fold replaced.
        // It must hash the same on every request until a checkpoint re-cuts it
        // (measured 2026-12-01 14:31:48 vs 14:31:55: covered=6, folded=11, and
        // the same `out_sha`). Widening it to `needIndex` or to the whole array
        // only re-measures the verbatim tail, which grows every turn.
        let out = rendered ?? messages
        let lo = min(max(prefixEnd, 0), out.count)
        let hi = min(max(prefixEnd + folded, lo), out.count)
        let outSha = TurnDigestText.sourceSHA256(
            out[lo..<hi]
                .compactMap { $0.object?["content"]?.messageText }
                .joined(separator: "\u{1e}"))
        return "[DIGEST_SPAN] session=\(session)"
            + " span=in_place folded=\(folded) kept=\(kept) need=\(needIndex)"
            + " prefix_messages=\(prefix.count) prefix_chars=\(chars)"
            + " prefix_sha=\(sha.prefix(16)) out_sha=\(outSha.prefix(16))"
    }

    /// Rewrite element TEXT in place. Nothing is inserted, deleted, reordered or
    /// re-roled — `out.count == messages.count` and every role/tool_call id is
    /// the client's own — which is what lets the next request anchor on the same
    /// prefix. Fail-open: an element whose content is not a string (a multimodal
    /// block array) keeps its bytes rather than having its shape replaced.
    private func renderedInPlace(
        sessionID: String,
        prefixEnd: Int,
        replacements: [Int: String],
        needIndex: Int,
        messages: [JSONValue]
    ) -> [JSONValue] {
        var applied = replacements
        // The consumption contract rides on the first element that carries a
        // digest header, so it sits where the digests start being readable: it
        // costs no element, no deletion, and it is present exactly when digests
        // are. A brief-only render (compaction with no per-turn digest left)
        // falls back to the first folded conversational element.
        let ordered = applied.keys.sorted()
        let first = ordered.first { (applied[$0] ?? "").contains("digest]") }
            ?? ordered.first(where: { index in
            guard index >= 0, index < messages.count else { return false }
            let role = messages[index].object?["role"]?.string
            return role == "user" || role == "assistant"
        })
        if let first {
            applied[first] = Self.digestConsumptionContract + "\n\n" + (applied[first] ?? "")
        }
        var out = messages
        for (index, text) in applied where index >= 0 && index < out.count {
            guard var object = out[index].object else { continue }
            guard object["content"] == nil || object["content"]?.string != nil else { continue }
            object["content"] = .string(text)
            out[index] = .object(object)
        }
        RuntimeTraceLogger.shared.trace(Self.digestSpanTraceLine(
            session: RuntimeTraceLogger.short(sessionID),
            prefixEnd: prefixEnd, folded: applied.count, kept: out.count,
            needIndex: needIndex, messages: messages, rendered: out))
        return out
    }

    /// Settle the produced turn: chat text into the IS, then one authoritative
    /// transaction for ES state + settlement + producer identity + advancement.
    ///
    /// `completion` is the engine's verdict for THIS turn: a turn that did not
    /// finish stays in the conversation but registers no settlement, so it can
    /// never be served later as a settled, reusable answer.
    ///
    /// `producedToolCalls` marks an intermediate turn of a tool loop — narration
    /// the client is about to continue, not an answer. Measured 2026-10-29: three
    /// such lines ("工作区里没有直接包含…", 71–150 B) were settled `valid` with full
    /// producer bindings, which makes a progress note a candidate reusable
    /// answer. The conversation line is still stored; only the claim that this
    /// text answers the demand is withheld.
    @discardableResult
    func settleInformationTurn(
        _ turn: InformationTurn,
        assistantText: String,
        completion: GenerationCompletion,
        producedToolCalls: Bool = false,
        toolCallArguments: [String] = []
    ) throws -> LiveDigestJob? {
        let text = assistantText.trimmingCharacters(in: .whitespacesAndNewlines)
        // A leg's text can be its own tool-argument JSON. qoder's first leg on
        // 0e124ca9 wrote {"title":"更新 SimiGo 代码图谱"} as content plus a tool
        // call, and that JSON was booked as a turn, a digest and a settlement
        // summary. Text that only restates the call IS the call, not an answer.
        let echoesCall = producedToolCalls
            && Self.echoesToolCall(text, toolCallArguments)
        guard !text.isEmpty || echoesCall else {
            // A leg that only asked for a tool answers the SAME question with a
            // tool request; the round's answer arrives in a later leg. It is not
            // a round: commit its rows so the pending turn does not terminalize
            // as `failed` and land a no-reply digest row, but never take a turn
            // number. Same rule the responses wire already applies
            // (`[SETTLE_SKIP] wire=responses reason=tool_leg`). Measured on qoder
            // 0e124ca9 2026-12-03: one question, 10 ledger rows — turn 1 held the
            // tool-args JSON, turns 2–8 and 10 were empty, only turn 9 was the
            // answer.
            guard producedToolCalls else { return nil }
            do {
                _ = try turn.db.commitChatTurn(
                    sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                    assistantText: echoesCall ? text : "", model: turn.modelID,
                    createdAt: Date(),
                    eligibility: turn.eligibility, requestID: turn.requestID)
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[CHAT_COMMIT_REJECT] wire=chat reason=\"\(error)\" "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) committed=0")
                throw error
            }
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_SKIP] wire=chat reason=tool_leg "
                    + "echo=\(echoesCall ? 1 : 0) "
                    + "session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "settlement_written=0 turn_index=0")
            return nil
        }
        // Non-settled turns remain ordinary conversation history, but a final
        // ordinary answer commits only with its authoritative ES/IS rows.
        if turn.eligibility != .ordinary || !completion.isSettleable || producedToolCalls {
            do {
                _ = try turn.db.commitChatTurn(
                    sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                    assistantText: text, model: turn.modelID, createdAt: Date(),
                    eligibility: turn.eligibility, requestID: turn.requestID)
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[CHAT_COMMIT_REJECT] wire=chat reason=\"\(error)\" "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) committed=0")
                throw error
            }
            if turn.eligibility != .ordinary {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_SKIP] wire=chat reason=internal_operation "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0")
            } else if !completion.isSettleable {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_SKIP] wire=chat completion=\(completion.wireName) "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0")
            } else {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_SKIP] wire=chat reason=tool_calls "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0")
            }
            return nil
        }
        do {
            // A retry of the same question may have superseded the rendered
            // demand mid-generation; re-bind to the current candidate only when
            // the retrieval basis is byte-identical, else fail closed (reject).
            let (settleResolution, rebound) = try turn.loop.settlementResolution(
                rendered: turn.renderedResolution, candidate: turn.candidateResolution)
            if rebound {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_REBIND] session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                        + "from=\(RuntimeTraceLogger.short(turn.renderedResolution.demandID)) "
                        + "to=\(RuntimeTraceLogger.short(settleResolution.demandID)) basis=resultSHA256")
            }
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
                actions: ["chat.completion"],
                sourceIdentity: turn.sourceIdentity.isAbsent ? nil : turn.sourceIdentity,
                operationKey: turn.operationKey,
                chatTurn: .init(
                    sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                    assistantText: text, model: turn.modelID, createdAt: Date(),
                    eligibility: turn.eligibility, requestID: turn.requestID))
            if committed.reused {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_REUSE] wire=chat settlement=\(RuntimeTraceLogger.short(committed.settlementID)) "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) reused=1 settlement_written=0")
            }
            if Self.digestPrefixSubstitutionEnabled {
                return scheduleLiveTurnDigest(turn: turn, answer: text)
            }
            return nil
        } catch ESISDatabase.InformationDemandError.invalidTransition(_, let from, _)
                    where from == "SUPERSEDED" {
            // The demand this prompt was rendered from was retired by a newer
            // resolution of the same question (measured on real zcode traffic
            // 2026-12-02: a tool loop re-resolving its own question). The answer
            // is real — it was generated against the rendered bytes — but it can
            // no longer be claimed as that demand's settlement. That is a missing
            // settlement, not a failed turn: keep the conversation line and let
            // the client see its answer. Never turn a delivered answer into
            // `reason=unknown`.
            try turn.db.commitChatTurn(
                sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                assistantText: text, model: turn.modelID, createdAt: Date(),
                eligibility: turn.eligibility, requestID: turn.requestID)
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_SKIP] wire=chat reason=demand_superseded "
                    + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0")
            return nil
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_REJECT] wire=chat reason=\"\(error)\" "
                    + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0 chat_committed=0")
            throw error
        }
    }

    /// Spike A coverage hook: live HTTP turns never entered the MCP turn ledger,
    /// so the idle digest scheduler had no source for them (measured 2026-11-22:
    /// zero overlap between local chat sessions and turn_digests). Record the
    /// settled genuine question as the next ledger turn and hand it to the
    /// existing scheduler — one digest per genuine question, never per tool-loop
    /// narration leg (those take the commit-only path above). Derived work must
    /// never fail the settled turn.
    /// A lost in-flight job is recovered by the existing undigestedTurns
    /// backfill: the ledger row and the request_id-paired chat rows are already
    /// durable, so the repairable-source predicate finds the turn again.
    /// Returns the queued job so the handler can ALSO digest it warmly while
    /// the engine is still hot (Q2, owner 2026-11-23). The queue entry stays:
    /// it is the fail-open fallback, and the drain's existing source guard
    /// turns it into a cheap no-op once the warm write lands.
    @discardableResult
    func scheduleLiveTurnDigest(
        turn: InformationTurn, answer: String, reuseOnly: Bool = false
    ) -> LiveDigestJob? {
        do {
            // No paired rows, no ledger entry: a ledger turn whose request_id
            // joins nothing can never be digested (source verification refuses
            // it), so recording it would only wedge the coverage gate shut.
            guard let requestID = turn.requestID else { return nil }
            let decision = try turn.db.settleLiveTurn(
                sessionID: turn.sessionID, requestID: requestID,
                question: turn.query, answer: answer,
                declaredAux: turn.auxDeclared,
                transcriptAuxiliary: turn.transcriptAuxiliary
                    && answer.trimmingCharacters(in: .whitespacesAndNewlines) == "NO_SUGGESTION",
                reuseOnly: reuseOnly)
            guard decision.schedulesDigest, let next = decision.turnIndex else {
                RuntimeTraceLogger.shared.trace(
                    "[TURN_FOLDED] session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                        + "request=\(RuntimeTraceLogger.short(requestID)) "
                        + "disposition=\(decision.disposition) basis=\(decision.basis) "
                        + "canonical=\(decision.turnIndex.map(String.init) ?? "none")")
                return nil
            }
            // Zero-call fold fill (backward): a reuse turn whose identical-source
            // sibling already has a digest inherits it verbatim at settle time,
            // so coverage lands now instead of after the async drain's lag
            // (build20 no_coverage root cause). The forward direction (reuse
            // settled before the source digest landed) is healed when that
            // digest is written — see TurnDigestScheduler.recordDigestAndAssign.
            // Fail-open: any fill error falls through to the schedule.
            let filled = (try? turn.db.fillFoldedReuseDigests(sessionID: turn.sessionID)) ?? []
            for copy in filled {
                ISContextLedger.shared.rememberDigest(
                    scope: turn.sessionID, turnIndex: copy.turn, digest: copy.digest)
            }
            if filled.contains(where: { $0.turn == next }) {
                RuntimeTraceLogger.shared.trace(
                    "[DIGEST_COPY] session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                        + "turn=\(next) model_calls=0")
                return nil
            }
            TurnDigestScheduler.schedule(
                sessionID: turn.sessionID, turnIndex: next,
                question: turn.query, answer: answer)
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "scheduled_turn=\(next)")
            return LiveDigestJob(
                sessionID: turn.sessionID, turnIndex: next,
                question: turn.query, answer: answer)
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "schedule_failed=\"\(error)\"")
            return nil
        }
    }

    /// The settled turn's in-memory Q+A, handed from the settle site to the
    /// warm-digest site in the same handler (after [DONE], before the permit
    /// releases). Plain value: no hidden state, no second ledger read.
    struct LiveDigestJob {
        let sessionID: String
        let turnIndex: Int
        let question: String
        let answer: String
    }

    /// Diagnostic off-switch for the warm path only (substitution and the
    /// async fallback keep their own flag). Product default ON.
    static var digestWarmEnabled: Bool {
        ProcessInfo.processInfo.environment["SIMIGO_DIGEST_WARM"] != "0"
    }

    /// Q2 warm digest (owner 2026-11-23): the answer was just generated and the
    /// engine is still warm, so summarize the in-memory Q+A NOW instead of
    /// waiting for the idle async drain. The old loopback design produced
    /// digests for SEARCH indexing ("不跟人抢引擎"); the digest is now a
    /// substitution artifact on the context-compression critical path, so the
    /// post-answer warm window belongs to it. recordDigestAndAssign writes the
    /// durable row AND feeds ISContextLedger.rememberDigest, so the very next
    /// turn substitutes with no raw-tail lag — settle-time write, instant
    /// substitution.
    ///
    /// Fail-open by contract: the fallback job is already queued; any failure
    /// here (format, write, timeout, engine) leaves it for the async drain.
    /// Bounded: the permit is held at most `warmDigestTimeout` seconds; on
    /// timeout the generation is cancelled (the engine checks cancellation per
    /// token) and the group waits for that cancellation before returning, so
    /// the next request never meets a half-stopped engine.
    func produceWarmDigest(_ job: LiveDigestJob) async {
        guard Self.digestWarmEnabled else { return }
        // The async drain and settle-time warm path share one durable winner.
        // If the fallback already wrote the digest, do not start another model call.
        if let db = try? ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: false) {
            defer { db.close() }
            if (try? db.turnDigest(sessionID: job.sessionID, turnIndex: job.turnIndex)) != nil {
                return
            }
        }
        // 摘要就是机械摘要（owner 2026-12-01）。与我们过去用大模型合成的那版
        // 相比，差别只是优美，不改变正确性；本机大模型上机械档更是必需——
        // 零模型调用、ms 级、不占 backend，所以不再和推理抢卡。也因此没有
        // 「先机械落、模型后到再升级」的候补：升级只会把已折好的前缀打断。
        //
        // 写失败仍留在 IS 缺口里，由异步 drain 的 fail-open 路径重来。
        let t0 = Date()
        do {
            let base = TurnDigestText.mechanical(
                question: job.question, answer: job.answer)
            let digest = try TurnDigestText.digestWithSourceCarrier(
                base.digest, turnIndex: job.turnIndex, question: job.question)
            try TurnDigestScheduler.recordDigestAndAssign(
                sessionID: job.sessionID, turnIndex: job.turnIndex,
                digest: digest, keywords: base.keywords,
                lane: "mechanical",
                expectedQuestionSHA256: TurnDigestText.sourceSHA256(job.question),
                expectedAnswerSHA256: TurnDigestText.sourceSHA256(job.answer),
                insertIfAbsent: true)
            let elapsed = Int(Date().timeIntervalSince(t0) * 1000)
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_WARM] session=\(RuntimeTraceLogger.short(job.sessionID)) "
                    + "turn=\(job.turnIndex) mode=mechanical wrote=1 elapsed_ms=\(elapsed)")
        } catch {
            let elapsed = Int(Date().timeIntervalSince(t0) * 1000)
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_WARM] session=\(RuntimeTraceLogger.short(job.sessionID)) "
                    + "turn=\(job.turnIndex) mode=mechanical wrote=0 elapsed_ms=\(elapsed) "
                    + "fallback=queued reason=\"\(error)\"")
        }
    }

    /// The chat wire has no incomplete status, so `finish_reason: length` is all
    /// a client can be told there. This block carries what the wire cannot: the
    /// exact termination cause and the fact that nothing was settled. It appears
    /// only on a turn that did not finish, so a normal turn is unchanged.
    private func chatCompletionBlock(
        _ completion: GenerationCompletion
    ) -> [String: Any]? {
        guard !completion.isSettleable else { return nil }
        return [
            "completion": completion.wireName,
            "settlement_written": false,
        ]
    }

    /// The generation receipt is derived from the same `ModelConfig` passed to the backend.
    private func chatSimigoBlock(
        completion: GenerationCompletion,
        reasoningTruncated: Bool,
        config: ModelConfig
    ) -> [String: Any] {
        func echo(_ value: Float) -> Decimal {
            Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX"))!
        }

        var block = chatCompletionBlock(completion) ?? [:]
        block["generation"] = [
            "applied": true,
            "temperature": echo(config.temperature),
            "top_p": echo(config.topP),
            "top_k": config.topK,
            "min_p": echo(config.minP),
            "presence_penalty": echo(config.presencePenalty),
            "repeat_penalty": echo(config.repeatPenalty),
        ] as [String: Any]
        if reasoningTruncated {
            block["reasoning"] = [
                "truncated": true,
                "limit_chars": Self.maxReasoningChars,
            ] as [String: Any]
        }
        return block
    }

    // MARK: - Reasoning exposure (#148)

    /// Independent retention bound for `reasoning_content`. It is a protocol
    /// limit, not a generation budget: the engine's own `max_tokens` decides
    /// when generation stops, and `finish_reason` keeps saying so. This bound
    /// only stops a runaway reasoning stream from being buffered or forwarded
    /// without end. Past it the field is marked truncated.
    static let maxReasoningChars = 64 * 1024

    /// Buffers a model's own reasoning for one response lifecycle. Only bytes
    /// received from the engine are appended — nothing is derived, copied
    /// from `content`, or synthesized. The text is never persisted, never
    /// settled and never indexed; it lives and dies with the response.
    final class ReasoningBuffer: @unchecked Sendable {
        private struct State {
            var text = ""
            var length = 0
            var dropped = false
        }

        private let limit: Int
        private let state = Locked(State())

        init(limit: Int = HTTPServer.maxReasoningChars) {
            self.limit = limit
        }

        var text: String { state.value.text }

        var truncated: Bool { state.value.dropped }

        /// The part of `delta` that fits, or nil when nothing new can be kept.
        func accept(_ delta: String) -> String? {
            guard !delta.isEmpty else { return nil }
            return state.mutateReturning { state in
                guard !state.dropped else { return nil }
                let remaining = limit - state.length
                guard remaining > 0 else {
                    state.dropped = true
                    return nil
                }
                let accepted = String(delta.prefix(remaining))
                state.text += accepted
                state.length += accepted.count
                if accepted.count < delta.count {
                    state.dropped = true
                }
                return accepted.isEmpty ? nil : accepted
            }
        }
    }

    // MARK: - Automatic Information-Space answer reuse (zero model call)

    /// A settled answer the Information Space can serve for this turn.
    struct ReusableAnswer {
        let text: String
        let settlementID: String
        let demandID: String
        let sourceStateID: String
    }

    /// On by default: 「可以复用就不调用模型」 is the product behaviour, and
    /// `SIMIGO_IS_ANSWER_REUSE=0` is the diagnostic off-switch used to prove a
    /// reading came from the model rather than from the Information Space.
    static var isAnswerReuseEnabled: Bool {
        ProcessInfo.processInfo.environment["SIMIGO_IS_ANSWER_REUSE"] != "0"
    }

    /// Prefix-stable Information-Space injection is on by default.
    /// `SIMIGO_IS_CONTEXT_FREEZE=0` restores the per-turn fresh block, which is
    /// the diagnostic channel used to prove a `mode=cold` reading came from the
    /// drifting block rather than from something else.
    static var contextFreezingEnabled: Bool {
        ProcessInfo.processInfo.environment["SIMIGO_IS_CONTEXT_FREEZE"] != "0"
    }

    /// ADR 2026-11-22: durable rendering snapshots for cross-process poolBind,
    /// gated on the disk pool (research mode). The product default (disk pool
    /// OFF) installs nothing: zero writes, zero behavior change. One dedicated
    /// connection for the process — the per-turn db in prepareInformationTurn
    /// closes when its turn ends, so it cannot back the ledger.
    private static let renderSnapshotStoreInstalled: Void = {
        guard RuntimeTuning.prefixPoolEnabled,
            let store = try? ESISDatabase(
                url: ManagedPaths.databaseURL, createIfNeeded: true)
        else { return }
        ISContextLedger.shared.installRenderStore(store)
    }()

    /// Spike A (digest KV substitution): render settled history as the stored
    /// digest chain instead of the original turn text, and schedule a digest for
    /// each settled live turn. **Default ON (owner 2026-11-23 ruling)** —
    /// digest-grounded rendering is the product direction; the ledger gate +
    /// bounded fail-open keep it safe (no settled digest ⇒ raw rendering,
    /// byte-identical to the old default). `SIMIGO_DIGEST_PREFIX_SUBSTITUTION=0`
    /// restores the original raw rendering (diagnostic / OFF arm). Compaction
    /// (`SIMIGO_DIGEST_COMPACTION_KEEP`) stays default 0 = full digest chain;
    /// the triggered-compaction perf arm is research-gated pending the
    /// key-anchored-brief quality gate. See ES-IS-research
    /// docs/research/SPIKE_A_DIGEST_KV_SUBSTITUTION_DESIGN_V0.1_20261122.md
    /// and ADR_TOKEN_PREFIX_REUSE_20261122.
    static var digestPrefixSubstitutionEnabled: Bool {
        ProcessInfo.processInfo.environment["SIMIGO_DIGEST_PREFIX_SUBSTITUTION"] != "0"
    }

    /// The gate itself lives in the loop so every entry point shares one
    /// fail-closed rule set and the rejection cases are testable without HTTP.
    /// This only adds the diagnostic off-switch and the handler's own shape.
    ///
    /// The freshness verdict reads the CURRENT candidate resolve, not the
    /// frozen rendered snapshot: the freeze exists to keep the rendered prefix
    /// stable, and its trace already exposes `candidate_demand=` divergence.
    /// Comparing the frozen demand let an old answer stand in after new
    /// information changed the scope (observed on the responses wire, 2026-11-08).
    /// A failed resolve passes nil, and the loop gate fails closed on it.
    func reusableAnswer(for turn: InformationTurn) throws -> ReusableAnswer? {
        guard Self.isAnswerReuseEnabled else { return nil }
        guard let reuse = try turn.loop.reusableAnswer(
            sessionID: turn.sessionID, query: turn.query,
            expectedDemandID: turn.candidateResolution?.demandID,
            identity: turn.identity)
        else { return nil }
        return ReusableAnswer(
            text: reuse.text, settlementID: reuse.settlementID,
            demandID: reuse.demandID, sourceStateID: reuse.sourceStateID)
    }

    /// Serving a reused answer is a read, not a new generation: no settlement is
    /// written (the original stays the single authoritative record of that text),
    /// and only the conversation line is stored so the next turn sees the same
    /// history the client sees. The reuse itself is a row, not just a trace line,
    /// so a later reader can verify the zero-model-call path from the database
    /// alone.
    /// The committed chat row + reuse event are the linearization point for
    /// serving a settled answer. A failed commit returns false so every wire
    /// falls through to ordinary generation instead of exposing stale text.
    @discardableResult
    func recordReusedAnswer(_ reuse: ReusableAnswer, turn: InformationTurn) -> Bool {
        let demandID = reuse.demandID
        do {
            _ = try turn.db.commitReusedChatTurn(
                .init(
                    sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                    assistantText: reuse.text, model: turn.modelID, createdAt: Date(),
                    eligibility: turn.eligibility, requestID: turn.requestID),
                sourceSettlementID: reuse.settlementID,
                sourceStateID: reuse.sourceStateID,
                demandID: demandID,
                query: turn.query)
            // 复用不是新的一轮。同一句问句已在本会话结算过、答案也一字不差，
            // 说明这是客户端或远端 API 在重放同一个请求，不是新的对话轮：它
            // 已经有自己的账本行和摘要，再落一行只会在真轮之间插一条幻影，
            // 锚定序列从此对不齐（实测 2026-12-01 会话 fe81aa：t4/t6 都是
            // 「你好」，runHeads [1,3,4,5,6] 对客户端序列 [1,3,5]，02:05:49
            // 之后每一条请求都是 gate=0 anchor_mismatch，闸再没开过）。
            // 走 reuseOnly：结算侧按全表匹配问答（不按时间窗）判重放，
            // 重放只留一条 fingerprint 审计行，不分配账本轮。
            if Self.digestPrefixSubstitutionEnabled {
                scheduleLiveTurnDigest(turn: turn, answer: reuse.text, reuseOnly: true)
            }
            RuntimeTraceLogger.shared.trace(
                "[IS_REUSE] settlement=\(RuntimeTraceLogger.short(reuse.settlementID))"
                    + " demand=\(RuntimeTraceLogger.short(demandID))"
                    + " state=\(RuntimeTraceLogger.short(reuse.sourceStateID)) model_calls=0"
                    + " candidate_demand="
                    + "\(RuntimeTraceLogger.short(turn.candidateResolution?.demandID ?? "none"))")
            return true
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[IS_REUSE_REJECT] reason=\(error) "
                    + "session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "chat_committed=0 reuse_recorded=0")
            return false
        }
    }
    /// The wire shape a stream client expects for a reused answer: one content
    /// chunk, one stop chunk, `[DONE]`. Most OpenAI-compatible agents stream by
    /// default, so a short-circuit that only existed on the non-streaming path
    /// would leave the zero-model-call behaviour invisible to them.
    private func serveReusedAnswerStream(
        _ reuse: ReusableAnswer,
        modelID: String,
        context: ConnectionContext
    ) -> Bool {
        var headers = corsHeaders()
        headers["Content-Type"] = "text/event-stream; charset=utf-8"
        headers["Cache-Control"] = "no-cache, no-store, must-revalidate"
        headers["X-Accel-Buffering"] = "no"
        headers["Connection"] = "keep-alive"
        headers["X-Request-Id"] = context.requestId
        if let clientRequestId = context.clientRequestId {
            headers["X-Client-Request-Id"] = clientRequestId
        }
        guard
            sendImmediateStreamingHeaders(
                status: 200, headers: headers, context: context)
        else { return false }

        let responseId = "chatcmpl-\(UUID().uuidString.lowercased())"
        let created = Int(Date().timeIntervalSince1970)

        sendImmediateSSEChunk(
            [
                "id": responseId,
                "object": "chat.completion.chunk",
                "created": created,
                "model": modelID,
                "choices": [[
                    "index": 0,
                    "delta": ["role": "assistant", "content": reuse.text],
                    "finish_reason": NSNull(),
                ]],
                "simigo": [
                    "answer_reuse": true,
                    "model_calls": 0,
                    "settlement_id": reuse.settlementID,
                    "demand_id": reuse.demandID,
                    "source_state_id": reuse.sourceStateID,
                ],
            ],
            context: context)

        sendImmediateSSEChunk(
            [
                "id": responseId,
                "object": "chat.completion.chunk",
                "created": created,
                "model": modelID,
                "choices": [[
                    "index": 0,
                    "delta": [String: Any](),
                    "finish_reason": "stop",
                ]],
            ],
            context: context)

        sendImmediateSSERaw(
            Data("data: [DONE]\n\n".utf8), context: context, close: true)
        return true
    }

    /// Chat grouping key when the client supplies no session. Derived from the
    /// conversation's opening messages, which clients resend on every turn.
    static func informationScope(agentId: String?, messages: [JSONValue]) -> String {
        var seed = agentId ?? ""
        for message in messages {
            guard let object = message.object,
                let role = object["role"]?.string,
                role == "system" || role == "user"
            else { continue }
            seed += "|\(role):\(object["content"]?.messageText ?? "")"
            if role == "user" { break }
        }
        let digest = SettlementAuthority.payloadDigest(Data(seed.utf8))
        return "info-" + digest.prefix(32)
    }

    /// 环境变量门控的原样 prompt 落盘（默认关，纯诊断）：把客户端渲染前的
    /// 原始 messages + tools 写到 <managed>/logs/prompt_dump_<req>.json，供
    /// 实测前缀结构（system / 工具 schemas / 消费契约 / user 塞入的上下文），
    /// 不靠硬编码推断。SIMIGO_DUMP_PROMPT=1 启用。
    static func dumpPromptIfEnabled(_ json: [String: Any], requestId: String) {
        guard ProcessInfo.processInfo.environment["SIMIGO_DUMP_PROMPT"] == "1" else { return }
        var payload: [String: Any] = [:]
        payload["messages"] = json["messages"]
        payload["tools"] = json["tools"]
        payload["model"] = json["model"]
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else { return }
        // 走 ManagedPaths，不自己拼 home：诊断件也要跟着 SIMIGO_HOME 走。原来
        // 直接读 homeDirectoryForCurrentUser，于是任何 SIMIGO_HOME 覆盖（隔离
        // harness、非标准安装）都拦不住它——dump 照样落到真实 ~/.simigo/logs，
        // 隔离跑的非干扰审计因此会把生产 app 写的 dump 记成本进程的越界写。
        let dir = ManagedPaths.logs
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let short = RuntimeTraceLogger.short(requestId)
        let url = dir.appendingPathComponent("prompt_dump_\(short).json")
        try? data.write(to: url)
        RuntimeTraceLogger.shared.trace(
            "[PROMPT_DUMP] r=\(short) bytes=\(data.count) file=\(url.lastPathComponent)")
    }

    // MARK: - Chat Completions / Streaming

    func handleStreaming(
        _ json: [String: Any],
        headers: [String: String],
        context: ConnectionContext,
        resolvedIdentity: ResolvedExecutionIdentity? = nil
    ) async {
        guard
            let parsed = parseChatParams(
                json,
                headers: headers,
                resolvedIdentity: resolvedIdentity
            )
        else {
            MessageSignatureDiagnostics.setTerminalReason("invalid_chat_payload")
            sendError(
                Self.chatPayloadError(
                    in: json,
                    providerRoute:
                        ModelRouteID.isCloud(requestedModelID(from: json) ?? modelId)),
                status: 400,
                on: context.connection,
                context: context
            )
            return
        }

        let (
            agentId,
            sessionId,
            logicalBranchId,
            messages,
            tools,
            config,
            ingress
        ) = parsed
        
        let requestModelID = config.requestedModelID ?? modelId
        guard !requestUsesLocalSnapshotFeatures(
            json, requestedModelID: requestModelID) else {
            sendError(
                "Cloud API models cannot use local ES/KV continuation fields",
                status: 400, on: context.connection, context: context)
            return
        }

        Self.dumpPromptIfEnabled(json, requestId: context.requestId)

        let information: (messages: [JSONValue], turn: InformationTurn?)
        do {
            information = try Self.prepareInformationTurnDegrading(messages) {
                try prepareInformationTurn(
                    json: json, headers: headers, agentId: agentId, messages: messages,
                    clientIdentityID: context.clientIdentityID ?? ESISDatabase.ownerNamespace,
                    diagnosticRequestID: context.requestId,
                    toolChoice: config.toolChoice, tools: tools,
                    toolContinuation: Self.toolContinuation(messages, ingress: ingress))
            }
        } catch {
            MessageSignatureDiagnostics.setTerminalReason("prepare_information_turn_failed")
            let failure = Self.clientFacingFailure(error)
            sendError(
                failure.message,
                status: failure.status, on: context.connection, context: context)
            return
        }
        var chatTurnTerminal: ESISDatabase.ChatTurnTerminal?
        defer {
            terminalizePendingInformationTurn(
                information.turn, terminal: chatTurnTerminal, context: context)
        }
        var turnMessages = information.messages

        if let forkFrom =
            normalizeIdentifier(
                json["fork_from_branch"] as? String
            )
        {
            do {
                _ = try await forkBranchHandler(
                    agentId,
                    sessionId,
                    forkFrom,
                    logicalBranchId
                )
            } catch {
                MessageSignatureDiagnostics.setTerminalReason("branch_fork_failed")
                sendError(
                    "fork_from_branch failed: \(error.localizedDescription)",
                    status: 400,
                    on: context.connection,
                    context: context
                )
                return
            }
        }

        // Commit validity + the zero-call event before the first reused bytes.
        // A failed commit falls through to generation on this same connection.
        if (tools ?? []).isEmpty, let turn = information.turn {
            do {
                if let reuse = try reusableAnswer(for: turn),
                   recordReusedAnswer(reuse, turn: turn) {
                    recordReuseStageGaps(
                        requestID: context.requestId, turn: turn, admissionCompleted: false)
                    _ = serveReusedAnswerStream(reuse, modelID: turn.modelID, context: context)
                    return
                }
            } catch {
                // 查询可复用答案失败 = 没有可复用的答案：本轮照常生成。
                RuntimeTraceLogger.shared.trace(
                    "[IS_DEGRADED] reason=reuse_lookup detail=\(String(describing: error))"
                        + " action=generate")
            }
        }

        // The budget verdict is an OBSERVATION taken AFTER IS injection and
        // BEFORE the SSE head or any model work. Nothing can refuse here.
        await observeRequestBudget(
            messages: turnMessages,
            tools: tools,
            config: config,
            agentId: agentId,
            sessionId: sessionId,
            logicalBranchId: logicalBranchId,
            headers: headers,
            context: context
        )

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
            endpoint: "chat.completions",
            modelID: requestModelID
        ) else {
            failureReason = "concurrency_rejected"
            MessageSignatureDiagnostics.setTerminalReason("generation_admission_rejected")
            return
        }
        defer {
            releaseGenerationAdmission(
                admissionTicket,
                endpoint: "chat.completions")
        }

        guard context.markGenerationStarted() else {
            MessageSignatureDiagnostics.setTerminalReason("generation_cancelled_before_start")
            return
        }

        context.setIdentity(
            agentId: agentId,
            sessionId: sessionId,
            logicalBranchId: logicalBranchId,
            clientRequestId:
                resolveClientRequestId(
                    from: json,
                    headers: headers
                )
        )

        // Fix 1: the permit is held now — the previous turn's warm digest landed
        // during the admission wait. Refresh substitution coverage so this turn
        // renders covered==anchored (no one-turn raw tail flipping the prefix).
        if let turn = information.turn {
            turnMessages = refreshedDigestMessages(turn, fallback: turnMessages)
            MessageSignatureDiagnostics.record(
                stage: "B4", requestID: context.requestId,
                sessionID: MessageSignatureDiagnostics.diagnosticSessionID(turn.sessionID), messages: turnMessages,
                previousMessages: information.messages,
                fields: ["applied": true, "digest_prefix_enabled": Self.digestPrefixSubstitutionEnabled])
        } else {
            MessageSignatureDiagnostics.recordMissing(
                stage: "B4", requestID: context.requestId,
                sessionID: sessionId, reason: "no_information_turn", previousStage: "B3")
        }

        // Lever A (post-admission reuse recheck, owner 2026-11-24): the
        // pre-admission check ran BEFORE the admission wait; a same-question
        // orphan that settled during the wait (qoder timeout retry) is now
        // reusable. Without this recheck the retry regenerates a fresh answer
        // that can diverge from the settled one (real session c0d32c: retry
        // 19030 verbatim-copied an unrelated history answer while orphan 19029
        // had settled the correct one). Same tools-empty gate; fail-open to
        // generation on any miss/error. The defer releases the permit and
        // finishes the lifecycle as completed.
        if (tools ?? []).isEmpty, let turn = information.turn {
            if let reuse = try? reusableAnswer(for: turn),
               recordReusedAnswer(reuse, turn: turn) {
                recordReuseStageGaps(
                    requestID: context.requestId, turn: turn, admissionCompleted: true)
                isSuccess = true
                _ = serveReusedAnswerStream(reuse, modelID: turn.modelID, context: context)
                return
            }
        }

        printExecutionIdentity(
            endpoint: "chat.completions",
            context: context,
            stream: true
        )

        await context.registerLifecycle()

        let responseId =
            "chatcmpl-\(UUID().uuidString.lowercased())"

        let created =
            Int(Date().timeIntervalSince1970)

        let hasToolCalls =
            Locked(false)

        let streamedContent =
            Locked("")

        let reasoning =
            ReasoningBuffer()

        let toolCallIndexCounter =
            Locked(0)

        var responseHeaders =
            corsHeaders()

        responseHeaders["Content-Type"] =
            "text/event-stream; charset=utf-8"

        responseHeaders["Cache-Control"] =
            "no-cache, no-store, must-revalidate"

        responseHeaders["X-Accel-Buffering"] =
            "no"

        responseHeaders["Connection"] =
            "keep-alive"

        responseHeaders["X-Request-Id"] =
            context.requestId

        if let clientRequestId =
            context.clientRequestId {
            responseHeaders["X-Client-Request-Id"] =
                clientRequestId
        }

        guard sendImmediateStreamingHeaders(
            status: 200,
            headers: responseHeaders,
            context: context
        ) else {
            MessageSignatureDiagnostics.setTerminalReason("stream_headers_failed")
            return
        }

        // 冷预填充静默窗口保活；handler 收口时取消。
        // makeEvent：静默期发协议内真实事件（空 delta chunk）——前端看门狗
        // 按「事件静默」计数，注释行满足不了它（2026-09-13 实测 ~605-671s 断连）。
        // 注：qoder 的 first-payload 看门狗等首个「内容」token（发出后 60s），
        // role-only 非空 delta 也不重置它（2026-11-24 实测三笔准点 60s 断），
        // 故首包超时只能靠降 TTFT（KV 复用）或客户端调超时，心跳救不了。
        let heartbeat = startSSEHeartbeat(for: context, makeEvent: { [weak self] in
            guard let self else { return nil }
            let chunk: [String: Any] = [
                "id": responseId,
                "object": "chat.completion.chunk",
                "created": created,
                "model": requestModelID,
                "choices": [[
                    "index": 0,
                    "delta": [String: Any](),
                    "finish_reason": NSNull()
                ]]
            ]
            guard
                let data = try? JSONSerialization.data(
                    withJSONObject: chunk
                )
            else {
                return nil
            }
            return Data("data: ".utf8) + data + Data("\n\n".utf8)
        })
        defer { heartbeat.cancel() }

        var modelCallAttempted = false
        do {
            // P0-3 补位：RUNNING 由推理 gate 闭包置位，协议层必须先完成
            // CREATED→QUEUED，否则 gate 闭包撞非法迁移、请求被当作取消静默丢弃。
            try await context.transitionToQueued()

            guard
                !context.closed,
                !Task.isCancelled
            else {
                return
            }

            modelCallAttempted = true
            let result = try await MessageSignatureDiagnostics.$chatRequestID.withValue(context.requestId) {
                try await generateHandler(
                context.requestId,
                agentId,
                sessionId,
                logicalBranchId,
                turnMessages,
                tools,
                config,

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

                    // Keep accumulating the answer after a client disconnect:
                    // a detached completion settles the full generation, while
                    // outbound events stay fail-closed.
                    streamedContent.mutate { $0.append(text) }

                    guard !context.closed else { return }

                    self.sendImmediateSSEChunk(
                        [
                            "id": responseId,
                            "object":
                                "chat.completion.chunk",
                            "created": created,
                            "model": self.modelId,
                            "choices": [[
                                "index": 0,
                                "delta": [
                                    "content": text
                                ],
                                "finish_reason": NSNull()
                            ]]
                        ],
                        context: context
                    )
                },

                { [weak self, weak context] call in
                    guard let self, let context else {
                        return
                    }

                    // A post-disconnect tool call still marks the turn as a tool
                    // round, so a detached completion cannot settle as an answer.
                    hasToolCalls.set(true)

                    guard !context.closed else { return }

                    let toolIndex =
                        toolCallIndexCounter
                            .mutateReturning { index in
                                let current = index
                                index += 1
                                return current
                            }

                    self.sendImmediateSSEChunk(
                        [
                            "id": responseId,
                            "object":
                                "chat.completion.chunk",
                            "created": created,
                            "model": self.modelId,
                            "choices": [[
                                "index": 0,
                                "delta": [
                                    "tool_calls": [[
                                        "index": toolIndex,
                                        "id": call.id,
                                        "type": "function",
                                        "function": [
                                            "name": call.name,
                                            "arguments":
                                                call.argumentsJSON
                                        ]
                                    ]]
                                ],
                                "finish_reason":
                                    NSNull()
                            ]]
                        ],
                        context: context
                    )
                },

                // Model-provided reasoning rides its own delta field, never
                // `content`. Only what the engine sent is forwarded, in order,
                // and only up to the independent retention bound.
                { [weak self, weak context] text in
                    guard
                        let self,
                        let context,
                        !context.closed,
                        let accepted = reasoning.accept(text)
                    else {
                        return
                    }

                    self.sendImmediateSSEChunk(
                        [
                            "id": responseId,
                            "object":
                                "chat.completion.chunk",
                            "created": created,
                            "model": self.modelId,
                            "choices": [[
                                "index": 0,
                                "delta": [
                                    "reasoning_content": accepted
                                ],
                                "finish_reason": NSNull()
                            ]]
                        ],
                        context: context
                    )
                }
            )
            }

            // A granted detach slot lets a naturally completed generation
            // retain its answer after the client watchdog closes the socket.
            // The settlement claim is atomic with ConnectionContext cancellation
            // state; manual/runtime cancellation and orphan-yield cannot pass it.
            guard !Task.isCancelled,
                  context.claimCompletedTurnSettlement() else {
                return
            }

            var warmDigestJob: LiveDigestJob?
            if let turn = information.turn {
                if context.closed {
                    // 出处单独留痕：这一笔没有送达客户端，是看门狗超时而非
                    // 用户取消，后续同 query 的复用必须能追溯到这里。
                    RuntimeTraceLogger.shared.trace(
                        "[IS] settleAfterDetach r=\(RuntimeTraceLogger.short(context.requestId))"
                            + " session=\(RuntimeTraceLogger.short(turn.sessionID))"
                            + " reason=client_watchdog_not_user_cancel")
                }
                warmDigestJob = try settleInformationTurn(
                    turn,
                    assistantText: streamedContent.value,
                    completion: result.completion,
                    producedToolCalls: hasToolCalls.value)
            }

            var terminalChunk: [String: Any] = [
                "id": responseId,
                "object":
                    "chat.completion.chunk",
                "created": created,
                "model": requestModelID,
                "choices": [[
                    "index": 0,
                    "delta": [String: Any](),
                    "finish_reason":
                        hasToolCalls.value
                        ? "tool_calls"
                        : result.completion.finishReason
                ]]
            ]
            terminalChunk["simigo"] = chatSimigoBlock(
                completion: result.completion,
                reasoningTruncated: reasoning.truncated,
                config: config
            )

            sendImmediateSSEChunk(
                terminalChunk,
                context: context
            )

            if (json["stream_options"] as? [String: Any])?["include_usage"] as? Bool == true,
               let usage = result.usage {
                sendImmediateSSEChunk(
                    [
                        "id": responseId,
                        "object": "chat.completion.chunk",
                        "created": created,
                        "model": requestModelID,
                        "choices": [],
                        "usage": Self.chatUsagePayload(usage),
                    ],
                    context: context)
            }

            sendImmediateSSERaw(
                Data("data: [DONE]\n\n".utf8),
                context: context,
                close: true
            )

            isSuccess = true

            // Q2: the client has its full answer; the engine is still warm and
            // the permit is still held. Digest the in-memory turn now so the
            // next request substitutes immediately. Fail-open to the queue.
            if let job = warmDigestJob {
                await produceWarmDigest(job)
            }

        } catch is CancellationError {
            // 取消契约：SSE 头已发出且客户端仍在连接时必须给出终态
            // （error chunk + [DONE] + close），否则客户端将无限等待。
            chatTurnTerminal = Self.chatTurnTerminalForCancellation(context)
            let terminal = context.cancellationFailureReason()
            failureReason = terminal
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "chat.completions.stream",
                terminal: terminal,
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else { return }

            sendImmediateSSEChunk(
                [
                    "error": [
                        "message": "Generation cancelled",
                        "type": "cancelled"
                    ]
                ],
                context: context
            )

            sendImmediateSSERaw(
                Data("data: [DONE]\n\n".utf8),
                context: context,
                close: true
            )

        } catch NativeMLXValidationError.contextDemandExceeded(let demand, let budget) {
            // CONTEXT SAFETY：SSE 头已发出，以可识别错误类型收尾，
            // 客户端（Codex 等）据此压缩上下文重试而非无限等待。
            failureReason = "context_demand_exceeded: \(demand)>\(budget)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "chat.completions.stream",
                terminal: "context_demand_exceeded",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: ["demand_tokens": String(demand), "budget_tokens": String(budget)])
            guard !context.closed else { return }

            sendImmediateSSEChunk(
                [
                    "error": [
                        "message":
                            "context_length_exceeded: prompt content \(demand) tokens exceeds context budget \(budget); compact the conversation and retry",
                        "type":
                            "context_length_exceeded"
                    ]
                ],
                context: context
            )

            sendImmediateSSERaw(
                Data("data: [DONE]\n\n".utf8),
                context: context,
                close: true
            )

        } catch let error as RuntError where error.toolChoiceFailureCode != nil {
            let code = error.toolChoiceFailureCode ?? "tool_choice_not_satisfied"
            failureReason = "\(code): \(error.localizedDescription)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "chat.completions.stream",
                terminal: code,
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else { return }
            sendImmediateSSEChunk(
                ["error": ["message": error.localizedDescription, "type": code]],
                context: context)
            sendImmediateSSERaw(
                Data("data: [DONE]\n\n".utf8), context: context, close: true)
        } catch {
            failureReason = "model_execution_error: \(error.localizedDescription)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "chat.completions.stream",
                terminal: "model_execution_error",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else {
                return
            }

            let failure = Self.clientFacingFailure(error)
            sendImmediateSSEChunk(
                [
                    "error": [
                        "message": failure.message,
                        "type": failure.type
                    ]
                ],
                context: context
            )

            sendImmediateSSERaw(
                Data("data: [DONE]\n\n".utf8),
                context: context,
                close: true
            )
        }
    }

    // MARK: - Chat Completions / Non-Streaming

    func handleNonStreaming(
        _ json: [String: Any],
        headers: [String: String],
        context: ConnectionContext,
        resolvedIdentity: ResolvedExecutionIdentity? = nil
    ) async {
        guard
            let parsed = parseChatParams(
                json,
                headers: headers,
                resolvedIdentity: resolvedIdentity
            )
        else {
            MessageSignatureDiagnostics.setTerminalReason("invalid_chat_payload")
            sendError(
                Self.chatPayloadError(
                    in: json,
                    providerRoute:
                        ModelRouteID.isCloud(requestedModelID(from: json) ?? modelId)),
                status: 400,
                on: context.connection,
                context: context
            )
            return
        }

        let (
            agentId,
            sessionId,
            logicalBranchId,
            messages,
            tools,
            config,
            ingress
        ) = parsed
        
        let requestModelID = config.requestedModelID ?? modelId
        guard !requestUsesLocalSnapshotFeatures(
            json, requestedModelID: requestModelID) else {
            sendError(
                "Cloud API models cannot use local ES/KV continuation fields",
                status: 400, on: context.connection, context: context)
            return
        }

        let information: (messages: [JSONValue], turn: InformationTurn?)
        do {
            information = try Self.prepareInformationTurnDegrading(messages) {
                try prepareInformationTurn(
                    json: json, headers: headers, agentId: agentId, messages: messages,
                    clientIdentityID: context.clientIdentityID ?? ESISDatabase.ownerNamespace,
                    diagnosticRequestID: context.requestId,
                    toolChoice: config.toolChoice, tools: tools,
                    toolContinuation: Self.toolContinuation(messages, ingress: ingress))
            }
        } catch {
            MessageSignatureDiagnostics.setTerminalReason("prepare_information_turn_failed")
            let failure = Self.clientFacingFailure(error)
            sendError(
                failure.message,
                status: failure.status, on: context.connection, context: context)
            return
        }
        var chatTurnTerminal: ESISDatabase.ChatTurnTerminal?
        defer {
            terminalizePendingInformationTurn(
                information.turn, terminal: chatTurnTerminal, context: context)
        }
        var turnMessages = information.messages

        if let forkFrom =
            normalizeIdentifier(
                json["fork_from_branch"] as? String
            )
        {
            do {
                _ = try await forkBranchHandler(
                    agentId,
                    sessionId,
                    forkFrom,
                    logicalBranchId
                )
            } catch {
                MessageSignatureDiagnostics.setTerminalReason("branch_fork_failed")
                sendError(
                    "fork_from_branch failed: \(error.localizedDescription)",
                    status: 400,
                    on: context.connection,
                    context: context
                )
                return
            }
        }

        // Automatic governance, before any model work: a turn whose question was
        // already answered in this information scope is served from the
        // Information Space. Tool-calling turns never reuse — a settled text
        // cannot satisfy a tool-call contract. Placed after the fork so an
        // explicit branch request still takes effect on a reused turn.
        if (tools ?? []).isEmpty, let turn = information.turn {
            do {
                if let reuse = try reusableAnswer(for: turn),
                   recordReusedAnswer(reuse, turn: turn) {
                    recordReuseStageGaps(
                        requestID: context.requestId, turn: turn, admissionCompleted: false)
                    sendJSON(
                        [
                            "id": "chatcmpl-\(UUID().uuidString.lowercased())",
                            "object": "chat.completion",
                            "created": Int(Date().timeIntervalSince1970),
                            "model": turn.modelID,
                            "choices": [[
                                "index": 0,
                                "message": ["role": "assistant", "content": reuse.text],
                                "finish_reason": "stop",
                            ]],
                            "simigo": [
                                "answer_reuse": true,
                                "model_calls": 0,
                                "settlement_id": reuse.settlementID,
                                "demand_id": reuse.demandID,
                                "source_state_id": reuse.sourceStateID,
                            ],
                        ],
                        status: 200,
                        on: context.connection,
                        context: context
                    )
                    return
                }
            } catch {
                // 查询可复用答案失败 = 没有可复用的答案：本轮照常生成。
                RuntimeTraceLogger.shared.trace(
                    "[IS_DEGRADED] reason=reuse_lookup detail=\(String(describing: error))"
                        + " action=generate")
            }
        }

        // Same observation as the streaming path; a reused/tool turn already
        // returned above and never reaches it.
        await observeRequestBudget(
            messages: turnMessages,
            tools: tools,
            config: config,
            agentId: agentId,
            sessionId: sessionId,
            logicalBranchId: logicalBranchId,
            headers: headers,
            context: context
        )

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
            endpoint: "chat.completions",
            modelID: requestModelID
        ) else {
            failureReason = "concurrency_rejected"
            MessageSignatureDiagnostics.setTerminalReason("generation_admission_rejected")
            return
        }
        defer {
            releaseGenerationAdmission(
                admissionTicket,
                endpoint: "chat.completions")
        }

        guard context.markGenerationStarted() else {
            MessageSignatureDiagnostics.setTerminalReason("generation_cancelled_before_start")
            return
        }

        context.setIdentity(
            agentId: agentId,
            sessionId: sessionId,
            logicalBranchId: logicalBranchId,
            clientRequestId:
                resolveClientRequestId(
                    from: json,
                    headers: headers
                )
        )

        // Fix 1: post-admission coverage refresh (see the streaming wire).
        if let turn = information.turn {
            turnMessages = refreshedDigestMessages(turn, fallback: turnMessages)
            MessageSignatureDiagnostics.record(
                stage: "B4", requestID: context.requestId,
                sessionID: MessageSignatureDiagnostics.diagnosticSessionID(turn.sessionID), messages: turnMessages,
                previousMessages: information.messages,
                fields: ["applied": true, "digest_prefix_enabled": Self.digestPrefixSubstitutionEnabled])
        } else {
            MessageSignatureDiagnostics.recordMissing(
                stage: "B4", requestID: context.requestId,
                sessionID: sessionId, reason: "no_information_turn", previousStage: "B3")
        }

        // Lever A (post-admission reuse recheck): see the streaming wire.
        if (tools ?? []).isEmpty, let turn = information.turn {
            if let reuse = try? reusableAnswer(for: turn),
               recordReusedAnswer(reuse, turn: turn) {
                recordReuseStageGaps(
                    requestID: context.requestId, turn: turn, admissionCompleted: true)
                isSuccess = true
                sendJSON(
                    [
                        "id": "chatcmpl-\(UUID().uuidString.lowercased())",
                        "object": "chat.completion",
                        "created": Int(Date().timeIntervalSince1970),
                        "model": requestModelID,
                        "choices": [[
                            "index": 0,
                            "message": ["role": "assistant", "content": reuse.text],
                            "finish_reason": "stop",
                        ]],
                        "simigo": [
                            "answer_reuse": true,
                            "model_calls": 0,
                            "settlement_id": reuse.settlementID,
                            "demand_id": reuse.demandID,
                            "source_state_id": reuse.sourceStateID,
                        ],
                    ],
                    status: 200,
                    on: context.connection,
                    context: context
                )
                return
            }
        }

        printExecutionIdentity(
            endpoint: "chat.completions",
            context: context,
            stream: false
        )

        await context.registerLifecycle()

        // 非流式长静默窗口保活（2026-10-16；机制与实测档案见
        // startNonStreamingKeepalive，三个非流式 handler 共用）。
        let keepalive = startNonStreamingKeepalive(
            context: context
        )
        defer { keepalive.settle() }

        let fullContent =
            Locked("")

        let toolCalls =
            Locked<[ParsedToolCall]>([])

        let reasoning =
            ReasoningBuffer()

        var modelCallAttempted = false
        do {
            try await context.transitionToQueued()

            guard
                !context.closed,
                !Task.isCancelled
            else {
                return
            }

            modelCallAttempted = true
            let result = try await MessageSignatureDiagnostics.$chatRequestID.withValue(context.requestId) {
                try await generateHandler(
                context.requestId,
                agentId,
                sessionId,
                logicalBranchId,
                turnMessages,
                tools,
                config,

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

                // Retained for this response only; it is never settled,
                // indexed or written to the conversation ledger.
                { text in
                    _ = reasoning.accept(text)
                }
            )
            }

            keepalive.settle()

            guard !Task.isCancelled,
                  context.claimCompletedTurnSettlement() else {
                return
            }

            let calls =
                toolCalls.value

            let content =
                fullContent.value

            let message: [String: Any]

            var warmDigestJob: LiveDigestJob?
            if let turn = information.turn {
                warmDigestJob = try settleInformationTurn(
                    turn,
                    assistantText: content,
                    completion: result.completion,
                    producedToolCalls: !calls.isEmpty,
                    toolCallArguments: calls.map(\.argumentsJSON))
            }
            if calls.isEmpty {
                message = [
                    "role": "assistant",
                    "content": content
                ]
            } else {
                message = [
                    "role": "assistant",
                    "content": content,
                    "tool_calls": calls.map { call in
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
                ]
            }

            // The field exists only when the engine actually produced
            // reasoning. An ordinary turn keeps its previous shape, and
            // `content` never borrows the reasoning text.
            var responseMessage = message
            let reasoningText = reasoning.text
            if !reasoningText.isEmpty {
                responseMessage["reasoning_content"] = reasoningText
            }

            var responseBody: [String: Any] = [
                "id":
                    "chatcmpl-\(UUID().uuidString.lowercased())",
                "object":
                    "chat.completion",
                "created":
                    Int(
                        Date()
                            .timeIntervalSince1970
                    ),
                "model": requestModelID,
                "choices": [[
                    "index": 0,
                    "message": responseMessage,
                    "finish_reason":
                        calls.isEmpty
                            ? result.completion.finishReason
                            : "tool_calls"
                ]]
            ]
            responseBody["simigo"] = chatSimigoBlock(
                completion: result.completion,
                reasoningTruncated: reasoning.truncated,
                config: config
            )

            if keepalive.committed {
                sendDeferredJSONTerminal(
                    responseBody,
                    context: context
                )
            } else {
                sendJSON(
                    responseBody,
                    status: 200,
                    on: context.connection,
                    context: context
                )
            }

            isSuccess = true

            // Q2 warm digest: same contract as the streaming wire — answer
            // delivered, engine warm, permit held; fail-open to the queue.
            if let job = warmDigestJob {
                await produceWarmDigest(job)
            }

        } catch is CancellationError {
            // 取消契约：非流式尚未发出任何字节（keepalive 未提交头）时，
            // 客户端仍连接必须给出 HTTP 终态。
            keepalive.settle()
            chatTurnTerminal = Self.chatTurnTerminalForCancellation(context)
            let terminal = context.cancellationFailureReason()
            failureReason = terminal
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "chat.completions.non_streaming",
                terminal: terminal,
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else { return }

            sendNonStreamingError(
                "Generation cancelled",
                status: 503,
                on: context.connection,
                context: context,
                headCommitted: keepalive.committed
            )

        } catch NativeMLXValidationError.contextDemandExceeded(let demand, let budget) {
            // 未提交头（快失败路径）：直接给 HTTP 400 终态。
            keepalive.settle()
            failureReason = "context_demand_exceeded: \(demand)>\(budget)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "chat.completions.non_streaming",
                terminal: "context_demand_exceeded",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: ["demand_tokens": String(demand), "budget_tokens": String(budget)])
            guard !context.closed else { return }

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
                wire: "chat.completions.non_streaming",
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
                wire: "chat.completions.non_streaming",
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

    /// 非流式长静默窗口保活句柄：生成结束方调用 settle()（幂等），
    /// 终结发送前读 committed 决定走原路径（错误状态码保全）还是
    /// 已提交 200 头后的裸 JSON 直发。三个非流式 handler 共用。
    final class NonStreamingKeepalive {

        private let settled: Locked<Bool>

        private let headCommitted: Locked<Bool>

        private let task: Task<Void, Never>

        init(
            settled: Locked<Bool>,
            headCommitted: Locked<Bool>,
            task: Task<Void, Never>
        ) {
            self.settled = settled
            self.headCommitted = headCommitted
            self.task = task
        }

        var committed: Bool {
            headCommitted.value
        }

        func settle() {
            settled.mutate { $0 = true }
            task.cancel()
        }
    }

    /// 非流式长静默窗口保活启动器（2026-10-16，v2.1.14 提取三端点共享）。
    ///
    /// 非流式契约是「生成完成前零出站字节」，而 Node/undici 默认
    /// headersTimeout=300s / bodyTimeout=300s：整整 300 秒拿不到任何
    /// 响应字节即拆连接（2026-10-16 生产实测：11 笔非流式长预填请求
    /// 全部在 301.4s peerClosed，最惨一笔渲染进度 97% 报废，客户端
    /// 盲重试致 GPU 空转约 55 分钟）。流式路径已有立即头 + 空 delta
    /// 事件双保活，非流式此前无装甲。
    ///
    /// 方案：240s 定时器（=300s 死线留 60s 余量）与生成赛跑——窗口
    /// 内完成的请求字节行为与本机制引入前完全一致（错误状态码语义
    /// 保全）；仅超窗请求先提交 200 头（无 Content-Length、close 定
    /// 界），随后每 5s 滴一个 JSON 合法前导空白字节（RFC 8259 ws）
    /// 喂住两层超时，终结时补发全量 JSON 体。该模式下状态码不可逆
    /// （恒 200），错误以同构 error 体承载——此模式客户端在无保活
    /// 时必然死于拆连，任何可解析终态都是严格改进。
    func startNonStreamingKeepalive(
        context: ConnectionContext
    ) -> NonStreamingKeepalive {

        let settled = Locked(false)
        let headCommitted = Locked(false)

        let task = Task { [weak self, weak context] in
            try? await Task.sleep(
                nanoseconds: 240 * 1_000_000_000
            )

            guard
                !Task.isCancelled,
                let self,
                let context,
                !context.closed,
                !settled.value
            else {
                return
            }

            headCommitted.mutate { $0 = true }

            self.sendDeferredJSONHead(context: context)

            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds: 5 * 1_000_000_000
                )

                guard
                    !Task.isCancelled,
                    !context.closed,
                    !settled.value
                else {
                    return
                }

                self.sendRaw(
                    Data("\n".utf8),
                    context: context,
                    close: false
                )
            }
        }

        return NonStreamingKeepalive(
            settled: settled,
            headCommitted: headCommitted,
            task: task
        )
    }

    /// keepalive 模式的错误终结：头未提交走原路径（状态码语义不变）；
    /// 头已恒 200 时以同构 error 体直发 + close。
    func sendNonStreamingError(
        _ message: String,
        status: Int,
        on connection: NWConnection,
        context: ConnectionContext,
        headCommitted: Bool
    ) {
        if !headCommitted {
            sendError(
                message,
                status: status,
                on: connection,
                context: context
            )
            return
        }

        sendDeferredJSONTerminal(
            errorBody(message: message, status: status),
            context: context
        )
    }

    /// keepalive 头提交（镜像 sendImmediateStreamingHeaders 的裸写法）：
    /// 200 + JSON 头，无 Content-Length（close 定界体），Connection: close。
    func sendDeferredJSONHead(
        context: ConnectionContext
    ) {
        guard !context.closed else {
            return
        }

        context.touchOutboundActivity()

        var headers = corsHeaders()

        headers["Content-Type"] =
            "application/json; charset=utf-8"

        headers["Connection"] = "close"

        headers["X-Request-Id"] =
            context.requestId

        if let clientRequestId =
            context.clientRequestId {

            headers["X-Client-Request-Id"] =
                clientRequestId
        }

        let head = Self.serializeHead(
            status: 200, reason: "OK", headers: headers, close: false)

        context.connection.send(
            content: Data(head.utf8),
            isComplete: false,
            completion: .contentProcessed { [weak self, weak context] error in
                guard let self, let context, let error else { return }
                self.terminateForClientGone(context)
                _ = error
            }
        )
    }

    /// keepalive 模式的终结发送：头已提交，全量 JSON 体直发 + close
    /// （enqueueSend 自带 error→terminate / close→finish 收口语义）。
    /// 体前可能已有前导空白滴（RFC 8259 合法 ws），客户端解析不受影响。
    func sendDeferredJSONTerminal(
        _ body: [String: Any],
        context: ConnectionContext
    ) {
        guard
            !context.closed,
            let data =
                try? JSONSerialization.data(
                    withJSONObject: body
                )
        else {
            return
        }

        sendRaw(
            data,
            context: context,
            close: true
        )
    }

    /// Fields SimiGo actually reads or maps — not an admission list. Anything
    /// outside it is traced and ignored, never refused: the same door that
    /// killed a codex Responses turn over `text` (2026-12-02 17:24:51) sat here
    /// for the chat wire, where ZCode/Qoder would hit it next.
    private static let supportedChatFields: Set<String> = [
        "model", "messages", "tools", "tool_choice", "stream", "stream_options",
        "agent_id", "agent", "session_id", "conversation_id", "thread_id", "threadId",
        "branch_id", "logical_branch_id", "request_id", "metadata", "client_metadata",
        "fork_from_branch", "root_id", "root_ids",
        "max_completion_tokens", "max_tokens", "temperature", "top_p", "top_k", "min_p",
        "repeat_penalty", "presence_penalty", "disable_thinking", "enable_thinking", "kvCache",
        "reasoning", "reasoning_effort", "thinking",
    ]

    static func unsupportedChatFields(in json: [String: Any]) -> [String] {
        json.keys.filter { !supportedChatFields.contains($0) }.sorted()
    }

    static func chatPayloadError(
        in json: [String: Any], providerRoute: Bool = false
    ) -> String {
        if !chatAdvisoryFieldsSupported(in: json, providerRoute: providerRoute) {
            return "Unsupported chat advisory field values"
        }
        return "Invalid messages payload"
    }

    /// Advisory fields (`reasoning`, `reasoning_effort`, `thinking`) describe
    /// effort to the engine that runs the tokens. A cloud route forwards the
    /// effort it is given and answers for it upstream; only the local managed
    /// engine, which has no such knob, is allowed to judge the values.
    static func chatAdvisoryFieldsSupported(
        in json: [String: Any], providerRoute: Bool = false
    ) -> Bool {
        if providerRoute {
            if let effort = json["reasoning_effort"], !(effort is String) {
                return false
            }
            if let reasoning = json["reasoning"], !(reasoning is [String: Any]) {
                return false
            }
            return true
        }
        // The local managed engine has one on/off thinking switch and no
        // effort tier, so a tier is COERCED at dispatch, never refused here.
        // The value gate was a gate in admission, not a guardrail: measured
        // 2026-12-02, `reasoning_effort:"max"` earned a 400 before generation
        // although nothing downstream reads the tier. Responses already
        // coerced (`disableThinking = true`, disposition=coerced); chat now
        // matches it. Only shapes that cannot be read at all are refused.
        for field in ["enable_thinking", "disable_thinking"] {
            if let flag = json[field], !(flag is Bool) {
                return false
            }
        }
        if let effort = json["reasoning_effort"], !(effort is String) {
            return false
        }
        if let reasoning = json["reasoning"], !(reasoning is [String: Any]) {
            return false
        }
        if let thinking = json["thinking"], !(thinking is [String: Any]) {
            return false
        }
        // One pair is not a value judgement but a contradiction: "no effort"
        // and "think anyway" at the same time. Refuse it instead of silently
        // picking a winner downstream (external review 2026-12-02, D28975C5).
        let effortTier = (json["reasoning_effort"] as? String)
            ?? ((json["reasoning"] as? [String: Any])?["effort"] as? String)
        if effortTier == "none", json["enable_thinking"] as? Bool == true {
            return false
        }
        return true
    }

    static func chatUsagePayload(_ usage: GenerationUsageReport) -> [String: Any] {
        var payload: [String: Any] = [
            "prompt_tokens": usage.promptTokens,
            "completion_tokens": usage.generationTokens,
            "total_tokens": usage.totalTokens,
        ]
        if let cached = usage.cachedPromptTokens {
            payload["prompt_tokens_details"] = ["cached_tokens": cached]
        }
        return payload
    }

    func parseChatParams(
        _ json: [String: Any],
        headers: [String: String] = [:],
        resolvedIdentity: ResolvedExecutionIdentity? = nil
    ) -> (
        String?,
        String,
        String,
        [JSONValue],
        [JSONValue]?,
        ModelConfig,
        IngressNormalization?
    )? {
        let providerRoute = ModelRouteID.isCloud(requestedModelID(from: json) ?? modelId)
        guard Self.chatAdvisoryFieldsSupported(
            in: json, providerRoute: providerRoute) else { return nil }
        // 护栏，不是门：不认的字段说出来再忽略（Responses 侧同一条）。
        let extraChatFields = Self.unsupportedChatFields(in: json)
        if !extraChatFields.isEmpty {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] chat_extra_fields ignored=\(extraChatFields) "
                    + "route=\(requestedModelID(from: json) ?? modelId)")
        }
        if json["stream_options"] != nil {
            guard json["stream"] as? Bool == true,
                  let options = json["stream_options"] as? [String: Any],
                  options.count == 1,
                  options["include_usage"] is Bool else { return nil }
        }
        guard requestedModelID(from: json) != nil else { return nil }
        // 与 Responses 的 input 同款零序列化转换（TypesBridge.JSONValue.any）：
        // 请求体已完整解析过一次，messages 子树不再走 data → JSONDecoder
        // 的全量重复往返。逐元素 any 转换与旧解码路径对所有 JSON 类型
        // （string/bool/number/null/object/array、非 object 元素、空数组、
        // 非 array messages）行为一致。
        guard
            let rawMessages = json["messages"] as? [Any],
            !rawMessages.isEmpty
        else {
            return nil
        }

        let messages = rawMessages.map { JSONValue.any($0) }

        var tools:
            [JSONValue]?

        // OpenAI clients commonly send `"tools": null`. JSONSerialization
        // throws an ObjC exception for that Any, which `try?` cannot catch.
        if let rawTools =
            json["tools"] as? [[String: Any]],
           !rawTools.isEmpty,
           let toolData =
            try? JSONSerialization.data(
                withJSONObject:
                    rawTools
            ) {

            tools =
                try? JSONDecoder()
                    .decode(
                        [JSONValue].self,
                        from: toolData
                    )
        }

        // L41：chat 面 IR 收敛观测——三面同一内部表达（fail-open 只记账）。
        IngressIRTrace.emit("chat", Result {
            try ChatCompletionsIngressAdapter().adapt(messages: messages, tools: tools)
        })

        guard let toolChoice = ToolChoiceSelection.parse(json["tool_choice"]),
              isToolChoiceSelectionValid(toolChoice, tools: tools) else {
            return nil
        }

        let identity = resolvedIdentity
            ?? resolveExecutionIdentity(
                from: json,
                headers: headers
            )

        var config = extractConfig(from: json)
        config.toolChoice = toolChoice

        // A cloud route owns its own effort knob; the local managed engine has
        // none. Responses already draws this line (HTTPServerResponses); chat
        // rejected the whole request instead — measured 2026-12-02: ZCode sends
        // `reasoning_effort: "max"` + `thinking` on every turn and got a 400
        // "Unsupported chat advisory field values" before any generation.
        let effort = (json["reasoning_effort"] as? String)
            ?? ((json["reasoning"] as? [String: Any])?["effort"] as? String)
        config.reasoningEffort = nil
        if let effort {
            if ModelRouteID.isCloud(config.requestedModelID ?? "") {
                config.reasoningEffort = effort
                Self.traceResponsesReasoning(
                    requested: effort,
                    applied: "reasoning_effort=\(effort)",
                    disposition: .applied,
                    route: config.requestedModelID ?? "-")
            } else if config.requestedModelID != nil {
                // Say it and do it: the trace used to claim
                // `applied=disableThinking=true` without touching the config.
                config.disableThinking = true
                Self.traceResponsesReasoning(
                    requested: effort,
                    applied: "disableThinking=true",
                    disposition: .coerced,
                    route: config.requestedModelID ?? "-")
            }
        }

        // A `thinking` hint the local engine can honour directly: one switch,
        // so "disabled" means the same thing there.
        if !ModelRouteID.isCloud(config.requestedModelID ?? ""),
           let thinking = json["thinking"] as? [String: Any],
           thinking["type"] as? String == "disabled" {
            config.disableThinking = true
        }

        // `thinking` is a provider-shaped hint (`{"type":"enabled"}`). A cloud
        // route forwards `reasoning_effort`, never `thinking`, so an arriving
        // hint is not honoured — say that out loud instead of dropping it in
        // silence (external review 2026-12-02, note 17A7470E asks exactly
        // this). Deliberately NOT a rejection: ZCode sends it every turn and
        // the local managed engine has its own two-state switch; refusing it
        // in admission is the gate that produced the 12-02 400.
        if json["thinking"] != nil,
           ModelRouteID.isCloud(config.requestedModelID ?? "") {
            Self.traceResponsesReasoning(
                requested: "thinking",
                applied: nil,
                disposition: .unsupported,
                route: config.requestedModelID ?? "-")
        }

        return (
            identity.agentId,
            identity.sessionId,
            identity.logicalBranchId,
            messages,
            tools,
            config,
            // L41：三面同一内部表达。形状在最小集外时为 nil（不改判请求是否接受）。
            IngressNormalization.chat(messages: messages, tools: tools)
        )
    }

}
