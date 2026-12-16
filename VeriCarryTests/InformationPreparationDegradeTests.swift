import XCTest
import VeriCarryRuntimeContract

@testable import VeriCarry

/// A failed IS read before generation no longer rejects the whole turn (owner 2026-12-03).
///
/// 2026-12-03 12:30 measured: one `ESISDatabase.DatabaseError` in prepare
/// turned straight into 503; after 5 reconnects the window died. An unreadable IS should only mean
/// "this turn has no injectable blocks", not "this turn may not generate" — three things pinned:
/// carrier errors degrade to plain forward, demand errors likewise, param errors still throw.
final class InformationPreparationDegradeTests: XCTestCase {

    private var original: [JSONValue] {
        [
            .object(["role": .string("user"), "content": .string("继续")]),
            .object(["role": .string("assistant"), "content": .string("好")]),
        ]
    }

    func testCarrierFailureForwardsWithoutBlock() throws {
        let out = try HTTPServer.prepareInfoTurnDegrading(original) {
            throw ESISDatabase.DatabaseError.sql("FOREIGN KEY constraint failed")
        }
        XCTAssertNil(out.turn, "读不出来就没有 turn：这一轮不结算")
        XCTAssertEqual(out.messages, original, "退回客户端原始数组，一字不改")
    }

    func testDemandFailureForwardsWithoutBlock() throws {
        let out = try HTTPServer.prepareInfoTurnDegrading(original) {
            throw ESISDatabase.InformationDemandError.retrievalSettlementUnavailable(
                "is-retrieval:x")
        }
        XCTAssertNil(out.turn)
        XCTAssertEqual(out.messages, original)
    }

    func testClientArgumentErrorsStillThrow() {
        XCTAssertThrowsError(
            try HTTPServer.prepareInfoTurnDegrading(original) {
                throw HTTPServer.InformationToolError.invalidArguments("root_ids must be unique")
            }
        ) { error in
            guard case HTTPServer.InformationToolError.invalidArguments = error else {
                return XCTFail("参数错误必须照抛，不能被降级掩盖：\(error)")
            }
        }
    }

    /// `information_space_unavailable` as a client-visible error is gone (owner
    /// 2026-12-03: "Another gate? Delete it, it is not needed any more!"). Two things pinned:
    /// carrier/demand errors no longer return 503 to make the agent reconnect; only a real conflict
    /// (same turn edited concurrently) is still 409. An anti-regression guard, not a runtime gate.
    func testInformationErrorsNoLongerMapTo503() {
        let cases: [Error] = [
            ESISDatabase.DatabaseError.sql("FOREIGN KEY constraint failed"),
            ESISDatabase.InformationDemandError.retrievalSettlementUnavailable("is-retrieval:x"),
            ESISDatabase.InformationDemandError.missingDemand("d1"),
            ESISDatabase.InformationDemandError.producerSettlementUnavailable("s1"),
        ]
        for error in cases {
            let failure = HTTPServer.clientFacingFailure(error)
            XCTAssertNotEqual(failure.status, 503, "\(error) 不该再是 503")
            XCTAssertNotEqual(
                failure.type, "information_space_unavailable",
                "\(error) 不该再是 information_space_unavailable")
        }
    }

    func testDemandConflictStaysConflict() {
        let failure = HTTPServer.clientFacingFailure(
            ESISDatabase.InformationDemandError.advancementConflict(
                demandID: "d1", existingSettlementID: "s1", requestedSettlementID: "s2"))
        XCTAssertEqual(failure.status, 409)
        XCTAssertEqual(failure.type, "information_demand_conflict")
    }
}
