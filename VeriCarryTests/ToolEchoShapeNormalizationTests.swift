import XCTest
@testable import VeriCarry

/// Shape equivalence of tool-echo normalization: split shape (text + consecutive call slots)
/// is absorbed by the ledger shape; same-position calls align only when `tool_calls` differs.
///
/// The null↔"" difference in `content` does **not** trigger a replace, nor join prefix checks:
/// `makeChatMessages` folds both to empty text, and `isPrefix` (shared by same-key reuse and
/// cross-key adoption gates) cannot observe it (2026-10-29 real-machine trace, source review,
/// ACCEPTANCE §3.34 "attribution correction").
final class ToolEchoShapeNormalizationTests: XCTestCase {
    private func call(id: String, arguments: String) -> JSONValue {
        .object([
            "id": .string(id),
            "type": .string("function"),
            "function": .object([
                "name": .string("echo"),
                "arguments": .string(arguments),
            ]),
        ])
    }

    private func assistant(
        content: JSONValue? = nil,
        calls: [JSONValue] = []
    ) -> JSONValue {
        var object: [String: JSONValue] = ["role": .string("assistant")]
        if let content { object["content"] = content }
        if !calls.isEmpty { object["tool_calls"] = .array(calls) }
        return .object(object)
    }

    private func user(_ text: String) -> JSONValue {
        .object(["role": .string("user"), "content": .string(text)])
    }

    private func toolResult(id: String, text: String) -> JSONValue {
        .object([
            "role": .string("tool"),
            "tool_call_id": .string(id),
            "content": .string(text),
        ])
    }

    private var ledger: [JSONValue] {
        [
            user("现在几点？"),
            assistant(content: .null, calls: [call(id: "call_1", arguments: "{}")]),
            toolResult(id: "call_1", text: "12:00"),
        ]
    }

    /// Echo verbatim (including null) makes no pointless replacement.
    func testFaithfulEchoIsUnchanged() {
        let result = NativeMLX.normalizeToolEcho(ledger, against: ledger)

        XCTAssertFalse(result.changed)
        XCTAssertEqual(result.replacedCalls, 0)
        XCTAssertEqual(result.messages, ledger)
    }

    /// Different call id = real prefix change; normalization must not hide it.
    func testDifferentCallIdentityIsNotNormalized() {
        var incoming = ledger
        incoming[1] = assistant(content: .null, calls: [call(id: "call_other", arguments: "{}")])

        let result = NativeMLX.normalizeToolEcho(incoming, against: ledger)

        XCTAssertFalse(result.changed)
        XCTAssertEqual(result.messages, incoming)
    }

    /// Text-slot/call-slot split shape (most clients) still merges along the absorption path.
    func testSplitFormIsStillMerged() {
        let incoming: [JSONValue] = [
            user("现在几点？"),
            assistant(content: .string("")),
            assistant(calls: [call(id: "call_1", arguments: "{}")]),
            toolResult(id: "call_1", text: "12:00"),
        ]

        let result = NativeMLX.normalizeToolEcho(incoming, against: ledger)

        XCTAssertEqual(result.mergedPairs, 1)
        XCTAssertEqual(result.messages, ledger)
    }

    func testEmptyObjectToolArgumentsAreValid() throws {
        let empty = NativeMLX.decodeToolArguments(Data("{}".utf8))
        XCTAssertNotNil(empty)
        XCTAssertTrue(try XCTUnwrap(empty).isEmpty)
        XCTAssertNil(NativeMLX.decodeToolArguments(Data("[]".utf8)))
        XCTAssertNil(NativeMLX.decodeToolArguments(Data("{invalid".utf8)))
    }

    func testOneMalformedEchoedToolCallDoesNotDropItsValidSiblings() {
        let validFirst = call(id: "call-1", arguments: #"{"value":1}"#)
        let invalid = call(id: "call-invalid", arguments: "{invalid")
        let validEmpty = call(id: "call-2", arguments: "{}")

        let parsed = NativeMLX.parseToolCalls(
            .array([validFirst, invalid, validEmpty]))

        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed.compactMap(\.id), ["call-1", "call-2"])
    }

}
