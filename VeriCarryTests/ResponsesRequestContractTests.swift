import Foundation
import XCTest
import VeriCarryRuntimeContract

@testable import VeriCarry

/// Pure Responses request-contract rules (field allowlist, advisory check,
/// result-contract validation) are exercised directly without an HTTPServer.
final class ResponsesRequestContractTests: XCTestCase {
    func testUnsupportedFieldsAreSortedAndKnownFieldsIgnored() {
        let request: [String: Any] = [
            "model": "m", "input": "hello",
            "unsupported_zeta": true, "unsupported_alpha": 1,
        ]
        XCTAssertEqual(
            ResponsesRequestContract.unsupportedFields(in: request),
            ["unsupported_alpha", "unsupported_zeta"])
        XCTAssertTrue(
            ResponsesRequestContract.unsupportedFields(
                in: ["model": "m", "input": "x", "reasoning": ["effort": "high"]]
            ).isEmpty)
    }

    func testReasoningEffortReadsNestedEffort() {
        XCTAssertEqual(
            ResponsesRequestContract.reasoningEffort(in: ["reasoning": ["effort": "high"]]),
            "high")
        XCTAssertNil(ResponsesRequestContract.reasoningEffort(in: ["reasoning": "high"]))
        XCTAssertNil(ResponsesRequestContract.reasoningEffort(in: [:]))
    }

    func testReasoningTraceLineNamesRequestedAppliedDispositionAndRoute() {
        let line = ResponsesRequestContract.reasoningTraceLine(
            requested: "high",
            applied: "reasoning_effort=high",
            disposition: .applied,
            route: "reasoning-model")
        XCTAssertEqual(
            line,
            "[PROTOCOL] responses_reasoning requested=high"
                + " applied=reasoning_effort=high disposition=applied route=reasoning-model")
    }

    func testAdvisoryCheckAcceptsCodexShapeAndReportsIgnoredInclude() {
        let check = ResponsesRequestContract.advisoryCheck(
            in: [
                "reasoning": ["effort": "high", "summary": "auto"],
                "include": ["reasoning.encrypted_content"],
            ],
            requestedModelID: "reasoning-model")
        XCTAssertNil(check.violation)
        XCTAssertEqual(
            check.traces,
            [
                "[PROTOCOL] responses_include ignored=[\"reasoning.encrypted_content\"]"
                    + " route=reasoning-model",
            ])
    }

    func testAdvisoryCheckRefusesContradictionsAndNamesTheField() {
        XCTAssertEqual(
            ResponsesRequestContract.advisoryCheck(
                in: ["reasoning": "high"], requestedModelID: "m").violation,
            "reasoning shape")
        XCTAssertEqual(
            ResponsesRequestContract.advisoryCheck(
                in: ["reasoning": ["effort": "none"], "enable_thinking": true],
                requestedModelID: "m").violation,
            "effort=none with explicit thinking switch")
        XCTAssertEqual(
            ResponsesRequestContract.advisoryCheck(
                in: ["include": "reasoning.encrypted_content"], requestedModelID: "m").violation,
            "include shape")
        XCTAssertEqual(
            ResponsesRequestContract.advisoryFieldError(violation: "reasoning shape"),
            "Unsupported Responses advisory field: reasoning shape")
    }

    func testResultContractRequiresSettlementAndNamedContract() {
        let fields: [String: Any] = [
            "content": [
                "pattern": "^RESULT=(.+)$", "capture_group": 1,
                "type": "string", "normalize": "trim", "nonempty": true,
            ],
        ]
        let named: [String: Any] = [
            "schema_version": "vericarry.result-contract/v1",
            "contract_id": "vericarry.tests.result",
            "fields": fields,
            "constraints": [],
        ]

        if case .refused(let terminal) = ResponsesRequestContract.validatedResultContract(
            named, settleRequested: false) {
            XCTAssertEqual(terminal, .resultContractWithoutSettlement)
        } else {
            XCTFail("a contract without settlement must be refused")
        }

        guard case .usable(let data) = ResponsesRequestContract.validatedResultContract(
            named, settleRequested: true) else {
            return XCTFail("a named valid contract must be usable")
        }
        let canonical = String(data: data, encoding: .utf8) ?? ""
        XCTAssertTrue(canonical.contains("\"contract_id\":\"vericarry.tests.result\""))

        let unnamed: [String: Any] = [
            "schema_version": "vericarry.result-contract/v1",
            "fields": fields,
            "constraints": [],
        ]
        guard case .refused(let terminal) = ResponsesRequestContract.validatedResultContract(
            unnamed, settleRequested: true) else {
            return XCTFail("an unnamed contract must be refused")
        }
        XCTAssertEqual(terminal, .resultContractInvalid(detail: "CONTRACT_ID_REQUIRED"))
    }

    func testContinuationFieldsTrimAnchorAndAcceptBooleanSettle() {
        let fields = ResponsesRequestContract.continuationFields(in: [
            "previous_es_state_id": "  es-123  ",
            "continuation_settle": true,
            "settlement_consumption": ["not": "interpreted here"],
        ])
        XCTAssertTrue(fields.esStateIDPresent)
        XCTAssertEqual(fields.esStateID, "es-123")
        XCTAssertTrue(fields.continuationSettle)
        XCTAssertNil(fields.requestShapeError)
        XCTAssertTrue(fields.settlementConsumptionPresent)
        XCTAssertNotNil(fields.settlementConsumptionRaw)
    }

    func testContinuationFieldsRejectNonBooleanSettleBeforeContractValidation() {
        let fields = ResponsesRequestContract.continuationFields(in: [
            "continuation_settle": "true",
            "result_contract": ["schema_version": "vericarry.result-contract/v1"],
        ])
        XCTAssertFalse(fields.continuationSettle)
        XCTAssertEqual(fields.requestShapeError, .invalidContinuationSettle)
        XCTAssertNil(fields.resultContract)
        XCTAssertNil(fields.resultContractError)
    }

    func testContinuationFieldsReportResultContractWithoutSettlement() {
        let fields = ResponsesRequestContract.continuationFields(in: [
            "result_contract": [
                "schema_version": "vericarry.result-contract/v1",
                "contract_id": "vericarry.tests.result",
            ],
        ])
        XCTAssertNil(fields.requestShapeError)
        XCTAssertNil(fields.resultContract)
        XCTAssertEqual(fields.resultContractError, .resultContractWithoutSettlement)
    }

    func testContinuationFieldsRecordAnchorPresenceEvenWhenNotAString() {
        let fields = ResponsesRequestContract.continuationFields(in: [
            "previous_es_state_id": 42,
        ])
        XCTAssertTrue(fields.esStateIDPresent)
        XCTAssertNil(fields.esStateID)
    }
}
