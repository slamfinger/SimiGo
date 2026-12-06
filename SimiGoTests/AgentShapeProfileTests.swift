import Foundation
import XCTest
import SimiGoRuntimeContract

@testable import SimiGo

/// The Agent shape table: a client's request shape is data in
/// `agent_context_profiles.json`, and the two places that used to hold a client's
/// literals (non-question openers, the forwarded `model` field) read it.
final class AgentShapeProfileTests: XCTestCase {
    private func write(_ json: String) throws -> String {
        let path = NSTemporaryDirectory() + "agent-shapes-\(UUID().uuidString).json"
        try json.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    /// A file entry layers over the built-in shape of the same Agent: an entry
    /// that only declares new openers must not lose the measured defaults.
    func testFileEntryKeepsBuiltInKeysItDoesNotDeclare() throws {
        let path = try write("""
        {"version": 1, "profiles": [
          {"agent": "codex", "non_question_prefixes": ["Reading the plan:"]}
        ]}
        """)
        let table = AgentShapeTable(path: path)
        let codex = try XCTUnwrap(table.profiles().first { $0.agent == "codex" })
        XCTAssertEqual(codex.envPrefixes, ["<environment_context>"])
        XCTAssertEqual(codex.nonQuestionPrefixes, ["Reading the plan:"])
        XCTAssertEqual(
            codex.compactionRequestPrefixes,
            ["You are performing a CONTEXT CHECKPOINT COMPACTION"])
        XCTAssertTrue(table.opensCompactionRequest(
            "You are performing a CONTEXT CHECKPOINT COMPACTION. Please generate..."))
    }

    /// The measured `anchors` block is where the qoder entry keeps its openers;
    /// either spelling reaches the same field.
    func testAnchorsBlockSetsNonQuestionOpeners() throws {
        let path = try write("""
        {"version": 1, "profiles": [
          {"agent": "qoder", "env_prefixes": ["<system-reminder>"],
           "anchors": {"non_question_prefixes": ["Summary ahead:"]}}
        ]}
        """)
        let table = AgentShapeTable(path: path)
        XCTAssertTrue(table.isNonQuestion("Summary ahead: earlier work"))
        XCTAssertFalse(table.isNonQuestion("继续"))
    }

    /// A client that appends its own compaction summary behind the in-flight
    /// question: the demand is the question, not the tail.
    func testGenuineUserTextSkipsSummaryBehindTheQuestion() {
        let messages: [JSONValue] = [
            .object(["role": .string("user"), "content": .string("读 is 的 brief")]),
            .object(["role": .string("user"), "content": .string(
                "Another language model started to solve this problem and produced a "
                + "summary of its thinking process. Here is the summary: ...")]),
        ]
        XCTAssertEqual(HTTPServer.lastGenuineUserText(messages), "读 is 的 brief")
        XCTAssertEqual(
            HTTPServer.lastUserText(messages)?.hasPrefix("Another language model"), true,
            "the raw tail is still the summary; only the demand moves")
    }

    /// The route is a SimiGo name, the upstream knows only its own: the forwarded
    /// body must carry the provider's model, or a `cloud:`-prefixed route asks the
    /// provider for a model it never published.
    func testPassthroughBodyCarriesTheProviderModel() throws {
        let profile = CloudAPIProfile(
            name: "bailian",
            baseURL: "https://token-plan.cn-beijing.maas.aliyuncs.com/compatible-mode/v1",
            model: "deepseek-v4.1-flash-1017",
            wire: .responses)
        let request = try HTTPServer.passthroughRequest(
            json: ["model": "cloud:deepseek-v4.1-flash-1017", "input": "hi"],
            profile: profile, apiKey: "key")
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["model"] as? String, "deepseek-v4.1-flash-1017")
        XCTAssertEqual(object["input"] as? String, "hi", "every other field is the client's")
    }
}
