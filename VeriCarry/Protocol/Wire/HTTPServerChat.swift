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

    // MARK: - Information turn identity helpers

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
}
