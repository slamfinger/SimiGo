import Foundation
import SimiGoRuntimeContract
import Synchronization

/// Prompt-shape probe for the request payload sent to the model.
///
/// Records the shape of the request sent to the model, not its content: each input
/// item's type, role, char count, and 8-char sha prefix, plus element-fold window and
/// summary deltas. One row per agent in `prompt_shapes`, written at first contact:
/// the first request already carries sys/tools/user, later ones repeat that array.
///
/// Evidence lives in the database write path, not in JSONL read by a separate script:
/// rotated files lose it, and a second tool is required to see it. The probe belongs in
/// SimiGo's write path; one SQL query is enough to read it.
///
/// Answers one question: after multi-turn tool calls, does the client array collapse to
/// "original question + final answer"? `prev_missing` counts elements present in the
/// previous request but absent here; the reading decides, not a hardcoded hypothesis.
///
/// Shape only, never content: tool output can contain secrets; shape suffices.
///
/// The record point is the render path where this request actually reaches summary
/// folding: one on the element path and one on the no-anchor-history path. With folding
/// off, it writes nothing: no summary lifecycle to measure or replacement to explain.
enum PromptShapeProbe {
    struct Item: Codable {
        let index: Int
        /// message / tool_call / tool_result / function_call / …_output / other
        let kind: String
        let role: String?
        /// Tool name: the first answer to what a call queried; results carry it too.
        let name: String?
        /// `tool_call` only: first 120 arg chars (paths, commands) for dep edges.
        let argsHead: String?
        let argsSha: String?
        let chars: Int
        let sha: String
        let callID: String?
    }

    /// Classifies item by wire fields, not role: `function_call_output` and assistant
    /// messages look different in the client array but both can be large.
    ///
    /// Tool items are dependency evidence: `tool_call` records name, first 120 argument
    /// chars, and argument sha; `tool_result` records call_id, result sha, char count.
    /// This closes which call, what it queried, and how large the result is, while the
    /// result body never lands on disk; the body is the half that may hold secrets.
    static func items(in messages: [Any]) -> [Item] {
        var out: [Item] = []
        for (index, raw) in messages.enumerated() {
            let object = raw as? [String: Any]
            let type = object?["type"] as? String
            let role = object?["role"] as? String
            if let calls = object?["tool_calls"] as? [[String: Any]], !calls.isEmpty {
                for call in calls {
                    let function = call["function"] as? [String: Any]
                    let arguments = function?["arguments"] as? String ?? ""
                    out.append(Item(
                        index: index,
                        kind: "tool_call",
                        role: role,
                        name: function?["name"] as? String,
                        argsHead: String(
                            arguments.prefix(120)
                        ).replacingOccurrences(of: "\n", with: "⏎"),
                        argsSha: String(
                            TurnDigestText.sourceSHA256(arguments).prefix(8)),
                        chars: arguments.count,
                        sha: String(TurnDigestText.sourceSHA256(arguments).prefix(8)),
                        callID: call["id"] as? String))
                }
                continue
            }
            let kind: String
            if let type, type != "message" {
                kind = type
            } else if type == "message" || role != nil {
                kind = role == "tool" ? "tool_result" : "message"
            } else {
                kind = "other"
            }
            let text = (object?["content"] as? String)
                ?? ((object?["output"] as? String))
                ?? ((object?["arguments"] as? String))
                ?? ""
            // Chat wire uses `tool_call_id`, Responses uses `call_id`; accept both, or
            // dependency edges cannot connect on the chat wire used by qoder/zcode.
            let callID = (object?["call_id"] as? String)
                ?? (object?["tool_call_id"] as? String)
                ?? (object?["id"] as? String)
            out.append(Item(
                index: index,
                kind: kind,
                role: role,
                name: object?["name"] as? String,
                argsHead: nil,
                argsSha: nil,
                chars: text.count,
                sha: String(TurnDigestText.sourceSHA256(text).prefix(8)),
                callID: callID))
        }
        return out
    }

    /// Appends one row at an agent's first contact. On by default: this is a
    /// reading, not a debug switch.
    ///
    /// A write failure does not block inference: the probe is a reading, not a verdict.
    /// It logs a trace line, but the request still sends: evidence loss is not outage.
    static func record(
        db: ESISDatabase,
        agentID: String? = nil,
        session: String,
        model: String? = nil,
        messages: [Any],
        roles: [String: Int],
        liveKeys: Set<String>,
        known: Int,
        dropped: Int,
        replaced: Int,
        window: (start: Int, end: Int)?,
        firstUser: String,
        previousKeys: Set<String>?,
        reset: Bool,
        windowTokens: Int? = nil
    ) {
        // One reading per agent. Ask before walking the array: a second request
        // would serialize the same shape again for nothing.
        let key = agentID ?? session
        if (try? db.hasPromptShape(agentID: key)) == true { return }
        let recordedItems = items(in: messages)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let itemsData = try? encoder.encode(recordedItems),
              let rolesData = try? encoder.encode(roles),
              let itemsJSON = String(data: itemsData, encoding: .utf8),
              let rolesJSON = String(data: rolesData, encoding: .utf8)
        else { return }
        do {
            try db.recordPromptShape(
                agentID: key, sessionID: session,
                model: model, windowTokens: windowTokens,
                messages: messages.count,
                chars: recordedItems.reduce(0) { $0 + $1.chars },
                liveElements: liveKeys.count, knownElements: known,
                dropped: dropped, replaced: replaced,
                prevMissing: previousKeys.map { $0.subtracting(liveKeys).count },
                prevLive: previousKeys?.count,
                reset: reset, firstUser: String(firstUser.prefix(8)),
                window: window,
                itemsJSON: itemsJSON, rolesJSON: rolesJSON)
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[PROMPT_SHAPE] record_failed=\(error)")
        }
    }
}
