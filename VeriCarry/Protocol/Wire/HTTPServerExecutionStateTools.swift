import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

extension HTTPServer {
    // MARK: - Execution-state lifecycle tools

    static func runExecutionStateTool(
        name: String, arguments: [String: Any],
        databaseURL: URL, clientIdentityID: String?
    ) throws -> [String: Any] {
        switch name {
        case "vericarry_es_list":
            guard let clientIdentityID else {
                throw InformationToolError.invalidArguments("vericarry_es_list requires an MCP client identity")
            }
            let limit = try strictOptionalInteger(arguments, "limit") ?? 100
            guard limit > 0 else {
                throw InformationToolError.invalidArguments("limit must be positive")
            }
            let includeDiscarded = try strictOptionalBoolean(
                arguments, "include_discarded") ?? false
            let db = try openESISDatabase(databaseURL)
            let states = try db.executionStates(
                clientIdentityID: clientIdentityID, limit: limit,
                includeDiscarded: includeDiscarded)
            return [
                "client_identity_id": clientIdentityID,
                "count": states.count,
                "executions": states.map { state -> [String: Any] in
                    [
                        "state_id": state.stateID,
                        "parent_state_id": state.parentStateID ?? "",
                        "model": state.modelIdentity ?? "",
                        "position": state.position,
                        "lifecycle": state.lifecycle,
                        "created_at": state.createdAt,
                        "settlement_id": state.settlementID ?? "",
                    ]
                },
            ]

        case "vericarry_es_begin":
            let explicitModel = try strictOptionalString(arguments, "model")
            let explicitTokenizer = try strictOptionalString(arguments, "tokenizer")
            let sessionID = try strictOptionalString(arguments, "session_id")
            let requestedContinuityID = clientIdentityID == nil
                ? try strictOptionalString(arguments, "continuity_id") : nil
            let stateID: String
            if arguments.keys.contains("state_id") {
                guard let supplied = try strictOptionalString(arguments, "state_id"),
                      !supplied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw InformationToolError.invalidArguments("state_id must be a non-empty string")
                }
                stateID = supplied
            } else {
                stateID = UUID().uuidString
            }
            let parentStateID = try strictOptionalString(arguments, "parent_state_id")
            let explicitPosition = try strictOptionalInteger(arguments, "position")
            if let explicitPosition, explicitPosition < 0 {
                throw InformationToolError.invalidArguments("position must be a non-negative integer")
            }
            let db = try openESISDatabase(databaseURL)
            let existingPosition = try db.executionStatePosition(stateID)
            if existingPosition == nil, UUID(uuidString: stateID) == nil {
                throw InformationToolError.invalidArguments(
                    "state_id must be a UUID for a new execution; omit it to have one generated")
            }
            if let parentStateID,
               try db.executionStatePosition(parentStateID) == nil {
                throw InformationToolError.invalidArguments(
                    "parent execution \(parentStateID) was never begun")
            }
            if let parentStateID,
               try db.executionStateLifecycle(parentStateID) == "discarded" {
                throw InformationToolError.invalidArguments(
                    "parent execution \(parentStateID) was discarded; begin a new lineage")
            }
            // A continuation names its parent (or resumes its own state); both
            // already recorded the engine identity. Inheriting it removes the
            // per-call model/tokenizer repetition that caused rejected begins.
            let inherited: (model: String, tokenizer: String)
            if existingPosition != nil {
                inherited = (
                    try db.executionStateModelIdentity(stateID) ?? "",
                    try db.execStateTokenizerIdentity(stateID) ?? "")
            } else if let parentStateID {
                inherited = (
                    try db.executionStateModelIdentity(parentStateID) ?? "",
                    try db.execStateTokenizerIdentity(parentStateID) ?? "")
            } else {
                inherited = ("", "")
            }
            // Engine identity is provenance, not a precondition: a cloud agent
            // has no local tokenizer, and IS results are reusable across engines.
            // An unnamed engine records an empty identity, never a wildcard.
            let model = explicitModel ?? inherited.model
            let tokenizer = explicitTokenizer ?? inherited.tokenizer

            // Built-in and loopback MCP calls use owner; remote MCP supplies its
            // authenticated bearer digest. Logical continuity remains lineage metadata,
            // never the cross-client identity boundary.
            let resumedPosition: Int?
            let continuityID: String?
            if let existing = existingPosition {
                if let clientIdentityID,
                   try db.executionStateClientIdentityID(stateID) != clientIdentityID {
                    throw InformationToolError.invalidArguments(
                        "execution is not owned by this MCP client identity")
                }
                if let lifecycle = try db.executionStateLifecycle(stateID),
                   lifecycle == "discarded" {
                    throw InformationToolError.invalidArguments(
                        "execution \(stateID) was discarded; begin a new state")
                }
                if let settled = try db.latestSettlementID(forStateID: stateID) {
                    throw InformationToolError.invalidArguments(
                        "execution \(stateID) already settled as \(settled); begin a new state")
                }
                // Engine identity is provenance: a resume may name a different
                // model or tokenizer, or none at all.
                if let clientIdentityID {
                    guard try db.executionStateClientIdentityID(stateID) == clientIdentityID else {
                        throw InformationToolError.invalidArguments(
                            "execution \(stateID) is not owned by this MCP client identity")
                    }
                    continuityID = nil
                } else {
                    let recordedContinuity = try db.executionStateContinuityID(stateID)
                    if let requestedContinuityID, let recordedContinuity,
                       requestedContinuityID != recordedContinuity {
                        throw InformationToolError.invalidArguments(
                            "execution \(stateID) belongs to continuity \(recordedContinuity), not \(requestedContinuityID)")
                    }
                    let legacyContinuity = requestedContinuityID ?? recordedContinuity
                        ?? UUID().uuidString.lowercased()
                    try db.bindExecutionStateContinuityID(legacyContinuity, to: stateID)
                    continuityID = legacyContinuity
                }
                resumedPosition = existing
            } else {
                let position: Int
                if let explicitPosition {
                    position = explicitPosition
                } else if let parentStateID,
                    let parentPosition = try db.executionStatePosition(parentStateID)
                {
                    position = parentPosition + 1
                } else {
                    position = 0
                }
                if let parentStateID, let clientIdentityID {
                    guard try db.executionStateClientIdentityID(parentStateID) == clientIdentityID else {
                        throw InformationToolError.invalidArguments(
                            "parent execution is not owned by this MCP client identity")
                    }
                }
                let parentContinuityID: String?
                if clientIdentityID == nil, let parentStateID {
                    parentContinuityID = try db.executionStateContinuityID(parentStateID)
                } else {
                    parentContinuityID = nil
                }
                if clientIdentityID != nil {
                    continuityID = nil
                } else {
                    let legacyContinuity = requestedContinuityID ?? parentContinuityID
                        ?? UUID().uuidString.lowercased()
                    continuityID = legacyContinuity
                    if let parentStateID {
                        if let parentContinuityID, parentContinuityID != legacyContinuity {
                            throw InformationToolError.invalidArguments(
                                "parent execution belongs to continuity \(parentContinuityID), not \(legacyContinuity)")
                        }
                        if parentContinuityID == nil {
                            try db.bindExecutionStateContinuityID(legacyContinuity, to: parentStateID)
                        }
                    }
                }
                try db.recordExecutionState(
                    id: stateID, parentID: parentStateID, modelIdentity: model,
                    tokenizerIdentity: tokenizer, graphManaged: false,
                    position: position, continuationID: "mcp-" + UUID().uuidString,
                    anchor: "", lifecycle: "active", createdAt: Date(),
                    continuityID: continuityID,
                    clientIdentityID: clientIdentityID)
                resumedPosition = nil
            }

            // Begin remains a lifecycle operation, not an answer lookup. The
            // separate consume tool resolves the current exact demand explicitly.
            // The explicit `reusable_answer: null` is part of the response
            // contract (contract tests assert its presence): begin never serves
            // an answer, and it says so explicitly rather than by omission.
            return [
                "state_id": stateID,
                "model": model,
                "tokenizer": tokenizer,
                "session_id": sessionID ?? "",
                "client_identity_id": clientIdentityID ?? "",
                "continuity_id": continuityID ?? "",
                "parent_state_id": try db.executionStateParentID(stateID) ?? "",
                "position": try db.executionStatePosition(stateID) ?? 0,
                "resumed": resumedPosition != nil,
                "settled": false,
                "reusable_answer": NSNull(),
            ]

        case "vericarry_es_fail":
            let stateID = try requiredString(arguments, "state_id")
            let detail = try requiredString(arguments, "detail")
            let executionID = try strictOptionalString(arguments, "execution_id") ?? stateID
            let phaseText = try strictOptionalString(arguments, "phase")
            let phase: ManagedRefusal.Phase
            if let phaseText {
                guard let parsed = ManagedRefusal.Phase(rawValue: phaseText) else {
                    throw InformationToolError.invalidArguments("phase is not a known refusal phase")
                }
                phase = parsed
            } else {
                phase = .g
            }
            let attempt = try strictOptionalInteger(arguments, "attempt") ?? 1
            let modelCalls = try strictOptionalInteger(arguments, "model_calls") ?? 0
            let settlementsWritten = try strictOptionalInteger(arguments, "settlements_written") ?? 0
            guard attempt >= 1, modelCalls >= 0, settlementsWritten >= 0 else {
                throw InformationToolError.invalidArguments(
                    "attempt must be positive and model_calls/settlements_written non-negative")
            }
            let rawEvidence = try strictOptionalJSONObject(arguments, "evidence") ?? [:]
            var evidence: [String: String] = [:]
            for (key, value) in rawEvidence {
                guard let text = value as? String else {
                    throw InformationToolError.invalidArguments(
                        "evidence values must be strings: \(key)")
                }
                evidence[key] = text
            }
            let db = try openESISDatabase(databaseURL)
            let auditClientIdentityID =
                clientIdentityID ?? ESISDatabase.ownerNamespace
            guard try db.executionStateClientIdentityID(stateID) == auditClientIdentityID else {
                throw InformationToolError.invalidArguments(
                    "execution is not owned by this client identity")
            }
            let audit = db.recordFailureAudit(.init(
                executionID: executionID,
                clientIdentityID: auditClientIdentityID,
                attempt: attempt,
                phase: phase,
                cause: nil,
                origin: .request,
                evidence: evidence,
                modelCalls: modelCalls,
                settlementsWritten: settlementsWritten,
                detail: detail))
            return [
                "execution_id": executionID,
                "audit_persisted": audit.auditPersisted,
                "object_id": audit.objectID ?? "",
                "failure_class": audit.failureClass ?? "",
                "settlement_id": try db.latestSettlementID(forStateID: stateID) ?? "",
            ]

        case "vericarry_es_discard":
            let stateID = try requiredString(arguments, "state_id")
            let detail = try strictOptionalString(arguments, "detail")
                ?? "discarded by client"
            let db = try openESISDatabase(databaseURL)
            let owner = clientIdentityID ?? ESISDatabase.ownerNamespace
            guard try db.executionStateClientIdentityID(stateID) == owner else {
                throw InformationToolError.invalidArguments(
                    "execution is not owned by this client identity")
            }
            guard let lifecycle = try db.executionStateLifecycle(stateID) else {
                throw InformationToolError.invalidArguments(
                    "execution \(stateID) was never begun")
            }
            guard lifecycle == "active" else {
                throw InformationToolError.invalidArguments(
                    "execution \(stateID) is \(lifecycle), not active; only a begun-but-unsettled execution can be discarded")
            }
            guard try db.latestSettlementID(forStateID: stateID) == nil else {
                throw InformationToolError.invalidArguments(
                    "execution \(stateID) has a settlement; settled history cannot be discarded")
            }
            let audit = db.recordFailureAudit(.init(
                executionID: stateID,
                clientIdentityID: owner,
                attempt: 1,
                phase: .g,
                cause: nil,
                origin: .request,
                evidence: ["action": "discard"],
                modelCalls: 0,
                settlementsWritten: 0,
                detail: detail))
            guard try db.discardExecutionState(stateID) else {
                throw InformationToolError.invalidArguments(
                    "execution \(stateID) could not be discarded; it may have changed concurrently")
            }
            return [
                "state_id": stateID,
                "discarded": true,
                "lifecycle": "discarded",
                "audit_persisted": audit.auditPersisted,
                "object_id": audit.objectID ?? "",
            ]

        default:
            throw InformationToolError.unknownTool(name)
        }
    }
}
