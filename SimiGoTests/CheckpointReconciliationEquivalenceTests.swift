import XCTest
import MLXLMCommon
@testable import SimiGo

/// Experiment A (null-equivalence, BETA4-PROD-FINDINGS-1 §3): pure tool-turn assistant
/// content rewritten from `""` to null. Four layers locked:
///   1. shape: empty → .null, non-empty unchanged;
///   2. render invariant: the null form fed back into makeChatMessages still gives content == "";
///   3. reconciliation target: a new checkpoint (null) and a new client echo (null) reconcile;
///   4. legacy transient: an old checkpoint ("") against a null echo stays stale (a documented
///      one-transient expectation, not silently swallowed).
final class CheckpointReconciliationEquivalenceTests: XCTestCase {
    private let toolCall = ToolCall(
        function: .init(name: "search", arguments: ["query": .string("x")]),
        id: "call-123")

    /// The Codex client echo shape: the tool_call assistant message has content null and
    /// function.arguments as stringified JSON (OpenAI wire shape).
    private func clientEcho(content: SimiGo.JSONValue) -> SimiGo.JSONValue {
        .object([
            "role": .string("assistant"),
            "content": content,
            "tool_calls": .array([.object([
                "id": .string("call-123"),
                "type": .string("function"),
                "function": .object([
                    "name": .string("search"),
                    "arguments": .string("{\"query\":\"x\"}"),
                ]),
            ])]),
        ])
    }

    private func userTurn(_ text: String) -> SimiGo.JSONValue {
        return .object([
            "role": .string("user"),
            "content": .string(text),
        ])
    }

    private func legacyCheckpoint(content: SimiGo.JSONValue) -> SimiGo.JSONValue {
        .object([
            "role": .string("assistant"),
            "content": content,
            "tool_calls": .array([.object([
                "id": .string("call-123"),
                "type": .string("function"),
                "function": .object([
                    "name": .string("search"),
                    "arguments": .string("{\"query\":\"x\"}"),
                ]),
            ])]),
        ])
    }

    func testEmptyContentWritesNullAndNonEmptyUnchanged() {
        let empty = NativeMLX.assistantToJSON(content: "", toolCalls: [toolCall])
        guard case .object(let object) = empty else { return XCTFail("expected object") }
        XCTAssertEqual(object["content"], .null)

        let nonEmpty = NativeMLX.assistantToJSON(content: "你好", toolCalls: [])
        guard case .object(let object2) = nonEmpty else { return XCTFail("expected object") }
        XCTAssertEqual(object2["content"], .string("你好"))
    }

    /// Render invariant: the null form and the old "" form must produce the same Chat.Message
    /// (coerceContent(.null) == "") — rendering and isPrefix unchanged.
    func testNullFormRoundTripsToEmptyRenderContent() {
        let json = NativeMLX.assistantToJSON(content: "", toolCalls: [toolCall])
        let messages = NativeMLX.makeChatMessages([json])
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.content, "")
        XCTAssertNotNil(messages.first?.tool)
    }

    /// A's success condition (reconciliation layer): a new checkpoint (null) and a new client echo
    /// (null) must pass render-path field reconciliation → restore is no longer always stale.
    func testNewCheckpointReconcilesWithNullEcho() {
        let checkpoint = NativeMLX.assistantToJSON(content: "", toolCalls: [toolCall])
        let incoming: [SimiGo.JSONValue] = [
            clientEcho(content: .null),
            userTurn("go"),
        ]
        XCTAssertTrue(
            ExecutionPolicy.rollforwardCompatible(incoming: incoming, restoredHistory: [checkpoint]),
            "null 形态两侧必须 reconcile")
    }

    /// Legacy transient (documented): an old checkpoint ("") against a null echo stays stale —
    /// locking "the transient happens for one turn only and is not silently swallowed".
    func testLegacyEmptyStringCheckpointStaysStaleAgainstNullEcho() {
        let incoming: [SimiGo.JSONValue] = [
            clientEcho(content: .null),
            userTurn("go"),
        ]
        XCTAssertFalse(
            ExecutionPolicy.rollforwardCompatible(
                incoming: incoming,
                restoredHistory: [legacyCheckpoint(content: .string(""))]))
    }

    /// Old checkpoint ("") against an old echo (""): behaviour unchanged, compatibility holds.
    func testLegacyPairRemainsCompatible() {
        let incoming: [SimiGo.JSONValue] = [
            clientEcho(content: .string("")),
            userTurn("go"),
        ]
        XCTAssertTrue(
            ExecutionPolicy.rollforwardCompatible(
                incoming: incoming,
                restoredHistory: [legacyCheckpoint(content: .string(""))]))
    }
}
