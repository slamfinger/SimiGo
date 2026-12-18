import XCTest
import VeriCarryRuntimeContract
@testable import VeriCarry

/// Pure Responses response-body construction, exercised without an HTTPServer.
final class ResponsesOutputTests: XCTestCase {
    func testBuildOutputIncludesMessageAndAddressedToolCall() {
        let call = ParsedToolCall(
            id: "call-1",
            name: "lookup",
            arguments: ["q": .string("x")])
        let address = IRToolAddress(namespace: "ns", name: "lookup")
        let items = ResponsesOutput.buildOutput(
            content: "hello",
            calls: [call],
            toolAddresses: ["lookup": address])

        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0]["type"] as? String, "message")
        XCTAssertEqual(items[0]["role"] as? String, "assistant")
        let messageContent = items[0]["content"] as? [[String: Any]]
        XCTAssertEqual(messageContent?.first?["type"] as? String, "output_text")
        XCTAssertEqual(messageContent?.first?["text"] as? String, "hello")

        XCTAssertEqual(items[1]["type"] as? String, "function_call")
        XCTAssertEqual(items[1]["call_id"] as? String, "call-1")
        XCTAssertEqual(items[1]["name"] as? String, "lookup")
        XCTAssertEqual(items[1]["namespace"] as? String, "ns")
        XCTAssertEqual(items[1]["arguments"] as? String, call.argumentsJSON)
    }

    func testBuildOutputEmptyIsEmpty() {
        XCTAssertTrue(ResponsesOutput.buildOutput(content: "", calls: []).isEmpty)
    }

    func testInProgressResponseCarriesModelAndDefaults() {
        let body = ResponsesOutput.makeInProgressResponse(
            responseId: "resp-1",
            created: 123,
            json: ["instructions": "sys", "metadata": ["a": 1]],
            model: "reported-model")

        XCTAssertEqual(body["id"] as? String, "resp-1")
        XCTAssertEqual(body["status"] as? String, "in_progress")
        XCTAssertEqual(body["model"] as? String, "reported-model")
        XCTAssertEqual(body["instructions"] as? String, "sys")
        XCTAssertEqual(body["metadata"] as? [String: Int], ["a": 1])
        XCTAssertTrue(body["error"] is NSNull)
        XCTAssertTrue(body["incomplete_details"] is NSNull)
        XCTAssertTrue((body["output"] as? [Any])?.isEmpty == true)
    }

    func testResponseObjectCompleteUsesUsageAndDefaults() {
        let usage = GenerationUsageReport(
            promptTokens: 3, generationTokens: 4, cachedPromptTokens: 1)
        let body = ResponsesOutput.makeResponseObject(
            responseId: "resp-1",
            created: 123,
            json: [:],
            output: [],
            usage: usage,
            completion: .complete,
            model: "reported-model")

        XCTAssertEqual(body["status"] as? String, "completed")
        XCTAssertTrue(body["incomplete_details"] is NSNull)
        XCTAssertEqual(body["model"] as? String, "reported-model")
        XCTAssertEqual(body["parallel_tool_calls"] as? Bool, true)
        XCTAssertEqual(body["store"] as? Bool, true)
        XCTAssertEqual(body["temperature"] as? Int, 1)
        XCTAssertEqual(body["top_p"] as? Int, 1)
        XCTAssertEqual(body["tool_choice"] as? String, "auto")
        XCTAssertEqual(body["truncation"] as? String, "disabled")
        XCTAssertTrue(body["instructions"] is NSNull)
        XCTAssertTrue(body["previous_response_id"] is NSNull)
        XCTAssertTrue(body["user"] is NSNull)
        let usagePayload = body["usage"] as? [String: Any]
        XCTAssertEqual(usagePayload?["input_tokens"] as? Int, 3)
        XCTAssertEqual(usagePayload?["output_tokens"] as? Int, 4)
        XCTAssertEqual(usagePayload?["total_tokens"] as? Int, 7)
        let inputDetails = usagePayload?["input_tokens_details"] as? [String: Any]
        XCTAssertEqual(inputDetails?["cached_tokens"] as? Int, 1)
    }

    func testResponseObjectIncompleteCarriesReasonAndPreservesRequestFields() {
        let body = ResponsesOutput.makeResponseObject(
            responseId: "resp-2",
            created: 456,
            json: [
                "parallel_tool_calls": false,
                "previous_response_id": "resp-1",
                "store": false,
                "temperature": 0.2,
                "top_p": 0.9,
                "user": "user-1",
                "metadata": ["k": "v"],
                "tool_choice": "none",
                "truncation": "auto",
            ],
            output: [],
            completion: .capped,
            model: "m")

        XCTAssertEqual(body["status"] as? String, "incomplete")
        let incomplete = body["incomplete_details"] as? [String: Any]
        XCTAssertEqual(incomplete?["reason"] as? String, "max_output_tokens")
        XCTAssertEqual(body["parallel_tool_calls"] as? Bool, false)
        XCTAssertEqual(body["previous_response_id"] as? String, "resp-1")
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual(body["temperature"] as? Double, 0.2)
        XCTAssertEqual(body["top_p"] as? Double, 0.9)
        XCTAssertEqual(body["user"] as? String, "user-1")
        XCTAssertEqual(body["metadata"] as? [String: String], ["k": "v"])
        XCTAssertEqual(body["tool_choice"] as? String, "none")
        XCTAssertEqual(body["truncation"] as? String, "auto")
    }

    func testExtractAssistantTextJoinsTextBlocksAndSkipsOtherItems() {
        let items: [[String: Any]] = [
            [
                "type": "message",
                "content": [
                    ["type": "output_text", "text": "a"],
                    ["type": "output_text", "text": "b"],
                ],
            ],
            ["type": "function_call", "name": "lookup"],
            ["type": "message"],
        ]
        XCTAssertEqual(ResponsesOutput.extractAssistantText(from: items), "ab")
    }
}
