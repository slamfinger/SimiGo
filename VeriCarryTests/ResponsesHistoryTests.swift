import XCTest
@testable import VeriCarry

/// Pure Responses history assembly rules, exercised without an HTTPServer or
/// Responses store.
final class ResponsesHistoryTests: XCTestCase {
    private func msg(_ role: String, _ text: String) -> JSONValue {
        .object(["role": .string(role), "content": .string(text)])
    }

    func testSplitEnvelopeIsPure() {
        let split = ResponsesHistory.splitEnvelope([
            msg("system", "s1"),
            msg("developer", "d1"),
            msg("user", "u1"),
            msg("system", "mid"),
        ])
        XCTAssertEqual(split.preambleMessages, [msg("system", "s1"), msg("developer", "d1")])
        XCTAssertEqual(split.historyMessages, [msg("user", "u1"), msg("system", "mid")])
    }

    func testMergeMessagesPrefersCurrentPreambleAndKeepsParentHistory() {
        let parentPreamble = [msg("system", "parent")]
        let parentHistory = [msg("user", "old")]
        let currentPreamble = [msg("system", "current")]
        let currentHistory = [msg("user", "new")]

        XCTAssertEqual(
            ResponsesHistory.mergeMessages(
                parentPreamble: parentPreamble,
                parentHistory: parentHistory,
                currentPreamble: currentPreamble,
                currentHistory: currentHistory),
            [msg("system", "current"), msg("user", "old"), msg("user", "new")])
    }

    func testMergeMessagesFallsBackToParentPreamble() {
        XCTAssertEqual(
            ResponsesHistory.mergeMessages(
                parentPreamble: [msg("system", "parent")],
                parentHistory: [msg("assistant", "old")],
                currentPreamble: [],
                currentHistory: [msg("user", "new")]),
            [msg("system", "parent"), msg("assistant", "old"), msg("user", "new")])
    }

    func testAppendParentHistorySkipsNilParent() {
        let current = [msg("user", "new")]
        XCTAssertEqual(
            ResponsesHistory.appendParentHistory(
                parentHistory: nil, currentHistory: current),
            current)
        XCTAssertEqual(
            ResponsesHistory.appendParentHistory(
                parentHistory: [msg("assistant", "old")], currentHistory: current),
            [msg("assistant", "old"), msg("user", "new")])
    }

    func testAppendAssistantOutputEmitsToolCallsAndSkipsEmptyTurns() {
        let base = [msg("user", "hello")]
        XCTAssertEqual(
            ResponsesHistory.appendAssistantOutput(
                historyMessages: base, content: "", calls: []),
            base)

        let call = ParsedToolCall(
            id: "call-1",
            name: "lookup",
            arguments: ["q": .string("x")])
        let withTool = ResponsesHistory.appendAssistantOutput(
            historyMessages: base, content: "checking", calls: [call])
        XCTAssertEqual(withTool.count, 2)
        let assistant = withTool[1].object
        XCTAssertEqual(assistant?["role"]?.string, "assistant")
        XCTAssertEqual(assistant?["content"]?.string, "checking")
        let toolCalls = assistant?["tool_calls"]?.array
        XCTAssertEqual(toolCalls?.count, 1)
        XCTAssertEqual(toolCalls?[0].object?["id"]?.string, "call-1")
        XCTAssertEqual(
            toolCalls?[0].object?["function"]?.object?["name"]?.string,
            "lookup")
        XCTAssertEqual(
            toolCalls?[0].object?["function"]?.object?["arguments"]?.string,
            call.argumentsJSON)
    }

    func testShouldStoreDefaultsTrue() {
        XCTAssertTrue(ResponsesHistory.shouldStore([:]))
        XCTAssertFalse(ResponsesHistory.shouldStore(["store": false]))
        XCTAssertTrue(ResponsesHistory.shouldStore(["store": true]))
        XCTAssertTrue(ResponsesHistory.shouldStore(["store": "not-a-bool"]))
    }
}
