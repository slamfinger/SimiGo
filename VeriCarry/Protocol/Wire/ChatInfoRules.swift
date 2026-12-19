import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// Pure Chat-information rules, lifted out of the HTTPServer extension so
/// request classification and settlement declarations can be tested without
/// an HTTP connection, a database, or an InformationLoop.
///
/// Every function is a function of the values it is handed. The HTTPServer
/// wrappers keep the existing entry points and names unchanged.
enum ChatInformationRules {

    /// True when the assistant text is one of the tool calls' arguments, so it
    /// answers nothing on its own. Compared as JSON, not bytes.
    nonisolated static func echoesToolCall(_ text: String, _ arguments: [String]) -> Bool {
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

    nonisolated static func embeddedPrimaryQuestion(_ text: String) -> String? {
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

    /// Does this user block carry a conversation instead of asking one
    /// question? Both `User:`/`Assistant:` lines and a complete
    /// `<conversation>` envelope count; a lone `User:` line does not.
    nonisolated static func textHasTranscript(_ text: String) -> Bool {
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
    /// output cap. Only the client's explicit internal scope marks a call as
    /// internal bookkeeping; anything else stays an ordinary turn.
    static func turnEligibility(
        from json: [String: Any], headers: [String: String]
    ) -> ESISDatabase.ChatTurnEligibility {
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

    nonisolated static func isCurrentToolCont(_ messages: [JSONValue]) -> Bool {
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

    /// Tool continuation prefers the ingress-normalized semantic surface and
    /// falls back to the wire array only when outside the IR.
    nonisolated static func toolCont(
        _ messages: [JSONValue], ingress: IRNormalization?
    ) -> Bool {
        ingress?.conversation.continuesToolExchange ?? isCurrentToolCont(messages)
    }

    /// An assistant or tool message carrying text means this array is a real
    /// conversation, not a system-plus-question side call.
    nonisolated static func carriesConversation(_ messages: [JSONValue]) -> Bool {
        messages.contains { message in
            guard let role = message.object?["role"]?.string,
                  role == "assistant" || role == "tool" else { return false }
            return !(message.object?["content"]?.messageText ?? "").isEmpty
        }
    }

    /// Root scope requested by the client. Only the owner IS namespace may
    /// name roots; a malformed, duplicated or empty entry is refused rather
    /// than ignored, and a non-owner identity may not narrow the scope.
    static func requestedRootIDs(
        from json: [String: Any],
        clientIdentityID: String,
        ownerNamespace: String = ESISDatabase.ownerNamespace
    ) throws -> [String] {
        if let rawRootIDs = json["root_ids"] {
            guard clientIdentityID == ownerNamespace,
                  let values = rawRootIDs as? [String],
                  values.allSatisfy({ !$0.isEmpty }),
                  Set(values).count == values.count else {
                throw HTTPServer.InformationToolError.invalidArguments(
                    "root_ids must be a unique string array in the owner IS namespace")
            }
            return values
        }
        if let rawRootID = json["root_id"] {
            guard clientIdentityID == ownerNamespace,
                  let value = rawRootID as? String, !value.isEmpty else {
                throw HTTPServer.InformationToolError.invalidArguments(
                    "root_id must be a non-empty string in the owner IS namespace")
            }
            return [value]
        }
        return []
    }

    /// Structural side-call verdict: no tools, no conversation element, and
    /// either a different surface or a first-sighting transcript/repeat
    /// supplement. The question text itself never decides.
    nonisolated static func isSideCall(
        messages: [JSONValue], tools: [JSONValue]?, surfaceMatches: Bool,
        firstSighting: Bool = false, carriesTranscript: Bool = false,
        repeatsStoredQuestion: Bool = false
    ) -> Bool {
        guard tools?.isEmpty ?? true, !carriesConversation(messages) else { return false }
        if !surfaceMatches { return true }
        return firstSighting && (carriesTranscript || repeatsStoredQuestion)
    }
}
