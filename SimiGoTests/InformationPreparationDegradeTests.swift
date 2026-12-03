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
}
