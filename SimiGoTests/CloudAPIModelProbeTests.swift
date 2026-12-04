import Foundation
import XCTest

@testable import SimiGo

/// Key 只在 SimiGo 里；供应商有哪些模型由 SimiGo 问。这里管的是「问回来的
/// 那张清单怎么读」，以及「一条声明读出多条模型时，路由表是不是真的多了几条」。
final class CloudAPIModelProbeTests: XCTestCase {
    func testParsesOpenAICompatibleModelList() {
        let data = Data("""
            {"object":"list","data":[
              {"id":"deepseek-chat","object":"model"},
              {"id":"deepseek-reasoner","object":"model"}
            ]}
            """.utf8)

        XCTAssertEqual(
            OpenAICompatibleClient.parseModelIDs(data),
            ["deepseek-chat", "deepseek-reasoner"])
    }

    func testParsesTolerantShapesAndKeepsFirstOccurrenceOrder() {
        let modelsKey = Data("""
            {"models":["a",{"name":"b"},"a","  c  "]} 
            """.utf8)
        XCTAssertEqual(
            OpenAICompatibleClient.parseModelIDs(modelsKey), ["a", "b", "c"])

        let bareArray = Data(#"[{"id":"only"}]"#.utf8)
        XCTAssertEqual(OpenAICompatibleClient.parseModelIDs(bareArray), ["only"])
    }

    func testUnreadableListIsEmptyNotFabricated() {
        XCTAssertEqual(OpenAICompatibleClient.parseModelIDs(Data("not json".utf8)), [])
        XCTAssertEqual(OpenAICompatibleClient.parseModelIDs(Data("{}".utf8)), [])
        XCTAssertEqual(OpenAICompatibleClient.parseModelIDs(Data(#"{"data":[]}"#.utf8)), [])
        XCTAssertEqual(OpenAICompatibleClient.parseModelIDs(Data("null".utf8)), [])
    }

    /// 上下文长度只转述供应商报的值；没报就是 nil，不是 128k 兜底。
    func testParsesReportedModelFactsAndLeavesMissingOnesEmpty() {
        let data = Data("""
            {"data":[
              {"id":"a","display_name":"Model A","context_length":1000000},
              {"id":"b","max_model_len":32768},
              {"id":"c"}
            ]}
            """.utf8)

        XCTAssertEqual(OpenAICompatibleClient.parseModels(data), [
            ProbedCloudModel(id: "a", displayName: "Model A", contextWindow: 1_000_000),
            ProbedCloudModel(id: "b", displayName: nil, contextWindow: 32_768),
            ProbedCloudModel(id: "c", displayName: nil, contextWindow: nil),
        ])
    }

    /// A reported window must win over the 200K declaration, otherwise
    /// occupancy is scored against the wrong number. Unreported cloud models
    /// keep the declaration; local models get nothing we did not observe.
    func testReportedWindowOverridesDeclaredValue() {
        let data = Data(#"{"data":[{"id":"window-probe-model","context_window":1048576}]}"#.utf8)
        _ = OpenAICompatibleClient.parseModels(data)

        XCTAssertEqual(ModelContextWindow.tokens(for: "window-probe-model"), 1_048_576)
        XCTAssertEqual(
            ModelContextWindow.tokens(for: "window-probe-unreported"),
            ModelContextWindow.cloudDeclared)
        XCTAssertNil(ModelContextWindow.tokens(for: "mlx-community/window-probe-local"))
    }

    /// Same id, different reports: the lookup cannot tell which profile spoke,
    /// so the smaller window wins and the reading can only overstate occupancy.
    func testSmallestReportedWindowWinsForTheSameID() {
        _ = OpenAICompatibleClient.parseModels(
            Data(#"{"data":[{"id":"window-probe-collide","context_window":500000}]}"#.utf8))
        XCTAssertEqual(ModelContextWindow.tokens(for: "window-probe-collide"), 500_000)

        _ = OpenAICompatibleClient.parseModels(
            Data(#"{"data":[{"id":"window-probe-collide","context_window":1000000}]}"#.utf8))
        XCTAssertEqual(ModelContextWindow.tokens(for: "window-probe-collide"), 500_000)
    }

    func testModelEntryCarriesContextWindowOnlyWhenTheProviderReportedIt() throws {
        let profile = CloudAPIProfile(
            name: "Provider A",
            baseURL: "https://api.example.com/v1",
            model: "")
        let known = try CloudAPIGenerationProvider(
            profile: profile, apiKey: "test-key",
            model: "model-a", contextWindow: 1_000_000)
        let unknown = try CloudAPIGenerationProvider(
            profile: profile, apiKey: "test-key", model: "model-b")

        let knownSimigo = try XCTUnwrap(known.modelEntry["simigo"] as? [String: Any])
        XCTAssertEqual(knownSimigo["context_window"] as? Int, 1_000_000)
        let unknownSimigo = try XCTUnwrap(unknown.modelEntry["simigo"] as? [String: Any])
        XCTAssertNil(unknownSimigo["context_window"])
    }

    func testProfileModelListURLSitsNextToChatCompletions() throws {
        let profile = CloudAPIProfile(
            name: "OpenAI-compatible",
            baseURL: "https://api.example.com/provider/v1/",
            model: "")
        XCTAssertEqual(
            try profile.modelsURL().absoluteString,
            "https://api.example.com/provider/v1/models")
        XCTAssertNoThrow(try profile.validate())
    }

    /// 一条声明探测出两个模型，`/v1/models` 就该多出两条，且不挤掉另一条声明。
    func testOneDeclarationWithSeveralProbedModelsPublishesEachAsItsOwnRoute() throws {
        let profile = CloudAPIProfile(
            name: "Provider A",
            baseURL: "https://api.example.com/v1",
            model: "")
        let other = CloudAPIProfile(
            name: "Provider B",
            baseURL: "https://api.other.example.com/v1",
            model: "fallback-model")
        let routes = CloudAPIRouteRegistry()

        routes.install([
            try CloudAPIGenerationProvider(
                profile: profile, apiKey: "test-key", model: "model-b"),
            try CloudAPIGenerationProvider(
                profile: profile, apiKey: "test-key", model: "model-a"),
            try CloudAPIGenerationProvider(profile: other, apiKey: "test-key"),
        ])

        XCTAssertEqual(routes.modelIDs, [
            "fallback-model", "model-a", "model-b",
        ])
        XCTAssertEqual(routes.modelEntries.count, 3)
        XCTAssertEqual(routes.defaultModelID, "fallback-model")
        XCTAssertTrue(routes.contains(modelID: "model-a"))
        XCTAssertTrue(routes.contains(modelID: "model-b"))
    }

    /// 探测成功时不能因为 profile 里没填模型就起不来；`model` 只是兜底。
    func testProbedModelBuildsProviderEvenWithEmptyProfileModel() throws {
        let profile = CloudAPIProfile(
            name: "Provider A",
            baseURL: "https://api.example.com/v1",
            model: "")
        let provider = try CloudAPIGenerationProvider(
            profile: profile, apiKey: "test-key", model: "probed-model")
        XCTAssertEqual(provider.routeModelID, "probed-model")
        XCTAssertEqual(provider.providerModelID, "probed-model")

        XCTAssertThrowsError(
            try CloudAPIGenerationProvider(profile: profile, apiKey: "test-key"))
    }
}
