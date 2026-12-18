import XCTest
import VeriCarryRuntimeContract
@testable import VeriCarry

/// Pure Responses continuation payloads, exercised without an HTTPServer.
final class ResponsesContinuationPayloadsTests: XCTestCase {
    private let notice = SettlementRiskNotice(
        code: SettlementRiskNotice.upstreamMissing,
        settlementID: "set-parent",
        detail: "parent missing")

    func testRiskNoticesMapAllFields() {
        let mapped = ResponsesContinuationPayloads.riskNotices([notice])
        XCTAssertEqual(mapped.count, 1)
        XCTAssertEqual(mapped[0]["code"] as? String, "upstream_missing")
        XCTAssertEqual(mapped[0]["settlement_id"] as? String, "set-parent")
        XCTAssertEqual(mapped[0]["detail"] as? String, "parent missing")
    }

    func testManagedContinuationPayloadOutcomeAndNullReplayable() {
        func result(recomputed: Bool, reusedExecution: Bool) -> ManagedContinuationResult {
            ManagedContinuationResult(
                content: "",
                toolCalls: [],
                usage: nil,
                executionID: "exec-1",
                childESStateID: "es-child",
                settlementID: "set-child",
                declaredSnapshotID: "snap-declared",
                finalSnapshotID: "snap-final",
                fingerprint: "fp-1",
                modelCalls: 0,
                settlementsWritten: 1,
                replayable: nil,
                recomputed: recomputed,
                reusedExecution: reusedExecution)
        }

        let committed = ResponsesContinuationPayloads.managedContinuationPayload(
            result(recomputed: false, reusedExecution: false),
            policy: .allowSafeRecompute,
            anchor: "es-parent")
        XCTAssertEqual(committed["outcome"] as? String, "committed")
        XCTAssertEqual(committed["execution_id"] as? String, "exec-1")
        XCTAssertEqual(committed["es_state_id"] as? String, "es-child")
        XCTAssertEqual(committed["parent_es_state_id"] as? String, "es-parent")
        XCTAssertEqual(committed["settlement_id"] as? String, "set-child")
        XCTAssertEqual(committed["declared_snapshot_id"] as? String, "snap-declared")
        XCTAssertEqual(committed["final_snapshot_id"] as? String, "snap-final")
        XCTAssertEqual(committed["idempotency_fingerprint"] as? String, "fp-1")
        XCTAssertEqual(committed["model_calls"] as? Int, 0)
        XCTAssertEqual(committed["settlements_written"] as? Int, 1)
        XCTAssertTrue(committed["replayable"] is NSNull)
        XCTAssertEqual(committed["recompute_policy"] as? String, "allow_safe_recompute")

        let recomputed = ResponsesContinuationPayloads.managedContinuationPayload(
            result(recomputed: true, reusedExecution: false),
            policy: .never,
            anchor: "es-parent")
        XCTAssertEqual(recomputed["outcome"] as? String, "recomputed")
        XCTAssertEqual(recomputed["recompute_policy"] as? String, "never")

        let replayed = ResponsesContinuationPayloads.managedContinuationPayload(
            result(recomputed: true, reusedExecution: true),
            policy: .never,
            anchor: "es-parent")
        XCTAssertEqual(replayed["outcome"] as? String, "replayed")
        XCTAssertEqual(replayed["reused_execution"] as? Bool, true)
    }

    func testSettlementPayloadCarriesChildIdentityAndRiskNotices() {
        let outcome = ContinuationSettlementOutcome(
            settlementID: "set-child",
            identityBindingPublished: true,
            childESStateID: "es-child",
            riskNotices: [notice])
        let payload = ResponsesContinuationPayloads.settlementPayload(outcome)
        XCTAssertEqual(payload["settlement_id"] as? String, "set-child")
        XCTAssertEqual(payload["identity_binding_published"] as? Bool, true)
        XCTAssertEqual(payload["child_es_state_id"] as? String, "es-child")
        let risks = payload["risk_notices"] as? [[String: Any]]
        XCTAssertEqual(risks?.count, 1)
        XCTAssertEqual(risks?.first?["code"] as? String, "upstream_missing")
    }

    func testAdmissionPayloadOutcomeDependsOnRiskNotices() {
        let clean = ContinuationRequestBinding(
            parentESStateID: "es-parent",
            parentSettlementID: "set-parent",
            childESStateID: "es-child",
            verifiedBindings: [:],
            riskNotices: [])
        let verified = ResponsesContinuationPayloads.continuationAdmissionPayload(clean)
        XCTAssertEqual(verified["outcome"] as? String, "verified")
        XCTAssertEqual(verified["parent_es_state_id"] as? String, "es-parent")
        XCTAssertEqual(verified["parent_settlement_id"] as? String, "set-parent")
        XCTAssertTrue((verified["risk_notices"] as? [Any])?.isEmpty == true)

        let risky = ContinuationRequestBinding(
            parentESStateID: "es-parent",
            parentSettlementID: "set-parent",
            childESStateID: "es-child",
            verifiedBindings: [:],
            riskNotices: [notice])
        let accepted = ResponsesContinuationPayloads.continuationAdmissionPayload(risky)
        XCTAssertEqual(accepted["outcome"] as? String, "accepted_with_risk")
        XCTAssertEqual((accepted["risk_notices"] as? [[String: Any]])?.count, 1)
    }
}
