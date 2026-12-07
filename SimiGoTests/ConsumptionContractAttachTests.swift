import XCTest
import SimiGoRuntimeContract

@testable import SimiGo

final class ConsumptionContractAttachTests: XCTestCase {
    private let claim = "1 发现　判断项目状态之前，先查 IS。"

    private func messages(_ roles: [String]) -> [JSONValue] {
        roles.enumerated().map { index, role in
            .object([
                "role": .string(role),
                "content": .string("block-\(index)"),
            ])
        }
    }

    private func text(_ value: JSONValue) -> String {
        value.object?["content"]?.messageText ?? ""
    }

    /// A client that sends `instructions` gets a system block at index 0; the
    /// contract rides it so nothing else in the array moves.
    func testContractAppendsToInstructionBlockWithoutMovingTheArray() {
        for role in ["developer", "system"] {
            let original = messages([role, "user", "assistant", "tool"])
            let rendered = HTTPServer.consumingContractMessages(
                original, claim: claim, noteID: "B3986D96-6DC3-4080-96EB-A102A9D07BA4")
            XCTAssertEqual(rendered.count, original.count, "\(role): shape unchanged")
            XCTAssertEqual(rendered[0].object?["role"]?.string, role)
            XCTAssertTrue(text(rendered[0]).hasPrefix("block-0\n\n[SimiGo IS 消费协议]"))
            XCTAssertTrue(text(rendered[0]).hasSuffix(claim))
            XCTAssertTrue(text(rendered[0]).contains("B3986D96-6DC3-4080-96EB-A102A9D07BA4"))
            for index in 1..<original.count {
                XCTAssertEqual(rendered[index], original[index], "\(role): tail untouched")
            }
        }
    }

    /// The attach is a render, not a write: the client array is re-read every
    /// request, so re-attaching must be byte-identical, not doubled.
    func testContractAttachIsIdempotent() {
        let once = HTTPServer.consumingContractMessages(
            messages(["developer", "user"]), claim: claim, noteID: "note-1")
        let twice = HTTPServer.consumingContractMessages(
            once, claim: claim, noteID: "note-1")
        XCTAssertEqual(once, twice)
        XCTAssertEqual(
            text(twice[0]).components(separatedBy: "[SimiGo IS 消费协议]").count, 2,
            "one marker, one contract")
    }

    /// qoder, zcode and the desktop codex client send no `instructions`: their
    /// first element is their own `user` block. That block is resent
    /// byte-identically every turn, so it is the anchor they have; the contract
    /// rides it rather than inserting a message the agent never sent.
    func testContractRidesALeadingUserBlock() {
        let original = messages(["user", "assistant"])
        let rendered = HTTPServer.consumingContractMessages(
            original, claim: claim, noteID: "note-1")
        XCTAssertEqual(rendered.count, original.count, "shape unchanged")
        XCTAssertTrue(text(rendered[0]).hasPrefix("block-0\n\n[SimiGo IS 消费协议]"))
        XCTAssertEqual(rendered[1], original[1], "tail untouched")
    }

    /// A first element with no text surface cannot carry the block.
    func testContractIsSkippedWithoutAContentBlock() {
        let original: [JSONValue] = [.object(["role": .string("assistant")])]
        XCTAssertEqual(
            HTTPServer.consumingContractMessages(original, claim: claim, noteID: "note-1"),
            original)
    }

    func testContractIsSkippedWithoutAClaim() {
        let original = messages(["system", "user"])
        XCTAssertEqual(
            HTTPServer.consumingContractMessages(original, claim: "", noteID: "note-1"),
            original)
    }

    /// The MCP/hook path renders multipart content; the chat path sends a plain
    /// string. Both must converge on the canonical string form.
    func testContractConvergesMultipartContentToString() {
        let original: [JSONValue] = [
            .object([
                "role": .string("system"),
                "content": .array([
                    .object(["type": .string("text"), "text": .string("a")]),
                    .object(["type": .string("text"), "text": .string("b")]),
                ]),
            ])
        ]
        let rendered = HTTPServer.consumingContractMessages(
            original, claim: claim, noteID: "note-1")
        XCTAssertTrue(text(rendered[0]).hasPrefix("ab\n\n[SimiGo IS 消费协议]"))
    }
}
