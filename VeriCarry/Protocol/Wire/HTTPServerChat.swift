import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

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
                // An unreadable IS does not reject the turn: the pre-generation read
                // goes through prepareInfoTurnDegrading and the reuse-query
                // fallback, so no readable answer means no reusable answer and
                // generation proceeds. Only post-generation bookkeeping failure remains;
                // report it as server_error, not 503, so the agent does not reconnect.
                break
            }
        }
        // These two families carry deliberate, user-facing text (the "model not
        // loaded" wording is a measurable P1 signature). Keep the message, drop
        // only the module/type envelope that the default bridged description adds.
        if let runt = error as? RuntError {
            return (500, "server_error", runt.localizedDescription)
        }
        if let validation = error as? NativeMLXValidationError {
            return (500, "server_error", validation.localizedDescription)
        }
        if let tool = error as? InformationToolError,
           case .invalidArguments(let message) = tool {
            return (400, "invalid_request_error", message)
        }
        // Startup window: :8000 is first held by the information-space host
        // Service.swift:871; [READY] host=informationSpace switches once the model
        // is ready. Requests during this window get backendNotAvailable, which means
        // retry later: return 503 to the agent, not a hard 500.
        if let service = error as? ServiceError,
            case .backendNotAvailable(let message) = service {
            return (503, "backend_unavailable", message)
        }
        return (
            500, "server_error",
            "server_error: the request failed before completion")
    }
}

/// VeriCarry local / LAN-shared OpenAI-compatible HTTP server
///
/// Owns HTTP/TCP, OpenAI JSON, SSE, connection lifetime, the Responses state chain,
/// and request cancellation. Does not own generation queue / KV cache / prefix cache /
/// tool execution. NativeMLX.generate(...) is the only inference entry point.
/// Concurrent consistency in one Session is owned by NativeMLX.SessionGenerationGate.
///
/// Session / KV layering principles:
///
/// 1. HTTPServer only determines which logical Session a request belongs to.
/// 2. HTTPServer does not infer a Session from messages.
/// 3. HTTPServer does not merge SessionIds across requests for KV reuse.
/// 4. Physical KV reuse is decided by NativeMLX / KV Runtime from the actual token
///    prefix, tool fingerprint, runtime lineage, and similar conditions.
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
/// Not part of the design:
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
/// StoredResponse holds only protocol-level logical history, not Physical KV.
/// Whether Physical KV is reused is decided by NativeMLX from the actual token prefix /
/// tool fingerprint / runtime lineage.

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
        /// Root scope this turn resolved against. Reuse serves an answer only
        /// within the scope it was settled under.
        let rootIDs: [String]
        /// This request continues a tool exchange: the tail after the last user
        /// message carries a tool result. Such a turn must generate; it is never
        /// served from the settled answer of the question that led into it.
        let toolContinuation: Bool
        /// Fix 1: pre-substitution snapshot for the post-admission coverage
        /// refresh. nil when substitution is OFF or there is no genuine need.
        var presubstitution: PresubstitutionRender?
        /// A replay freeze handed back an earlier demand, and today's retrieval
        /// renders the same block. Settlement then binds the candidate demand so
        /// the next exact repeat finds the answer it just produced.
        var renderedBlockMatchesCandidate = false
    }

    /// The IS consumption contract rewrites the text of the first block:
    /// `contract + "\n\n" + original`. The element keeps its role and index and
    /// no message is added; an inserted message would move every following byte
    /// and force a cold prefill. Contract first, client text behind it, so the
    /// block still reads as a system instruction and its bytes are stable.
    ///
    /// Mount target: `system`/`developer` when the client sends one. qoder, zcode
    /// and the desktop codex client send none and open with their own `user`
    /// block (environment, AGENTS.md, first question), so the contract rides that
    /// first block — a compatibility path, not a second ruling: the first block
    /// is what these clients resend byte-identically every turn.
    ///
    /// The text is read from `contract@owner`, never hardcoded here; re-recording
    /// the contract is the intended way to change what agents are told.
    nonisolated static func consumingContractMessages(
        _ messages: [JSONValue],
        claim: String,
        noteID: String
    ) -> [JSONValue] {
        let marker = "[VeriCarry IS 消费协议]"
        guard !claim.isEmpty else { return messages }
        guard var first = messages.first?.object,
              let role = first["role"]?.string,
              role == "developer" || role == "system" || role == "user",
              let content = first["content"]
        else {
            let role = messages.first?.object?["role"]?.string ?? "none"
            RuntimeTraceLogger.shared.trace(
                "[CONTRACT] skipped reason=no_instruction_block role=\(role)")
            return messages
        }
        let body = content.messageText
        guard !body.contains(marker) else { return messages }
        first["content"] = .string(
            marker + " note_id: " + noteID + "\n" + claim + "\n\n" + body)
        // The anchor is a position, and the log must say what sits there: a
        // system/developer block (the client sent `instructions`), or one of the
        // client's own user blocks — and if it is a user block, whether the
        // classifier calls it a turn (a compaction can drop it) or a carrier.
        let shape = Self.userBlockKinds(in: messages)
        let anchorKind = shape.kinds[0]?.rawValue ?? "-"
        // Where the client's own envelope blocks sit, and where the question is.
        // A carrier is the only user block besides the question that the client
        // keeps re-sending; whether it can serve as the anchor depends on whether
        // its index stays put between turns.
        let carrier = shape.kinds
            .filter { $0.key > 0 && ($0.value == .carrierTag || $0.value == .carrierPrefix) }
            .min { $0.key < $1.key }
            .map { "\($0.key):\($0.value.rawValue)" } ?? "-"
        RuntimeTraceLogger.shared.trace(
            "[CONTRACT] applied note=\(RuntimeTraceLogger.short(noteID)) "
                + "bytes=\(claim.utf8.count) mode=replace anchor=\(role)/\(anchorKind)"
                + " carrier=\(carrier) question=\(shape.question.map(String.init) ?? "-")")
        var rendered = messages
        rendered[0] = .object(first)
        return rendered
    }

    /// Owner policy, read the same way the MCP handshake reads it. A missing or
    /// unreadable contract is not an error here: the turn proceeds without the
    /// block rather than failing retrieval over a note.
    static func ownerConsumptionContract(_ db: ESISDatabase) -> (claim: String, noteID: String)? {
        guard let note = try? db.currentProjectNote(
            kind: ESISDatabase.scopedKind("contract", scope: ESISDatabase.ownerNamespace)),
              !note.claim.isEmpty
        else { return nil }
        return (note.claim, note.noteID)
    }

    enum ContractRelayWire {
        case chat
        case responses
        case anthropic
    }

    /// A cloud route forwards the client's own body upstream, so the contract has
    /// to be written into that body's system slot or the upstream model never sees
    /// it: `instructions` (responses), `system` (anthropic), or the leading
    /// `system` message (chat). The slot's text is replaced with contract +
    /// original; the client's own request stays as it was on its side.
    static func carryingContract(
        _ json: [String: Any], wire: ContractRelayWire
    ) -> [String: Any] {
        guard let stored = Self.ownerConsumeContractFromStore() else { return json }
        return carryingContract(json, wire: wire, claim: stored.claim, noteID: stored.noteID)
    }

    static func carryingContract(
        _ json: [String: Any], wire: ContractRelayWire, claim: String, noteID: String
    ) -> [String: Any] {
        let marker = "[VeriCarry IS 消费协议]"
        guard !claim.isEmpty else { return json }
        let block = marker + " note_id: " + noteID + "\n" + claim
        var body = json
        switch wire {
        case .responses:
            let existing = body["instructions"] as? String ?? ""
            guard !existing.contains(marker) else { return json }
            body["instructions"] = existing.isEmpty ? block : block + "\n\n" + existing
            RuntimeTraceLogger.shared.trace(
                "[CONTRACT] relay wire=responses slot=instructions bytes="
                    + "\(claim.utf8.count)")
        case .anthropic:
            switch body["system"] {
            case let text as String:
                guard !text.contains(marker) else { return json }
                body["system"] = block + "\n\n" + text
            case let blocks as [[String: Any]]:
                guard !blocks.contains(where: {
                    ($0["text"] as? String)?.contains(marker) == true
                }) else { return json }
                body["system"] = [["type": "text", "text": block]] + blocks
            default:
                body["system"] = block
            }
            RuntimeTraceLogger.shared.trace("[CONTRACT] relay wire=anthropic slot=system")
        case .chat:
            var messages = body["messages"] as? [[String: Any]] ?? []
            var inserted = 0
            if var first = messages.first, (first["role"] as? String) == "system" {
                if let text = first["content"] as? String {
                    guard !text.contains(marker) else { return json }
                    first["content"] = block + "\n\n" + text
                } else if let parts = first["content"] as? [[String: Any]] {
                    first["content"] = [["type": "text", "text": block]] + parts
                } else {
                    first["content"] = block
                }
                messages[0] = first
            } else {
                messages.insert(["role": "system", "content": block], at: 0)
                inserted = 1
            }
            body["messages"] = messages
            RuntimeTraceLogger.shared.trace(
                "[CONTRACT] relay wire=chat slot=messages[0] inserted=\(inserted)")
        }
        return body
    }

    private static func ownerConsumeContractFromStore() -> (claim: String, noteID: String)? {
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false)
        else { return nil }
        return Self.ownerConsumptionContract(db)
    }

    /// Close only an uncompleted local user row. Successful settlement, reuse,
    /// incomplete and tool-loop chat writes have already moved the row out of
    /// pending, so this terminalization is intentionally idempotent.
    func terminalizePendingInfoTurn(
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
    static func chatTurnTerminalOnCancel(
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
        let header = headers.first { $0.key.lowercased() == "x-vericarry-aux" }?.value
        let candidates: [Any?] = [
            header,
            (json["metadata"] as? [String: Any])?["vericarry_aux"],
            (json["client_metadata"] as? [String: Any])?["vericarry_aux"],
        ]
        for candidate in candidates {
            guard let candidate else { continue }
            if let value = candidate as? Bool { return value }
            if let value = candidate as? String {
                switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "1", "true", "yes": return true
                case "0", "false", "no": return false
                default:
                    throw InformationToolError.invalidArguments("x-vericarry-aux must be a boolean")
                }
            }
            throw InformationToolError.invalidArguments("x-vericarry-aux must be a boolean")
        }
        return false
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

    /// Does this user block carry a conversation instead of asking one question?
    /// A title/suggestion call hands over the history it wants summarised inside
    /// a single user message. Two envelopes are in use: `User:`/`Assistant:`
    /// lines (the shape `embeddedPrimaryQuestion` already reads) and a
    /// `<conversation>` block with `<user>`/`<assistant>` tags (minimax
    /// 2026-12-11 17:28:25). This is a shape reading, not a keyword match: the
    /// tags only count when both ends of the envelope are present, and a lone
    /// `User:` line is a user speaking ("User: 你好" as a first question), not a
    /// transcript.
    nonisolated static func carriesConversationTranscript(_ text: String) -> Bool {
        if embeddedPrimaryQuestion(text) != nil {
            let hasAnswerLine = text.components(separatedBy: .newlines).contains {
                let line = $0.trimmingCharacters(in: .whitespaces)
                return line == "Assistant:" || line.hasPrefix("Assistant: ")
            }
            if hasAnswerLine { return true }
        }
        let lowered = text.lowercased()
        return lowered.contains("<conversation>")
            && lowered.contains("</conversation>")
            && lowered.contains("<user>")
            && lowered.contains("<assistant>")
    }

    static func settlementDeclaration(
        from json: [String: Any], headers: [String: String]
    ) -> (identity: ESISDatabase.DeclaredSourceIdentity, key: String?) {
        let metadata = json["metadata"] as? [String: Any]
        let clientMetadata = json["client_metadata"] as? [String: Any]
        func declared(_ field: String) -> String? {
            let header = headers["x-vericarry-" + field.replacingOccurrences(of: "_", with: "-")]
            let candidates: [Any?] = [
                metadata?["vericarry_" + field], clientMetadata?["vericarry_" + field], header,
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
    /// wire, the session, or the content. `metadata.vericarry_request_scope` (or
    /// the `X-VeriCarry-Request-Scope` header) set to `internal` marks a client
    /// bookkeeping call — rollout analysis, title generation, memory extraction
    /// — which never becomes ordinary conversation memory or a settled result.
    /// Such a call is not recorded as a turn at all: it is not a conversation,
    /// and storing it produced fake question/answer pairs in the space.
    /// Anything else stays an ordinary turn.
    static func turnEligibility(
        from json: [String: Any], headers: [String: String]
    ) -> ESISDatabase.ChatTurnEligibility {
        // Not inferred from the output cap: a short answer is still an answer, and
        // a client that wants a one-word reply sets a small cap for it. Reading the
        // cap as "this must be a label" silently deleted every such turn from
        // memory (no ledger row, no settlement, no reuse) — reproduced 2026-12-09
        // by the capped-turn E2E, whose 12-token answer never reached the IS path.
        let declared = [
            (json["metadata"] as? [String: Any])?["vericarry_request_scope"] as? String,
            (json["client_metadata"] as? [String: Any])?["vericarry_request_scope"] as? String,
            headers["x-vericarry-request-scope"],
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

    /// Env-gated provenance capture for a client's per-request declaration
    /// channel. Default off. Header names are safe to record; values are
    /// limited to a non-sensitive allowlist and never include credentials,
    /// cookies, or arbitrary client metadata.
    static func traceClientProvenance(headers: [String: String]) {
        guard ProcessInfo.processInfo.environment["VERICARRY_TRACE_CLIENT_HEADERS"] == "1"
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
                      "x-vericarry-request-scope"]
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

    /// Tool continuation check prefers ingress-normalized semantic surface (shared by
    /// all three); falls back to wire only when outside the IR (`ingress == nil`).
    static func toolContinuation(
        _ messages: [JSONValue], ingress: IRNormalization?
    ) -> Bool {
        ingress?.conversation.continuesToolExchange ?? isCurrentToolContinuation(messages)
    }

    /// Resolve the turn's information demand BEFORE generation and persist the
    /// user message. The returned messages may carry a bounded, digest-verified
    /// Information-Space context block. A stable information scope is used when
    /// the client supplies no session: it groups stored chat only and never
    /// changes the protocol execution session feeding the model runtime.
    /// A failed pre-generation IS read does not reject the turn.
    ///
    /// Nothing readable means nothing to inject: fall back to the client's array
    /// and generate with full context. Swallow only carrier/requirement errors; invalid
    /// root_ids and other argument errors still throw because the client must fix them.
    ///
    /// detail uses `String(describing:)`, not `localizedDescription`: it compresses
    /// `.sql("FOREIGN KEY constraint failed")` into `DatabaseError error 2`, leaving only
    /// an error number at the 503 site with no way to identify the failing statement.
    nonisolated static func prepareInfoTurnDegrading(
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

    /// An empty resolution for a turn that can only be served from an answered
    /// demand. The fallback is taken only when the reuse gate would accept this
    /// exact question; every guard stays in `InformationLoop.reusableAnswer`.
    private static func reuseOnlyResolution(
        loop: InformationLoop,
        after error: Error,
        sessionID: String,
        query: String,
        rootIDs: [String],
        identity: SettlementIdentityBinding.Identity
    ) throws -> InformationLoop.Resolution {
        guard (try? loop.reusableAnswer(
            sessionID: sessionID, query: query, rootIDs: rootIDs,
            identity: identity)) != nil
        else { throw error }
        RuntimeTraceLogger.shared.trace(
            "[IS_REUSE_FALLBACK] reason=resolve_failed"
                + " session=\(RuntimeTraceLogger.short(sessionID))"
                + " detail=\(String(describing: error))")
        return InformationLoop.Resolution(
            demandID: "", stateID: nil, reused: false, hits: [],
            inputDigest: "", resultSHA256: "", retrievalSettlementID: "",
            itemIDs: [])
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
        // The wire the client spoke, carried into the shape reading: the same array
        // arrives as chat, Responses or Anthropic messages, and the report has to
        // say which one it read.
        let wire = Self.wireName(json: json)
        if json["turn_index"] != nil {
            throw InformationToolError.invalidArguments(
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
        // The client's compaction summary is appended AFTER the in-flight
        // question, so it is the last user message but it is not a demand: it
        // carries the history the client just dropped. Settling onto it would
        // record the summary as this turn's question (and the next turn's
        // question too), while the real question one slot earlier loses its
        // answer. The genuine question is the last user message that is neither
        // an envelope nor that summary.
        let needIndex = Self.lastGenuineQuestionIndex(in: messages)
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
        // Session identity is question-independent, and the question-less exit below needs it.
        let requestedInfoSession = sessionID
            ?? resolveExplicitSession(from: json, headers: headers)
            ?? resolveThreadId(from: json, headers: headers).map { "codex-thread:\($0)" }
            ?? Self.informationScope(agentId: agentId, messages: messages)
        let infoSession = Self.scopedClientSessionID(
            requestedInfoSession, clientIdentityID: clientIdentityID)
        // Fingerprint the leading system/developer block against the session's
        // first-seen one. A client's side call (qoder title/suggestion)
        // re-sends the question with a different system prompt; the
        // conversation turn keeps it byte-identical. The reading is also the
        // side-call classifier below.
        var sideCallSurface: (matches: Bool, firstSighting: Bool, fingerprint: String)?
        if !rawQuery.isEmpty, let needIndex {
            let surface = Self.leadingSurfaceFingerprint(messages, before: needIndex)
            if surface.roles > 0 {
                // Read the baseline, do not write it here: this request may turn
                // out to be a side call, and a side call opens no occurrence —
                // not the session surface, not a turn, not the block or index.
                let baseline = ISContextLedger.shared.surfaceBaseline(scope: infoSession)
                let firstSighting = baseline == nil
                let matches = baseline.map { $0 == surface.fingerprint } ?? true
                sideCallSurface = (matches, firstSighting, surface.fingerprint)
                RuntimeTraceLogger.shared.trace(
                    "[PREFIX_SHAPE] session=\(RuntimeTraceLogger.short(infoSession))"
                        + " base=" + String((baseline ?? "").prefix(8))
                        + " fp=" + String(surface.fingerprint.prefix(8))
                        + " match=\(matches ? 1 : 0)"
                        + " roles=\(surface.roles)"
                        + " tools=\(tools?.count ?? 0)")
            }
        }
        // No question = tool-loop continuation: nothing anchors an interval, but the legs carry the bytes.
        guard !rawQuery.isEmpty else {
            guard let db = try? ESISDatabase(
                url: ManagedPaths.databaseURL, createIfNeeded: true),
                  (try? db.runMigrations()) != nil
            else { return (messages, nil) }
            // The continuation request resends the same instruction block as the
            // turn that started the loop: the contract must ride both, or the
            // first tool leg lands on a prefix that lost ~700 bytes at index 0.
            var contracted = messages
            if let contract = Self.ownerConsumptionContract(db) {
                contracted = Self.consumingContractMessages(
                    messages, claim: contract.claim, noteID: contract.noteID)
            }
            guard Self.digestPrefixSubstitutionEnabled else { return (contracted, nil) }
            let folded = elementOnlySubstitutedMessages(
                sessionID: infoSession, original: messages, messages: contracted,
                windowTokens: ModelContextWindow.tokens(for: selectedModelID),
                wire: wire)
            return (folded ?? contracted, nil)
        }
        // Retrieval, the demand row and the reuse key are keyed on the question,
        // not the client's per-turn envelope: envelope terms pollute the
        // extracted terms with greetings and code, so the answer ignores the
        // information space it just searched.
        let embeddedQuestion = Self.embeddedPrimaryQuestion(rawQuery)
        let query = InformationLoop.retrievalQuery(from: embeddedQuestion ?? rawQuery)
        let auxDeclared = try Self.auxiliaryDeclared(json: json, headers: headers)
        let db = try ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: true)
        try db.runMigrations()
        perfMark("db")

        // A side call is the client asking one question beside the conversation.
        // Three structural readings decide it: no tool list, no assistant/tool
        // element, and a leading surface that differs from the session's. The
        // question text is not one of them — a client that changes its system
        // prompt and asks something new is still a side call when the request
        // has no real-turn shape (ruling 2026-12-12).
        //
        // It returns here, before the IS block and before the digest baseline:
        // the pass-through is the whole treatment. Booking it would leave an
        // empty-answer turn whose text anchors nothing (qoder 2026-12-11
        // 16:53:51 / 16:54:54; the same event at 21:12:12 booked turn 254 and
        // wedged the session on anchor_order for 1,420 requests).
        if let surface = sideCallSurface {
            // The supplements are read only where the structural readings cannot
            // decide on their own: a first sighting has no baseline to compare.
            let repeats = surface.firstSighting
                && ((try? db.latestUserQuestionText(sessionID: infoSession)) ?? nil) == query
            if Self.isSideCall(
                messages: messages, tools: tools, surfaceMatches: surface.matches,
                firstSighting: surface.firstSighting,
                carriesTranscript: Self.carriesConversationTranscript(rawQuery),
                repeatsStoredQuestion: repeats) {
                RuntimeTraceLogger.shared.trace(
                    "[SIDE_CALL] session=\(RuntimeTraceLogger.short(infoSession))"
                        + " fp=" + String(surface.fingerprint.prefix(8))
                        + " tools=\(tools?.count ?? 0)"
                        + " action=pass_without_block_or_turn")
                return (messages, nil)
            }
            if surface.firstSighting || !surface.matches {
                RuntimeTraceLogger.shared.trace(
                    "[PREFIX_SHAPE] session=\(RuntimeTraceLogger.short(infoSession))"
                        + " action=keep_turn reason="
                        + (surface.firstSighting ? "first_sighting" : "surface_changed"))
                // A kept turn establishes or moves the session's surface (a
                // model switch, an edited system prompt); the side call may not.
                // Re-baselining here is what keeps the next comparison honest
                // instead of reporting the same mismatch for the rest of the
                // session (gpt-6 audit 2026-12-11).
                ISContextLedger.shared.adoptSurface(
                    scope: infoSession, fingerprint: surface.fingerprint)
            }
        }

        let eligibility = Self.turnEligibility(from: json, headers: headers)
        if MessageSignatureDiagnostics.enabled, let diagnosticRequestID {
            let envelopeIndices = messages.indices.filter { index in
                messages[index].object?["role"]?.string == "user"
                    &&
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
        // Internal actions do not retrieve and do not become sessions.
        //
        // Turn summaries, titles, and memory extraction ask not "what is in the space"
        // but "what does this text say". Injecting 7,550 B of context (~2,500 tokens,
        // about 7 s cold prefill) plus 2 s retrieval adds nothing to a summary;
        // recording it as a session would also leave a fake Q&A pair per summary
        // (394 lines of info-* sessions).
        //
        // The decision lives in `ChatTurnEligibility.skipsContextAssembly`; do not
        // infer it here. On the import path, standing is audit-only.
        if eligibility.skipsContextAssembly { return (messages, nil) }
        let declaration = Self.settlementDeclaration(from: json, headers: headers)
        Self.traceClientProvenance(headers: headers)
        // Timing: one `[IS_PHASE]` line attributes the turn's resolve time to a source.
        let phaseMarks = ISPhaseMarks()
        let loop = InformationLoop(database: db) { phase, ms in
            phaseMarks.items.append("\(phase)=\(ms)ms")
        }
        let producer = selectedModelID == modelId ? informationTurnProducer?() : nil
        let rootIDs: [String]
        if let rawRootIDs = json["root_ids"] {
            guard clientIdentityID == ESISDatabase.ownerNamespace,
                  let values = rawRootIDs as? [String],
                  values.allSatisfy({ !$0.isEmpty }),
                  Set(values).count == values.count else {
                throw InformationToolError.invalidArguments(
                    "root_ids must be a unique string array in the owner IS namespace")
            }
            rootIDs = values
        } else if let rawRootID = json["root_id"] {
            guard clientIdentityID == ESISDatabase.ownerNamespace,
                  let value = rawRootID as? String, !value.isEmpty else {
                throw InformationToolError.invalidArguments(
                    "root_id must be a non-empty string in the owner IS namespace")
            }
            rootIDs = [value]
        } else {
            rootIDs = []
        }
        // The turn this block is attached to: the genuine information need, never the
        // trailing block. A client that appends its own compaction summary after the
        // question leaves the summary as the last `user` message; attaching there
        // writes the IS context into the very block the client is about to replace.
        // The need index is also the stable mid-chain position the engine already
        // committed, so the frozen block replays byte-identical and the prefix holds.
        // Falling back to the trailing user covers only an array with no question.
        let target = needIndex
            ?? messages.lastIndex(where: { $0.object?["role"]?.string == "user" })
        let turnText = target.flatMap { messages[$0].object?["content"]?.messageText } ?? query
        // The occurrence the block is rendered into. A nil target appends a new
        // message at the end, so its index is the original message count.
        let contextIndex = target ?? messages.count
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
        // A settled answer is served from the IS, not from this retrieval. If
        // the resolve fails while the exact question already has a valid
        // answered demand, keep the turn so the reuse gate can still serve it.
        // Degrading to turn=nil here used to skip the gate and regenerate on a
        // loaded runner (#506); the fallback reads only the answer's own
        // settlement chain and never relaxes a reuse guard.
        var reuseOnlyFallback = false
        let candidateResolution: InformationLoop.Resolution
        do {
            // Exclude this demand's own footprint from the freshness snapshot:
            // its answered settlement summaries plus its own question rows and
            // the assistant output under them, answered or not (a tool loop's
            // narration is its own output, not new knowledge). New information
            // in any other session, file, or settlement remains part of the
            // demand, so the reuse gate still sees a genuinely changed scope.
            let reuseExclusions = try loop.answerReuseExclusions(
                sessionID: infoSession, query: query)
            perfMark("excl")
            candidateResolution = try loop.resolve(.init(
                sessionID: infoSession, clientIdentityID: clientIdentityID,
                query: query, rootIDs: rootIDs,
                includeRoots: clientIdentityID == ESISDatabase.ownerNamespace,
                includeChat: true,
                chatSessionIDs: [], excludeItemIDs: reuseExclusions,
                excludedChatSessionIDs: [infoSession], limit: 30,
                retainingDemandID: retained))
        } catch let error as ESISDatabase.DatabaseError {
            candidateResolution = try Self.reuseOnlyResolution(
                loop: loop, after: error, sessionID: infoSession, query: query,
                rootIDs: rootIDs, identity: producer?.identity ?? .absent)
            reuseOnlyFallback = true
        } catch let error as ESISDatabase.InformationDemandError {
            candidateResolution = try Self.reuseOnlyResolution(
                loop: loop, after: error, sessionID: infoSession, query: query,
                rootIDs: rootIDs, identity: producer?.identity ?? .absent)
            reuseOnlyFallback = true
        }
        perfMark("resolve")
        RuntimeTraceLogger.shared.trace(
            "[IS_PHASE] scope=\(RuntimeTraceLogger.short(infoSession)) "
                + phaseMarks.items.joined(separator: " "))
        let candidate = loop.contextBlock(candidateResolution)
        // The prompt carries the consumption contract and this turn's retrieval,
        // nothing else from the IS. The project brief is a retrieval source — one
        // of the layers keyword search reads (brief paragraph, digest, full text,
        // keys) — not a preamble every request has to pay for. An index of it here
        // is IS content the model cannot use without asking anyway, and it shifts
        // the prefix whenever the brief is re-recorded.
        perfMark("render")
        var snapshot = reuseOnlyFallback
            ? ISContextLedger.Snapshot(
                block: "", resolution: candidateResolution,
                isReplay: false, candidateChanged: false)
            : (Self.contextFreezingEnabled
                ? ISContextLedger.shared.stabilize(
                    scope: infoSession, userText: turnText, index: contextIndex,
                    block: candidate, resolution: candidateResolution)
                : ISContextLedger.Snapshot(
                    block: candidate, resolution: candidateResolution,
                    isReplay: false, candidateChanged: false))
        var refreshedFrozen = false
        // Owner ruling 2026-12-11: a frozen block is replaced at a question
        // boundary, never mid-loop. A new question is a new occurrence (new key),
        // so it freezes from today's retrieval anyway; the same question replays
        // the bytes it was rendered with even when the space has moved, because
        // the model already read them and the demand they settle against is the
        // one they were rendered for. Rewriting there re-prefills every message
        // after the question — 82 of 93 in a live zcode loop (lcp=10) for a
        // +362 B edit. The one remaining reason to refresh is a demand that can
        // no longer settle: those bytes would bind a settlement to a dead demand.
        if !reuseOnlyFallback, held != nil, retained == nil {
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
        // Six-character compression: scope and demand are 32/64-bit hex, so the
        // full form only lengthens the line; when equal, keep one copy.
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

        // Every turn gets its own row, except when the round is still open: a leg
        // re-sends the round's question, and a client that does not mark its leg
        // as a continuation re-sends it too. Both adopt that round's row and
        // request id instead of appending a second question. One round keeps one
        // question/answer pair, which is what the digest ledger counts.
        //
        // A live turn that may later be digested needs its user and assistant
        // rows joined by the ledger's request_id — the scheduler's source
        // verification refuses unpaired rows. Only ordinary turns can reach the
        // ledger, so internal bookkeeping keeps request_id NULL.
        var adopted: (userMessageID: Int64, requestID: String?)?
        if eligibility == .ordinary {
            adopted = try db.openRoundRow(sessionID: infoSession, question: query)
        }
        let liveRequestID: String? = adopted?.requestID ?? (
            Self.digestPrefixSubstitutionEnabled && eligibility == .ordinary
                ? "live-\(UUID().uuidString.lowercased())" : nil)
        let userMessageID: Int64
        if let adopted {
            userMessageID = adopted.userMessageID
            RuntimeTraceLogger.shared.trace(
                "[ROUND_ADOPT] session=\(RuntimeTraceLogger.short(infoSession)) "
                    + "user_row=\(adopted.userMessageID) action=same_pair")
        } else {
            userMessageID = try db.appendChatMessage(
                sessionID: infoSession, role: "user", content: query,
                model: selectedModelID, createdAt: Date(), eligibility: eligibility,
                requestID: liveRequestID)
        }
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
            transcriptAuxiliary: embeddedQuestion != nil,
            rootIDs: rootIDs,
            toolContinuation: toolContinuation)
        turn.renderedBlockMatchesCandidate = !snapshot.candidateChanged
        // Rendering array only: `original` keeps the client bytes for anchoring,
        // `augmented` is what the engine sees. The contract is attached before the
        // pre-substitution snapshot so a post-admission re-render reproduces it.
        var augmented = messages
        if let contract = Self.ownerConsumptionContract(db) {
            augmented = Self.consumingContractMessages(
                messages, claim: contract.claim, noteID: contract.noteID)
        }
        func attach(_ block: String, at index: Int) {
            guard !block.isEmpty, var object = augmented[index].object,
                let content = object["content"]
            else { return }
            // Write back canonical .string: both sides of the injection point must
            // agree on one form (IS frozen key / engine prefix); multipart converges.
            //
            // The block goes IN FRONT of the question, not behind it. Behind it, the
            // last bytes the model reads are protocol prose rather than a request:
            // a 35B with thinking forced off answered exactly that way — "No response
            // requested." after an 82 s prefill (01a25630, 2026-12-08 23:05), while
            // the same prompt shape produced 24 tool calls two hours earlier. The
            // ledger key is the raw user text (`turnText`), so this is composition
            // only: the frozen block, its replay and the prefix stay as they were.
            object["content"] = .string(block + "\n\n" + content.messageText)
            augmented[index] = .object(object)
        }
        // The block must not be re-retrieved per turn into a committed message:
        // the engine reuses its prefix only while every rendered message stays
        // byte-identical, and a fresh block forces a full cold prefill
        // (mode=cold, cacheHitTokens=0). Older user turns already carry their
        // frozen block in the engine's ledger, so replay exactly what was
        // committed for them.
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
        // The digest chain replaces the settled history only after the ordinary
        // rendering is complete, so every existing attachment (frozen replay,
        // current context block) is either kept in the frontier slice or
        // deliberately discarded with the history it belonged to.
        let diagnosticsEnabled = MessageSignatureDiagnostics.enabled
            && diagnosticRequestID != nil
        let diagnosticPreSubstitution = diagnosticsEnabled ? augmented : nil
        var substitutionAttempted = false
        var substitutionReturned = false
        var substitutionChanged = false
        var substitutionFailed = false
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
                    windowTokens: ModelContextWindow.tokens(for: selectedModelID),
                    wire: wire)
                if let substituted = rendered {
                    RuntimeTraceLogger.shared.trace(
                        "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(infoSession)) "
                            + "substituted=1 messages=\(substituted.count)")
                    Self.traceRenderedShape(
                        sessionID: infoSession, rendered: substituted, emit: true)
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

    /// Does the array carry a conversation element — an assistant or tool message
    /// with text? A title/suggestion request is system + question only; a real
    /// turn (including a tool-loop continuation) always carries one.
    nonisolated static func carriesConversation(_ messages: [JSONValue]) -> Bool {
        messages.contains { message in
            guard let role = message.object?["role"]?.string,
                  role == "assistant" || role == "tool" else { return false }
            return !(message.object?["content"]?.messageText ?? "").isEmpty
        }
    }

    /// A one-shot question asked beside the conversation: the client's title or
    /// suggestion call. Three structural readings decide it on their own — no
    /// tool list, no conversation element, and a leading surface that differs
    /// from the session's. The tool list and the conversation element are what
    /// separate it from a real turn that follows a client-side compaction: the
    /// compacted prompt also has a different surface and few messages, but an
    /// agent's turn still carries one of the two.
    ///
    /// A session's first request has no surface to compare against, so a
    /// suggestion call that opens its own session matches its own baseline. The
    /// transcript it carries — or a repeat of the question the session just
    /// stored, when a bounded baseline was evicted — is the supplement there: a
    /// message that hands over the history (`User:`/`Assistant:` lines or a
    /// `<conversation>` block) is not a user question, and it keeps neither the
    /// IS block nor a turn (minimax 2026-12-11 17:28:25 booked one as turn 1).
    /// Neither supplement is an entry on its own, and the question text is never
    /// a substitute for the structural readings.
    nonisolated static func isSideCall(
        messages: [JSONValue], tools: [JSONValue]?, surfaceMatches: Bool,
        firstSighting: Bool = false, carriesTranscript: Bool = false,
        repeatsStoredQuestion: Bool = false
    ) -> Bool {
        guard tools?.isEmpty ?? true, !carriesConversation(messages) else { return false }
        if !surfaceMatches { return true }
        return firstSighting && (carriesTranscript || repeatsStoredQuestion)
    }

    /// Settle the produced turn: chat text into the IS, then one authoritative
    /// transaction for ES state + settlement + producer identity + advancement.
    ///
    /// `completion` is the engine's verdict for THIS turn: a turn that did not
    /// finish stays in the conversation but registers no settlement, so it can
    /// never be served later as a settled, reusable answer.
    ///
    /// `producedToolCalls` marks an intermediate turn of a tool loop — narration
    /// the client is about to continue, not an answer. Settled with full producer
    /// bindings, a short progress line becomes a candidate reusable answer. The
    /// conversation line is still stored; only the claim that this text answers
    /// the demand is withheld.
    @discardableResult
    func settleInformationTurn(
        _ turn: InformationTurn,
        assistantText: String,
        completion: GenerationCompletion,
        producedToolCalls: Bool = false,
        toolCallArguments: [String] = []
    ) throws -> LiveDigestJob? {
        let text = assistantText.trimmingCharacters(in: .whitespacesAndNewlines)
        // The client's own compaction round trip is not a conversation turn: the
        // "question" is the compactor's instruction and the "answer" is the
        // summary that replaces the history. Serving it completes the request;
        // it must take no turn number and write no digest, or every compaction
        // lands two phantom turns in the ledger (13 of 36 on session 01a24438).
        // Commit the transcript row so the pending turn does not terminalize as
        // failed — same rule the tool-leg path below applies.
        if Self.isClientCompactionRequest(turn.query) {
            do {
                _ = try turn.db.commitChatTurn(
                    sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                    assistantText: text, model: turn.modelID,
                    createdAt: Date(),
                    eligibility: turn.eligibility, requestID: turn.requestID)
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[CHAT_COMMIT_REJECT] wire=chat reason=\"\(error)\" "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) committed=0")
                throw error
            }
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_SKIP] wire=chat reason=compaction_call "
                    + "session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "settlement_written=0 turn_index=0")
            return nil
        }
        // A leg's text can be its own tool-argument JSON. qoder's first leg on
        // 0e124ca9 wrote {"title":"更新 VeriCarry 代码图谱"} as content plus a tool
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
            // (`[SETTLE_SKIP] wire=responses reason=tool_leg`).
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
                rendered: turn.renderedResolution, candidate: turn.candidateResolution,
                sameRenderedBytes: turn.renderedBlockMatchesCandidate)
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
            // A newer resolution of the same question retires the demand this
            // prompt was rendered from. The answer is real — it was generated
            // against the rendered bytes — but it can no longer be claimed as that
            // demand's settlement. That is a missing settlement, not a failed turn:
            // keep the conversation line and let the client see its answer. Never
            // turn a delivered answer into `reason=unknown`.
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

    /// Live HTTP turns never enter the MCP turn ledger, so the idle digest
    /// scheduler has no source for them. Record the settled genuine question as
    /// the next ledger turn and hand it to the scheduler: one digest per genuine
    /// question, never per tool-loop narration leg (those take the commit-only
    /// path). Derived work must never fail the settled turn.
    /// A lost in-flight job is recovered by the `undigestedTurns` backfill: the
    /// ledger row and the `request_id`-paired chat rows are durable, so the
    /// repairable-source predicate finds the turn again.
    /// Returns the queued job so the handler can also digest it warmly while the
    /// engine is still hot. The queue entry stays: it is the fail-open fallback,
    /// and the drain's source guard turns it into a cheap no-op once the warm
    /// write lands.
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
        ProcessInfo.processInfo.environment["VERICARRY_DIGEST_WARM"] != "0"
    }

    /// Warm digest: the answer was just generated and the engine is still warm,
    /// so summarize the in-memory Q+A now instead of waiting for the idle async
    /// drain. The digest is a substitution artifact on the context-compression
    /// critical path, not a search-index side product, so the post-answer warm
    /// window belongs to it. recordDigestAndAssign writes the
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
        // The summary is mechanical: zero model calls, millisecond latency, no backend
        // held, so it never competes with inference for the GPU; against a model-made
        // summary the only difference is polish, not correctness. Hence no mechanical-
        // first, model-upgrade-later path: the upgrade would break a folded prefix.
        //
        // A failed write stays in the IS gap; the async drain's fail-open path retries.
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
                insertIfAbsent: true,
                memory: (job.question, job.answer), sourceModel: modelId)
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
    private func chatVericarryBlock(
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

    // MARK: - Reasoning exposure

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
        let riskNotices: [SettlementRiskNotice]
    }

    /// The `vericarry` block for a zero-call reuse. Payload/freshness findings ride
    /// with the result: the client sees that the basis moved without the text
    /// being regenerated. Only a missing record or empty value is not served.
    func reuseVericarryBlock(_ reuse: ReusableAnswer) -> [String: Any] {
        var block: [String: Any] = [
            "answer_reuse": true,
            "model_calls": 0,
            "settlement_id": reuse.settlementID,
            "demand_id": reuse.demandID,
            "source_state_id": reuse.sourceStateID,
        ]
        if !reuse.riskNotices.isEmpty {
            block["risk_notices"] = reuse.riskNotices.map {
                [
                    "code": $0.code,
                    "settlement_id": $0.settlementID,
                    "detail": $0.detail,
                ]
            }
        }
        return block
    }

    /// Reuse instead of calling the model is the product behaviour, so the switch
    /// is on by default. `VERICARRY_IS_ANSWER_REUSE=0` is the diagnostic
    /// off-switch: it proves a reading came from the model rather than from the
    /// Information Space.
    static var isAnswerReuseEnabled: Bool {
        ProcessInfo.processInfo.environment["VERICARRY_IS_ANSWER_REUSE"] != "0"
    }

    /// Prefix-stable Information-Space injection is on by default.
    /// `VERICARRY_IS_CONTEXT_FREEZE=0` restores the per-turn fresh block, the
    /// diagnostic channel that proves a `mode=cold` reading came from the
    /// drifting block rather than from something else.
    static var contextFreezingEnabled: Bool {
        ProcessInfo.processInfo.environment["VERICARRY_IS_CONTEXT_FREEZE"] != "0"
    }

    /// Render settled history as the stored digest chain instead of the original
    /// turn text, and schedule a digest for each settled live turn. On by
    /// default: digest-grounded rendering is the product direction, and the
    /// ledger gate plus bounded fail-open keep it safe — no settled digest
    /// falls back to raw rendering, byte-identical to the unsubstituted path.
    /// `VERICARRY_DIGEST_PREFIX_SUBSTITUTION=0` restores raw rendering for
    /// diagnostics. Compaction (`VERICARRY_DIGEST_COMPACTION_KEEP`) stays default
    /// 0 = full digest chain; the triggered-compaction path is research-gated
    /// pending the key-anchored-brief quality gate.
    static var digestPrefixSubstitutionEnabled: Bool {
        ProcessInfo.processInfo.environment["VERICARRY_DIGEST_PREFIX_SUBSTITUTION"] != "0"
    }

    /// Rebuild the vanished history from IS at the fork the client creates when
    /// it compacts its own array, and replace the client's own prose summary
    /// with it. Built once per compaction and frozen, so every later request
    /// replays the same bytes: the digest substitution and the increment then
    /// carry it forward without moving the prefix. On by default;
    /// `VERICARRY_FORK_REBUILD=0` turns it off for an A/B on one session.
    static var forkRebuildEnabled: Bool {
        ProcessInfo.processInfo.environment["VERICARRY_FORK_REBUILD"] != "0"
    }

    /// Answer the client's compaction request from IS instead of calling a model.
    /// On by default; `VERICARRY_COMPACT_ANSWER=0` restores forwarding the prompt
    /// upstream (and then the fork replaces the prose it comes back with).
    static var compactAnswerEnabled: Bool {
        ProcessInfo.processInfo.environment["VERICARRY_COMPACT_ANSWER"] != "0"
    }

    /// Replace the client's own compaction prose with the rebuilt history.
    ///
    /// The client's compaction summary is recognised by its own fixed preamble
    /// ("Another language model started to solve this problem…"), not by a
    /// ledger lookup. The ledger is the wrong oracle: the summary is recorded as
    /// a turn (its sha is the answer of the compaction call and, on the resumed
    /// turn, the question), so "not settled" would skip it while a 1,000-character
    /// AGENTS.md instruction block — never a question — would be the first
    /// candidate and get overwritten instead (measured on session 01a24438,
    /// 2026-12-06 23:10 CST).
    ///
    /// Position: the client appends the summary AFTER the in-flight question, so
    /// at the fork it IS the last user message (index == needIndex). Later turns
    /// append behind it and the same occurrence (scope, index, text sha) replays
    /// the frozen bytes, so the prefix the engine committed never moves.
    // internal (not private): digestSubstitutedCore in HTTPServerDigestRendering.swift calls this.
    static func rebuildCompactedSummary(
        db: ESISDatabase, sessionID: String, original: [JSONValue],
        messages: inout [JSONValue], needIndex: Int, forked: Bool
    ) -> (index: Int, chars: Int, replay: Bool)? {
        guard needIndex >= 0, !original.isEmpty else { return nil }
        let scope = "is-rebuild:" + sessionID
        // The summary rides AFTER the genuine question, so at the fork it sits
        // past needIndex. Scan the whole array, keyed by the preamble; a real
        // question never carries it.
        for index in stride(from: original.count - 1, through: 0, by: -1) {
            guard original.indices.contains(index),
                original[index].object?["role"]?.string == "user"
            else { continue }
            let raw = original[index].object?["content"]?.questionText ?? ""
            // Our own block, written by the compaction answer: those bytes are
            // already what the engine committed, so the fork keeps them. A size
            // floor would drop a block that is only a state head, which is the
            // one case where the fork has nothing else to carry.
            if Self.isRebuildBlock(raw) { return nil }
            guard Self.isClientCompactionSummary(raw) else { continue }
            let sha = TurnDigestText.sourceSHA256(raw)
            if let hit = try? db.loadRenderSnapshot(
                scope: scope, index: index, userTextSHA256: sha)
            {
                if replaceContent(of: &messages, at: index, with: hit.block) {
                    return (index, hit.block.count, true)
                }
                return nil
            }
            guard forked else { continue }
            // First compaction: the whole settled history in one block. Later
            // ones: the previous block's bytes, untouched, plus the turns it did
            // not cover. Rewriting the earlier bytes would break the block's own
            // prefix, which is the only stability a rebuild can offer.
            let previous = try? db.latestRenderSnapshot(scope: scope)
            let after = previous.flatMap { Self.coveredThrough(in: $0.resolutionJSON) } ?? 0
            guard let step = try? db.forkRebuildBlock(
                sessionID: sessionID, afterTurn: after, maxChars: Self.forkRebuildMaxChars)
            else { continue }
            let block =
                after > 0 ? previous.map { $0.block + "\n" + Self.withoutHeader(step.block) }
                    ?? step.block : step.block
            guard !block.isEmpty else { continue }
            _ = try? db.saveRenderSnapshot(
                scope: scope, index: index, userTextSHA256: sha,
                block: block,
                resolutionJSON: "{\"covered_through\":\(step.coveredThrough)}")
            if replaceContent(of: &messages, at: index, with: block) {
                return (index, block.count, false)
            }
            return nil
        }
        return nil
    }

    static let forkRebuildMaxChars = 6000

    /// The watermark the previous block was built against. A missing or older
    /// row reads as zero, which rebuilds in full rather than appending twice.
    static func coveredThrough(in resolutionJSON: String) -> Int {
        guard
            let data = resolutionJSON.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let value = object["covered_through"] as? Int
        else { return 0 }
        return max(0, value)
    }

    /// A delta block keeps the fixed header so it can stand alone if it is the
    /// first one written for a scope; as an appendix the header is dropped.
    static func withoutHeader(_ block: String) -> String {
        guard block.hasPrefix(ESISDatabase.forkRebuildHeader) else { return block }
        return String(block.dropFirst(ESISDatabase.forkRebuildHeader.count))
            .trimmingCharacters(in: .newlines)
    }

    /// Our own rebuild block, as the client now carries it. Same scan as the
    /// client's prose: a user message that opens with this line is a carrier,
    /// never a question.
    static func isRebuildBlock(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .hasPrefix(ESISDatabase.forkRebuildHeader)
    }

    /// Where the compaction answer's own block is filed. It is not a client array
    /// position yet (the client decides that), so it cannot carry one: a negative
    /// index keeps it out of every per-position lookup while still letting the
    /// next answer read its watermark.
    static let compactionAnswerIndex = -1

    /// The answer to one client compaction request, composed from IS only.
    ///
    /// The client substitutes this text for its whole history, so it is the same
    /// carrier the fork would install — and the model call that used to write
    /// 4.5K of prose (14–46 s, 128–152K in tokens, nine times a day) disappears.
    /// Nothing here generates: digests are already settled, and the state head is
    /// read off the request's own tail.
    func compactionAnswerBlock(
        db: ESISDatabase, sessionID: String, messages: [JSONValue]
    ) -> String? {
        let scope = "is-rebuild:" + sessionID
        let state = Self.compactionStateLines(from: messages)
        let previous = try? db.latestRenderSnapshot(scope: scope)
        let after = previous.flatMap { Self.coveredThrough(in: $0.resolutionJSON) } ?? 0
        let step = try? db.forkRebuildBlock(
            sessionID: sessionID, afterTurn: after,
            maxChars: Self.forkRebuildMaxChars,
            stateHead: after == 0 ? state : [])
        let block: String?
        switch (after, previous, step) {
        case (0, _, let step?):
            block = step.block
        case (_, let previous?, let step?):
            let delta = Self.withoutHeader(step.block)
            block = ([previous.block, delta] + state.map { "状态: " + $0 })
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        case (_, let previous?, nil):
            block = previous.block + state.map { "\n状态: " + $0 }.joined()
        default:
            block = nil
        }
        guard let block, !block.isEmpty else { return nil }
        let covered =
            step?.coveredThrough
            ?? previous.flatMap { Self.coveredThrough(in: $0.resolutionJSON) } ?? 0
        _ = try? db.saveRenderSnapshot(
            scope: scope, index: Self.compactionAnswerIndex,
            userTextSHA256: TurnDigestText.sourceSHA256(block), block: block,
            resolutionJSON: "{\"covered_through\":\(covered),\"kind\":\"compact_answer\"}")
        RuntimeTraceLogger.shared.trace(
            "[COMPACT_ANSWER] session=\(RuntimeTraceLogger.short(sessionID))"
                + " chars=\(block.count) covered=t\(covered) after=t\(after)"
                + " state=\(state.count) model_calls=0")
        return block
    }

    /// The live facts the array tail is about to lose: where this window runs,
    /// what it did last, and which tool is in flight. Everything older is in the
    /// block's turn lines; these three are the only things IS does not hold.
    static func compactionStateLines(from messages: [JSONValue]) -> [String] {
        var lines: [String] = []
        if let cwd = messages.lazy.reversed()
            .compactMap({ tag("cwd", in: $0.object?["content"]?.messageText ?? "") }).first
        {
            lines.append("cwd=" + cwd)
        }
        if let last = messages.last(where: {
            $0.object?["role"]?.string == "assistant"
        })?.object?["content"]?.messageText, !last.isEmpty {
            lines.append("上一步：" + clip(last, 200))
        }
        var names: [String] = []
        for message in messages.suffix(8) {
            guard let object = message.object else { continue }
            for call in object["tool_calls"]?.array ?? [] {
                if let name = call.object?["function"]?.object?["name"]?.string {
                    names.append(name)
                }
            }
            if object["type"]?.string == "function_call", let name = object["name"]?.string {
                names.append(name)
            }
        }
        if !names.isEmpty {
            lines.append("在跑：" + Array(names.suffix(3)).joined(separator: ","))
        }
        return Array(lines.prefix(4))
    }

    static func tag(_ name: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(name)>"),
            let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex)
        else { return nil }
        let value = text[open.upperBound..<close.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count <= limit ? flat : String(flat.prefix(limit)) + "…"
    }


    /// Which wire this request arrived on, read off its own fields rather than off
    /// a header: `input` is Responses, `prompt` is Completions, a top-level
    /// `system` beside `messages` is Anthropic Messages, and `messages` alone is
    /// chat. A reading for the shape report; no code path branches on it.
    static func wireName(json: [String: Any]) -> String {
        if json["input"] != nil { return "responses" }
        if json["prompt"] != nil { return "completions" }
        if json["system"] != nil, json["messages"] != nil { return "messages" }
        if json["messages"] != nil { return "chat" }
        return "unknown"
    }

    /// The client's own compaction summary: a user message that opens with this
    /// sentence is the carrier the fork must replace, never a real question. The
    /// opener is a registered shape, not a literal here.
    static func isClientCompactionSummary(_ text: String) -> Bool {
        AgentShapeTable.shared.isNonQuestion(text)
    }

    /// The client's own compaction request. It is served like any completion,
    /// but it is not a conversation turn: its "question" is the compactor's
    /// instruction and its "answer" is the summary that replaces the history.
    static func isClientCompactionRequest(_ text: String) -> Bool {
        AgentShapeTable.shared.opensCompactionRequest(text)
    }

    /// Why a `user` block is not the turn's question, or that it is.
    enum UserBlockKind: String {
        case question
        /// An earlier question the client re-sent with the history.
        case turn
        /// A client envelope block this build strips by tag.
        case carrierTag = "carrier_tag"
        /// A registered non-question opener: a client's compaction summary.
        case carrierPrefix = "carrier_prefix"
        /// Our own rebuilt prefix.
        case rebuildBlock = "rebuild_block"
        /// A summary-sized block behind the last candidate: the client compacted
        /// its own array and worded the summary with an opener the table does not
        /// know yet.
        case trailingSummary = "trailing_summary"
        /// A harness-injected runtime reminder for the turn that is already
        /// running (MiniMax's "[runaway guard]"). It rides as a `user` block but
        /// asks nothing, so the turn keeps the question it already has.
        case runtimeReminder = "runtime_reminder"
    }

    /// A block this big, appended directly behind the candidate it summarizes, is
    /// the client's own compaction summary. Size alone is not enough: a long
    /// pasted question is normally preceded by an assistant turn, and demoting on
    /// size alone settled that turn onto the previous question.
    static let trailingSummaryChars = 1500

    /// Classify every `user` block by the rule that claimed it, then pick the turn's
    /// question. One pass of rules, one answer, used by the render path and by the
    /// `[SHAPE]` line — no second opinion.
    ///
    /// Order is the contract:
    /// 1. a block that is nothing but envelope tags is a carrier, wherever it sits;
    /// 2. a registered opener is a carrier (a client's compaction summary, our block);
    /// 3. a block that declares itself a runtime reminder for the current turn is a
    ///    carrier, not a demand: the in-flight round keeps its own question;
    /// 4. of what is left, the last one is the question — unless it is summary-sized
    ///    and has an earlier candidate behind it, in which case it is a summary with
    ///    an unknown opener and is demoted. Demoting settles the turn onto the block
    ///    before it instead of onto the summary, which is the one mis-settle that
    ///    writes a garbage turn into the digest chain.
    nonisolated static func userBlockKinds(
        in messages: [JSONValue]
    ) -> (kinds: [Int: UserBlockKind], question: Int?) {
        let carriers = AgentShapeTable.shared.nonQuestionPrefixes
        var kinds: [Int: UserBlockKind] = [:]
        var candidates: [Int] = []
        for (index, message) in messages.enumerated() {
            guard message.object?["role"]?.string == "user" else { continue }
            let text = message.object?["content"]?.questionText ?? ""
            let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if InformationLoop.envelopeStripped(text).isEmpty {
                kinds[index] = .carrierTag
            } else if carriers.contains(where: { body.hasPrefix($0) }) {
                kinds[index] = .carrierPrefix
            } else if AgentShapeTable.shared.isRuntimeReminder(text) {
                kinds[index] = .runtimeReminder
            } else if isRebuildBlock(text) {
                kinds[index] = .rebuildBlock
            } else {
                candidates.append(index)
            }
        }
        while candidates.count > 1, let last = candidates.last {
            let size = (messages[last].object?["content"]?.questionText ?? "").count
            guard size >= trailingSummaryChars else { break }
            // The summary is appended right behind the question it replaces. Any
            // other predecessor (an assistant turn, an envelope block) means this
            // is a long question, which stays the question.
            guard last > 0, candidates.contains(last - 1) else { break }
            candidates.removeLast()
            kinds[last] = .trailingSummary
        }
        let question = candidates.last
        for index in candidates { kinds[index] = .turn }
        if let question { kinds[question] = .question }
        return (kinds, question)
    }

    /// Last user message that is a real demand: not an envelope-only block, not the
    /// client's compaction summary riding behind the question, and not a summary
    /// under an opener we do not know.
    static func lastGenuineQuestionIndex(in messages: [JSONValue]) -> Int? {
        userBlockKinds(in: messages).question
    }

    /// Characters of the client's array, counted the same way the
    /// `[DIGEST_BOUNDARY] raw_chars` reading does; tokens are this / 2.
    static func promptChars(of messages: [JSONValue]) -> Int {
        messages.reduce(0) {
            $0 + ($1.object?["content"]?.messageText.count ?? 0)
        }
    }

    private static func replaceContent(
        of messages: inout [JSONValue], at index: Int, with block: String
    ) -> Bool {
        guard messages.indices.contains(index),
            var object = messages[index].object,
            object["content"] != nil
        else { return false }
        object["content"] = .string(block)
        messages[index] = .object(object)
        return true
    }

    /// The gate lives in the loop so every entry point shares one fail-closed
    /// rule set and the rejection cases are testable without HTTP; this adds
    /// only the diagnostic off-switch, the tool-continuation guard, and the
    /// handler's own shape.
    ///
    /// A tool-continuation turn is the same user question followed by a tool
    /// result; it must reach the model, never be answered from the settled text
    /// of the question that led into it (D-1). That is a property of this
    /// request's shape, not of the retrieval demand, so it is checked here.
    /// Everything else the gate needs is in the loop: the answer's own
    /// settlement and its retrieval dependency staying valid.
    func reusableAnswer(for turn: InformationTurn) throws -> ReusableAnswer? {
        guard Self.isAnswerReuseEnabled else {
            RuntimeTraceLogger.shared.trace(
                "[IS_REUSE_SKIP] reason=disabled session=\(RuntimeTraceLogger.short(turn.sessionID))")
            return nil
        }
        guard !turn.toolContinuation else {
            RuntimeTraceLogger.shared.trace(
                "[IS_REUSE_SKIP] reason=tool_continuation session=\(RuntimeTraceLogger.short(turn.sessionID))")
            return nil
        }
        guard let reuse = try turn.loop.reusableAnswer(
            sessionID: turn.sessionID, query: turn.query,
            rootIDs: turn.rootIDs, identity: turn.identity,
            onMiss: { reason in
                // A fresh question legitimately has no answered demand; only
                // a refused guard is a miss. Keep the two readable apart.
                let tag = reason == "no_answered_demand"
                    ? "IS_REUSE_NONE" : "IS_REUSE_MISS"
                RuntimeTraceLogger.shared.trace(
                    "[\(tag)] reason=\(reason) roots=\(turn.rootIDs.count) "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID))")
            })
        else { return nil }
        if !reuse.riskNotices.isEmpty {
            RuntimeTraceLogger.shared.trace(
                "[IS_REUSE_RISK] notices="
                    + reuse.riskNotices.map {
                        "\($0.code)@\(RuntimeTraceLogger.short($0.settlementID))"
                    }.joined(separator: ",")
                    + " session=\(RuntimeTraceLogger.short(turn.sessionID))")
        }
        return ReusableAnswer(
            text: reuse.text, settlementID: reuse.settlementID,
            demandID: reuse.demandID, sourceStateID: reuse.sourceStateID,
            riskNotices: reuse.riskNotices)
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
            // A reuse is not a new turn: same question already settled in this session,
            // byte-identical answer: the client or remote API is replaying one request,
            // not opening a turn. It already owns a ledger row and a summary; writing
            // another inserts a phantom row between real turns and desynchronizes
            // anchoring. Takes reuseOnly: settlement matches question and answer
            // across the whole table, not by time window, to detect replay; a replay
            // leaves one fingerprint audit row and allocates no ledger turn.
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
                "vericarry": reuseVericarryBlock(reuse),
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

    /// The session surface a request belongs to: its leading system/developer
    /// block, in order, before the question. User envelopes are excluded on
    /// purpose — codex's `<environment_context>` carries a timestamp and would
    /// make every turn its own surface. Returns `roles: 0` when the request has
    /// no leading block, which the caller treats as "nothing to compare".
    nonisolated static func leadingSurfaceFingerprint(
        _ messages: [JSONValue], before questionIndex: Int
    ) -> (roles: Int, fingerprint: String) {
        var seed = ""
        var roles = 0
        for index in 0..<min(questionIndex, messages.count) {
            guard let object = messages[index].object,
                let role = object["role"]?.string,
                role == "system" || role == "developer"
            else { continue }
            seed += "\(role):\(object["content"]?.messageText ?? "")\u{1e}"
            roles += 1
        }
        guard roles > 0 else { return (0, "") }
        return (roles, SettlementAuthority.payloadDigest(Data(seed.utf8)))
    }

    // MARK: - Chat Completions / Streaming

    /// A chat-wire cloud model is relayed, not translated: the client's own body
    /// goes upstream and the provider's own events come back. Returns true when
    /// the request was a cloud route (relayed or refused); false means the local
    /// engine still owns the turn.
    func dispatchChatPassthrough(
        _ json: [String: Any],
        headers: [String: String],
        context: ConnectionContext
    ) async -> Bool {
        let requested = requestedModelID(from: json) ?? modelId
        guard let route = passthroughProfileProvider?(requested) else { return false }
        // The body speaks Chat Completions; a provider on another wire cannot
        // read it. Refusing names the endpoint that can.
        guard route.profile.wire == .chat else {
            sendError(
                "Model \"\(requested)\" is served by a "
                    + "\(route.profile.wire.rawValue) upstream; "
                    + "use /v1/responses or /v1/messages",
                status: 400, on: context.connection, context: context)
            return true
        }
        guard !usesLocalSnapshotFeatures(
            json, requestedModelID: requested) else {
            sendError(
                "Cloud API models cannot use local ES/KV continuation fields",
                status: 400, on: context.connection, context: context)
            return true
        }
        guard let turn = chatWireTurn(json, headers: headers) else {
            sendError(
                Self.chatPayloadError(in: json, providerRoute: true),
                status: 400, on: context.connection, context: context)
            return true
        }
        let outbound = Self.carryingContract(json, wire: .chat)
        if (json["stream"] as? Bool) == true {
            await relayStreamingTurn(
                outbound, route: route, dialect: .chat, style: .chat,
                turn: turn, headers: headers, context: context)
        } else {
            await relayWholeBodyTurn(
                outbound, route: route,
                summarize: ResponsesPassthrough.summarizeChatBody,
                style: .chat,
                turn: turn, headers: headers, context: context)
        }
        return true
    }

    private func chatWireTurn(
        _ json: [String: Any],
        headers: [String: String]
    ) -> WireTurn? {
        guard let rawMessages = json["messages"] as? [Any], !rawMessages.isEmpty
        else { return nil }
        let messages = rawMessages.map { JSONValue.any($0) }
        let tools = (json["tools"] as? [Any])?.map { JSONValue.any($0) }
        let ir = IRNormalization.chat(messages: messages, tools: tools)
        let identity = resolveExecutionIdentity(from: json, headers: headers)
        var config = extractConfig(from: json)
        config.toolChoice = ToolChoiceSelection.parse(json["tool_choice"])
        return WireTurn(
            modelID: requestedModelID(from: json) ?? modelId,
            agentId: identity.agentId,
            sessionId: identity.sessionId,
            logicalBranchId: identity.logicalBranchId,
            messages: messages,
            tools: tools,
            toolChoice: config.toolChoice,
            toolContinuation: ir?.conversation.continuesToolExchange ?? false,
            config: config)
    }

    func handleStreaming(
        _ json: [String: Any],
        headers: [String: String],
        context: ConnectionContext,
        resolvedIdentity: ResolvedExecutionIdentity? = nil
    ) async {
        if let refusal = await resolveRequestedModel(json) {
            sendError(
                refusal, status: 404,
                on: context.connection, context: context)
            return
        }
        if await dispatchChatPassthrough(
            json, headers: headers, context: context) {
            return
        }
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
                        isCloudModel(requestedModelID(from: json) ?? modelId)),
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
        guard !usesLocalSnapshotFeatures(
            json, requestedModelID: requestModelID) else {
            sendError(
                "Cloud API models cannot use local ES/KV continuation fields",
                status: 400, on: context.connection, context: context)
            return
        }

        let information: (messages: [JSONValue], turn: InformationTurn?)
        do {
            information = try Self.prepareInfoTurnDegrading(messages) {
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
            terminalizePendingInfoTurn(
                information.turn, terminal: chatTurnTerminal, context: context)
        }
        // A failed round must be on the ledger before the client can read the
        // terminal event: the defer above runs after the stream is already
        // closed, so a client that retries on EOF would otherwise find the
        // ledger one round behind. Idempotent — the defer finds nothing left.
        func closePendingTurn() {
            terminalizePendingInfoTurn(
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
                // A failed reuse lookup means no reusable answer: this turn generates normally.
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

        // Post-admission reuse recheck: the pre-admission check runs before the
        // admission wait, so a same-question orphan that settles during the
        // wait (a timeout retry) is reusable only if checked again. Without
        // this recheck the retry regenerates a fresh answer that can diverge
        // from the settled one. Same tools-empty gate; fail-open to generation
        // on any miss/error. The defer releases the permit and finishes the
        // lifecycle as completed.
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

        // makeEvent keeps the cold-prefill window alive and satisfies the frontend
        // watchdog, which counts event silence; cancelled when the handler closes.
        // qoder's first-payload watchdog waits 60s for a content token; a role-only
        // delta does not reset it: lower TTFT (KV reuse) or a client timeout helps.
        let heartbeat = startSSEHeartbeat(for: context, makeEvent: { [weak self] in
            guard self != nil else { return nil }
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
            // RUNNING is set by inference gate closure; CREATED→QUEUED must complete
            // first, or the closure hits an illegal transition and drops the request.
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
                            "model": self.reportedModelID(),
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
                            "model": self.reportedModelID(),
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
                            "model": self.reportedModelID(),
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
                    // Provenance: this attempt never reached the client — a watchdog timeout,
                    // not user cancellation; reuse of the same query must trace here.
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
            terminalChunk["vericarry"] = chatVericarryBlock(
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
            // Cancellation contract: SSE headers sent, client still connected, must end
            // with error chunk + [DONE] + close; otherwise the client waits forever.
            chatTurnTerminal = Self.chatTurnTerminalOnCancel(context)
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

            closePendingTurn()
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
            // CONTEXT SAFETY: SSE headers sent; end with a recognizable error type so
            // the client (Codex etc.) compresses context and retries, not wait forever.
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

            closePendingTurn()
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
            closePendingTurn()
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

            closePendingTurn()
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
        if let refusal = await resolveRequestedModel(json) {
            sendError(
                refusal, status: 404,
                on: context.connection, context: context)
            return
        }
        if await dispatchChatPassthrough(
            json, headers: headers, context: context) {
            return
        }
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
                        isCloudModel(requestedModelID(from: json) ?? modelId)),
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
        guard !usesLocalSnapshotFeatures(
            json, requestedModelID: requestModelID) else {
            sendError(
                "Cloud API models cannot use local ES/KV continuation fields",
                status: 400, on: context.connection, context: context)
            return
        }

        let information: (messages: [JSONValue], turn: InformationTurn?)
        do {
            information = try Self.prepareInfoTurnDegrading(messages) {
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
            terminalizePendingInfoTurn(
                information.turn, terminal: chatTurnTerminal, context: context)
        }
        // A failed round is on the ledger before the client can read its
        // terminal event, on this wire too: the defer runs after the response
        // bytes, so a retry on the error would otherwise find the ledger one
        // round behind. Idempotent — the defer finds nothing left.
        func closePendingTurn() {
            terminalizePendingInfoTurn(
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
                            "vericarry": reuseVericarryBlock(reuse),
                        ],
                        status: 200,
                        on: context.connection,
                        context: context
                    )
                    return
                }
            } catch {
                // No reusable answer found: generate this turn normally.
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
                        "vericarry": reuseVericarryBlock(reuse),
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

        // Non-streaming long-silence keepalive: see startNonStreamingKeepalive,
        // shared by the three non-streaming handlers.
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
            responseBody["vericarry"] = chatVericarryBlock(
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
            // Cancellation contract: no non-streaming bytes sent and keepalive headers
            // not committed: a connected client must receive an HTTP terminal state.
            keepalive.settle()
            chatTurnTerminal = Self.chatTurnTerminalOnCancel(context)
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

            closePendingTurn()
            sendNonStreamingError(
                "Generation cancelled",
                status: 503,
                context: context,
                headCommitted: keepalive.committed
            )

        } catch NativeMLXValidationError.contextDemandExceeded(let demand, let budget) {
            // Headers not committed (fast-fail path): return HTTP 400 terminal state.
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

            closePendingTurn()
            sendNonStreamingError(
                "context_length_exceeded: prompt content \(demand) tokens exceeds context budget \(budget); compact the conversation and retry",
                status: 400,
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
            closePendingTurn()
            sendNonStreamingError(
                error.localizedDescription,
                status: error.toolChoiceFailureStatus ?? 422,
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

            closePendingTurn()
            let failure = Self.clientFacingFailure(error)
            sendNonStreamingError(
                failure.message,
                status: failure.status,
                context: context,
                headCommitted: keepalive.committed
            )
        }
    }

    /// Non-streaming long-silence keepalive handle shared by three handlers: the
    /// generation finisher calls settle() (idempotent); final send reads committed to
    /// choose normal path (error status preserved) or bare JSON after 200 headers.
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

    /// Non-streaming long-silence keepalive starter shared by three endpoints.
    ///
    /// Non-streaming contract: zero outbound bytes until generation completes.
    /// Node/undici default headersTimeout=300s and bodyTimeout=300s: if no
    /// response byte arrives for 300s, the connection is torn down. A long
    /// prefill therefore loses rendering progress and blind client retries
    /// waste GPU time. Streaming already has immediate headers plus empty
    /// delta events as dual keepalive; non-streaming has no such armor.
    ///
    /// Design: a 240s timer (60s margin under the 300s deadline) races generation.
    /// Requests inside the window keep identical bytes (error status preserved);
    /// only over-window requests commit 200 headers first (no Content-Length, close-
    /// delimited), then drip one JSON-legal leading whitespace byte every 5s (RFC 8259
    /// ws) to feed both timeouts, and send the full JSON body at finalization. Status
    /// code is irreversible (always 200); errors use an isomorphic error body. Without
    /// keepalive the client dies on disconnect; any parseable terminal state is better.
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

    /// keepalive-mode error finalization: headers not committed use the normal
    /// path (status semantics unchanged); 200 headers mean same-shape error + close.
    func sendNonStreamingError(
        _ message: String,
        status: Int,
        context: ConnectionContext,
        headCommitted: Bool
    ) {
        if !headCommitted {
            sendError(
                message,
                status: status,
                on: context.connection,
                context: context
            )
            return
        }

        sendDeferredJSONTerminal(
            errorBody(message: message, status: status),
            context: context
        )
    }

    /// keepalive header commit (mirrors raw write in sendImmediateStreamingHeaders):
    /// 200 + JSON headers, no Content-Length (close-delimited body), Connection: close.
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

        context.sendWireChunk(Data(head.utf8), isComplete: false) {
            [weak self, weak context] error in
            guard let self, let context, let error else { return }
            self.terminateForClientGone(context)
            _ = error
        }
    }

    /// keepalive-mode final send: headers committed, full JSON body sent directly
    /// + close (enqueueSend owns error→terminate / close→finish close semantics).
    /// Leading whitespace (RFC 8259 ws) may precede the body; parsing is unaffected.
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

    /// Fields VeriCarry actually reads or maps — not an admission list. Anything
    /// outside it is traced and ignored, never refused: an unknown field such as
    /// `text` must not reject a request, including provider-specific extras on
    /// the chat wire.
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
        // The local managed engine has one on/off thinking switch and no effort
        // tier, so any tier is coerced to the model's configured switch
        // (disposition=coerced), never refused: nothing downstream reads the
        // tier, and refusing a value such as `reasoning_effort:"max"` would fail
        // the request before generation. Responses and chat share this
        // behavior; only shapes that cannot be read at all are refused.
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
        // One pair is a contradiction rather than a value judgement: "no effort"
        // and "think anyway" at the same time. Refuse it instead of silently
        // picking a winner downstream.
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
        IRNormalization?
    )? {
        let providerRoute = isCloudModel(requestedModelID(from: json) ?? modelId)
        guard Self.chatAdvisoryFieldsSupported(
            in: json, providerRoute: providerRoute) else { return nil }
        // Guardrail, not a gate: report unknown fields, then ignore (as Responses).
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
        // Zero-serialization conversion matching the Responses input:
        // TypesBridge.JSONValue.any. The request body is fully parsed, so the messages
        // subtree skips a full data → JSONDecoder round-trip. Per-element any
        // conversion covers every JSON type (string/bool/number/null/object/array,
        // non-object elements, empty arrays, non-array messages) consistently.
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

        // Chat IR: three surfaces, one internal representation (fail-open; ledger only).
        IRTrace.emit("chat", Result {
            try ChatIRAdapter().adapt(messages: messages, tools: tools)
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
        // none, so chat must not reject the whole request over that difference.
        // Responses draws this line (HTTPServerResponses). ZCode sends
        // `reasoning_effort: "max"` + `thinking` on every turn, and refusing
        // them would return a 400 before any generation.
        let effort = (json["reasoning_effort"] as? String)
            ?? ((json["reasoning"] as? [String: Any])?["effort"] as? String)
        config.reasoningEffort = nil
        // A `thinking` hint the local engine can honour directly: one switch,
        // so "disabled" means the same thing there.
        if !isCloudModel(config.requestedModelID),
           let thinking = json["thinking"] as? [String: Any],
           thinking["type"] as? String == "disabled" {
            config.disableThinking = true
        }
        if let effort {
            if isCloudModel(config.requestedModelID) {
                config.reasoningEffort = effort
                Self.traceResponsesReasoning(
                    requested: effort,
                    applied: "reasoning_effort=\(effort)",
                    disposition: .applied,
                    route: config.requestedModelID ?? "-")
            } else if config.requestedModelID != nil {
                // The local engine has no effort tier; the model's thinking
                // switch decides, and the trace reports the value it will use.
                Self.traceResponsesReasoning(
                    requested: effort,
                    applied: "disableThinking=\(config.disableThinking)",
                    disposition: .coerced,
                    route: config.requestedModelID ?? "-")
            }
        }

        // `thinking` is a provider-shaped hint (`{"type":"enabled"}`). A cloud
        // route forwards `reasoning_effort`, never `thinking`, so an arriving
        // hint is not honoured and must be traced rather than dropped in
        // silence. This is deliberately NOT a rejection: ZCode sends it every
        // turn and the local managed engine has its own two-state switch, so
        // refusing it in admission would fail the request before generation.
        if json["thinking"] != nil,
           isCloudModel(config.requestedModelID) {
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
            // Same IR on 3 surfaces; shape nil outside minimal set (acceptance unaffected).
            IRNormalization.chat(messages: messages, tools: tools)
        )
    }

}
