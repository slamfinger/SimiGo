import XCTest

@testable import SimiGo

/// Freeform (`type: "custom"`) tools — codex's `apply_patch` — survive the proxy.
///
/// Chat has no freeform type, so the declaration goes out as a one-string
/// function and the call comes back as `custom_tool_call`. The client's own
/// instructions name `apply_patch`; a request that deletes it leaves the model
/// narrating edits it has no tool to make (2026-12-04: 117 hand-written python
/// rewrites in one turn, turn ended on a described action).
final class ResponsesFreeformToolTests: XCTestCase {
    func testFreeformDeclarationBecomesOneStringFunction() throws {
        let mapped = try XCTUnwrap(HTTPServer.freeformFunctionTool([
            "type": "custom",
            "name": "apply_patch",
            "description": "Apply a patch.",
        ]))

        XCTAssertEqual(mapped.name, "apply_patch")
        XCTAssertEqual(mapped.body["name"] as? String, "apply_patch")
        let description = try XCTUnwrap(mapped.body["description"] as? String)
        XCTAssertTrue(description.contains("Apply a patch."))
        XCTAssertTrue(description.contains("`input`"))

        let parameters = try XCTUnwrap(mapped.body["parameters"] as? [String: Any])
        XCTAssertEqual(parameters["required"] as? [String], ["input"])
        let properties = try XCTUnwrap(parameters["properties"] as? [String: Any])
        let input = try XCTUnwrap(properties["input"] as? [String: Any])
        XCTAssertEqual(input["type"] as? String, "string")
    }

    func testFreeformDeclarationWithoutNameIsRefused() {
        XCTAssertNil(HTTPServer.freeformFunctionTool(["type": "custom"]))
        XCTAssertNil(HTTPServer.freeformFunctionTool(["type": "custom", "name": "  "]))
    }

    func testFreeformCallReturnsCustomToolCall() {
        let state = ResponsesStreamState(customToolNames: ["apply_patch"])
        let call = ParsedToolCall(
            id: "call_1",
            name: "apply_patch",
            arguments: ["input": .string("*** Begin Patch\n*** End Patch")])

        let events = state.appendToolCall(call)
        let done = events.last
        XCTAssertEqual(done?["type"] as? String, "response.output_item.done")
        let item = done?["item"] as? [String: Any]
        XCTAssertEqual(item?["type"] as? String, "custom_tool_call")
        XCTAssertEqual(item?["call_id"] as? String, "call_1")
        XCTAssertEqual(item?["name"] as? String, "apply_patch")
        XCTAssertEqual(item?["input"] as? String, "*** Begin Patch\n*** End Patch")
        XCTAssertNil(item?["arguments"])

        let types = events.compactMap { $0["type"] as? String }
        XCTAssertEqual(types, [
            "response.output_item.added",
            "response.custom_tool_call_input.delta",
            "response.custom_tool_call_input.done",
            "response.output_item.done",
        ])
    }

    func testOrdinaryFunctionCallKeepsFunctionShape() {
        let state = ResponsesStreamState(customToolNames: ["apply_patch"])
        let call = ParsedToolCall(
            id: "call_2",
            name: "exec_command",
            arguments: ["cmd": .string("ls")])

        let events = state.appendToolCall(call)
        let item = events.last?["item"] as? [String: Any]
        XCTAssertEqual(item?["type"] as? String, "function_call")
        XCTAssertNotNil(item?["arguments"])
        XCTAssertNil(item?["input"])
    }

    /// A declared freeform tool called without the declared key is still a call:
    /// the reply falls back to `function_call` rather than vanishing.
    func testFreeformCallWithoutInputFallsBack() {
        let state = ResponsesStreamState(customToolNames: ["apply_patch"])
        let call = ParsedToolCall(
            id: "call_3",
            name: "apply_patch",
            arguments: ["patch": .string("*** Begin Patch")])

        let events = state.appendToolCall(call)
        let item = events.last?["item"] as? [String: Any]
        XCTAssertEqual(item?["type"] as? String, "function_call")
        XCTAssertNil(item?["input"])
    }
}
