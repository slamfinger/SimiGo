import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// Pure wire-payload builders for Responses continuation admission and
/// settlement, lifted out of the HTTPServer extension so their JSON shapes
/// can be tested without a connection or a store.
enum ResponsesContinuationPayloads {

    static func riskNotices(
        _ notices: [SettlementRiskNotice]
    ) -> [[String: Any]] {
        notices.map { notice in
            [
                "code": notice.code,
                "settlement_id": notice.settlementID,
                "detail": notice.detail,
            ]
        }
    }

    static func managedContinuationPayload(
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

    static func settlementPayload(
        _ outcome: ContinuationSettlementOutcome
    ) -> [String: Any] {
        [
            "settlement_id": outcome.settlementID,
            "identity_binding_published": outcome.identityBindingPublished,
            // Child ES identity: the settlement belongs to this state, and it
            // is the anchor a subsequent continuation must pass as
            // `previous_es_state_id`.
            "child_es_state_id": outcome.childESStateID,
            "risk_notices": riskNotices(outcome.riskNotices),
        ]
    }

    static func continuationAdmissionPayload(
        _ binding: ContinuationRequestBinding
    ) -> [String: Any] {
        [
            "outcome": binding.riskNotices.isEmpty
                ? "verified"
                : "accepted_with_risk",
            "parent_es_state_id": binding.parentESStateID,
            "parent_settlement_id": binding.parentSettlementID,
            "risk_notices": riskNotices(binding.riskNotices),
        ]
    }
}
