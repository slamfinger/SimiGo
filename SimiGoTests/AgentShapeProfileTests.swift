import Foundation
import XCTest
import SimiGoRuntimeContract

@testable import SimiGo

/// The rules that decide which `user` block is the turn's question. They are the
/// render path's own rules, so every case here is a settle decision, not a report.
final class AgentShapeProfileTests: XCTestCase {
    private func block(_ text: String) -> JSONValue {
        .object(["role": .string("user"), "content": .string(text)])
    }

    func testCompactionOpenersAreRecognized() {
        let table = AgentShapeTable.shared
        XCTAssertTrue(table.opensCompactionRequest(
            "You are performing a CONTEXT CHECKPOINT COMPACTION. Please generate..."))
        XCTAssertFalse(table.opensCompactionRequest("继续"))
    }

    func testClientSummaryIsNotAQuestion() {
        XCTAssertTrue(AgentShapeTable.shared.isNonQuestion(
            "Another language model started to solve this problem and produced a summary"))
        XCTAssertFalse(AgentShapeTable.shared.isNonQuestion("继续"))
    }

    /// A tagged block is a carrier wherever it sits; the last remaining user block
    /// is the question. This is the codex array.
    func testTagBlockIsCarrierAndLastUserIsQuestion() {
        let messages: [JSONValue] = [
            block("<environment_context>\ncwd=/tmp\n</environment_context>"),
            .object(["role": .string("assistant"), "content": .string("ok")]),
            block("第一个问题"),
            block("第二个问题"),
        ]
        let result = HTTPServer.userBlockKinds(in: messages)
        XCTAssertEqual(result.question, 3)
        XCTAssertEqual(result.kinds[0], .carrierTag)
        XCTAssertEqual(result.kinds[2], .turn)
        XCTAssertEqual(result.kinds[3], .question)
    }

    /// qoder / zcode: the scaffolding and the question share one block, so the block
    /// is the question and the envelope is stripped from the query, not from the
    /// classification.
    func testEnvelopeAndQuestionInOneBlockIsStillTheQuestion() {
        let messages: [JSONValue] = [
            block("<system-reminder>cwd=/tmp</system-reminder>\n\n继续"),
        ]
        let result = HTTPServer.userBlockKinds(in: messages)
        XCTAssertEqual(result.question, 0)
        XCTAssertEqual(result.kinds[0], .question)
    }

    /// A registered opener behind the question is a carrier, so the turn settles on
    /// the question in front of it.
    func testRegisteredSummaryBehindQuestionIsCarrier() {
        let messages: [JSONValue] = [
            block("继续"),
            block("Another language model started to solve this problem and produced a summary"),
        ]
        let result = HTTPServer.userBlockKinds(in: messages)
        XCTAssertEqual(result.question, 0)
        XCTAssertEqual(result.kinds[1], .carrierPrefix)
    }

    /// The same shape with an opener the table does not know: a summary-sized block
    /// behind another candidate is demoted, never settled onto.
    func testUnknownSummaryBehindQuestionIsDemoted() {
        let messages: [JSONValue] = [
            block("继续"),
            block(String(repeating: "摘要", count: 1000)),
        ]
        let result = HTTPServer.userBlockKinds(in: messages)
        XCTAssertEqual(result.question, 0)
        XCTAssertEqual(result.kinds[1], .trailingSummary)
    }

    /// A long question with nothing before it stays the question: the demotion needs
    /// a candidate behind it, because an agent sends one request per turn.
    func testLongQuestionAloneIsNotDemoted() {
        let messages: [JSONValue] = [block(String(repeating: "长问题", count: 1000))]
        let result = HTTPServer.userBlockKinds(in: messages)
        XCTAssertEqual(result.question, 0)
        XCTAssertEqual(result.kinds[0], .question)
    }

    /// A long pasted question after an assistant turn is the question. Size alone
    /// must not demote it: the turn would settle on the previous question, and its
    /// retrieval, IS attach index and chat row would all name the wrong turn.
    func testLongQuestionAfterAssistantTurnIsNotDemoted() {
        let messages: [JSONValue] = [
            block("第一个问题"),
            .object(["role": .string("assistant"), "content": .string("答")]),
            block(String(repeating: "长问题", count: 1000)),
        ]
        let result = HTTPServer.userBlockKinds(in: messages)
        XCTAssertEqual(result.question, 2)
        XCTAssertEqual(result.kinds[0], .turn)
        XCTAssertEqual(result.kinds[2], .question)
    }

    /// An envelope block in front of the question is a carrier, not the question a
    /// summary would replace: the long block behind it stays the question.
    func testLongQuestionAfterCarrierBlockIsNotDemoted() {
        let messages: [JSONValue] = [
            block("<environment_context>\ncwd=/tmp\n</environment_context>"),
            block(String(repeating: "长问题", count: 1000)),
        ]
        let result = HTTPServer.userBlockKinds(in: messages)
        XCTAssertEqual(result.question, 1)
        XCTAssertEqual(result.kinds[0], .carrierTag)
        XCTAssertEqual(result.kinds[1], .question)
    }
}
