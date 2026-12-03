import XCTest
import SimiGoRuntimeContract

@testable import SimiGo

/// 生成前读 IS 失败不再拒绝整轮（owner 2026-12-03）。
///
/// 2026-12-03 12:30 实测：一次 `ESISDatabase.DatabaseError` 在 prepare 里
/// 直接变成 503，客户端重连 5 次后整窗终止。读不出来只该意味着「这一轮没有
/// 可注入的块」，不该意味着「这一轮不许生成」——所以这里钉住三条：
/// 载体错误降级成原样转发、需求错误同样降级、客户端参数错误仍然照抛。
final class InformationPreparationDegradeTests: XCTestCase {

    private var original: [JSONValue] {
        [
            .object(["role": .string("user"), "content": .string("继续")]),
            .object(["role": .string("assistant"), "content": .string("好")]),
        ]
    }

    func testCarrierFailureForwardsWithoutBlock() throws {
        let out = try HTTPServer.prepareInformationTurnDegrading(original) {
            throw ESISDatabase.DatabaseError.sql("FOREIGN KEY constraint failed")
        }
        XCTAssertNil(out.turn, "读不出来就没有 turn：这一轮不结算")
        XCTAssertEqual(out.messages, original, "退回客户端原始数组，一字不改")
    }

    func testDemandFailureForwardsWithoutBlock() throws {
        let out = try HTTPServer.prepareInformationTurnDegrading(original) {
            throw ESISDatabase.InformationDemandError.retrievalSettlementUnavailable(
                "is-retrieval:x")
        }
        XCTAssertNil(out.turn)
        XCTAssertEqual(out.messages, original)
    }

    func testClientArgumentErrorsStillThrow() {
        XCTAssertThrowsError(
            try HTTPServer.prepareInformationTurnDegrading(original) {
                throw HTTPServer.MCPToolError.invalidArguments("root_ids must be unique")
            }
        ) { error in
            guard case HTTPServer.MCPToolError.invalidArguments = error else {
                return XCTFail("参数错误必须照抛，不能被降级掩盖：\(error)")
            }
        }
    }

    /// `information_space_unavailable` 作为客户端可见错误已删除（owner
    /// 2026-12-03：「又是这个门？彻底删除，不再需要！」）。钉住两件事：
    /// 载体/需求错误不再回 503 让 agent 重连；只有真冲突（同一轮被并发改）
    /// 还是 409。这条是防回潮的护栏，不是运行时的门。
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
