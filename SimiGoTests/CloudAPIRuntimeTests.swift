import Foundation
import XCTest

@testable import SimiGo

final class CloudAPIRuntimeTests: XCTestCase {
    /// 云端路由 id 就是供应商的模型名本身（owner 2026-12-02 去掉 `cloud:` 前缀）。
    /// 不与本地 id 撞车靠的是形状：本地一律是 HF 的 `org/name`，必带 `/`。
    func testCloudRouteRegistryPublishesAndRemovesBareModelName() throws {
        let profile = CloudAPIProfile(
            name: "OpenAI-compatible",
            baseURL: "https://api.example.com/v1",
            model: "reasoning-model")
        let provider = try CloudAPIGenerationProvider(profile: profile, apiKey: "test-key")
        let routes = CloudAPIRouteRegistry()

        XCTAssertTrue(routes.modelEntries.isEmpty)
        XCTAssertFalse(routes.contains(modelID: "reasoning-model"))

        routes.install(provider)
        XCTAssertEqual(routes.modelIDs, ["reasoning-model"])
        XCTAssertEqual(routes.defaultModelID, "reasoning-model")
        XCTAssertTrue(routes.contains(modelID: "reasoning-model"))
        let entry = try XCTUnwrap(routes.modelEntries.first)
        XCTAssertEqual(entry["id"] as? String, "reasoning-model")
        let simigo = try XCTUnwrap(entry["simigo"] as? [String: Any])
        XCTAssertEqual(simigo["runtime"] as? String, "cloud_api")
        XCTAssertEqual(simigo["kv_representation"] as? String, "unsupported")
        XCTAssertEqual(simigo["local_kv_continuation"] as? Bool, false)

        routes.install(nil)
        XCTAssertTrue(routes.modelEntries.isEmpty)
        XCTAssertFalse(routes.contains(modelID: "reasoning-model"))
    }

    func testCloudCancellationDoesNotFallThroughForLocalRequestIDs() throws {
        let profile = CloudAPIProfile(
            name: "OpenAI-compatible",
            baseURL: "https://api.example.com/v1",
            model: "reasoning-model")
        let provider = try CloudAPIGenerationProvider(profile: profile, apiKey: "test-key")
        let routes = CloudAPIRouteRegistry()
        routes.install(provider)

        XCTAssertFalse(routes.cancel(requestId: "local-runtime-request"))
        XCTAssertEqual(routes.activeRequestCount, 0)
        XCTAssertEqual(provider.activeRequestCount, 0)
    }

    func testProfileAppendsChatCompletionsToConfiguredPrefix() throws {
        let profile = CloudAPIProfile(
            name: "OpenAI-compatible",
            baseURL: "https://api.example.com/provider/v1/",
            model: "reasoning-model")

        XCTAssertEqual(
            try profile.chatCompletionsURL().absoluteString,
            "https://api.example.com/provider/v1/chat/completions")
        XCTAssertNoThrow(try profile.validate())
    }

    func testProfileRejectsInsecureRemoteHTTPButAllowsLoopbackDevelopmentEndpoint() throws {
        let remote = CloudAPIProfile(
            baseURL: "http://api.example.com/v1",
            model: "test-model")
        XCTAssertThrowsError(try remote.chatCompletionsURL()) { error in
            XCTAssertEqual(error as? CloudAPIProfileError, .insecureBaseURL)
        }

        let local = CloudAPIProfile(
            baseURL: "http://127.0.0.1:8080/v1",
            model: "test-model")
        XCTAssertEqual(
            try local.chatCompletionsURL().absoluteString,
            "http://127.0.0.1:8080/v1/chat/completions")
    }

    func testRequestUsesConfiguredProviderModelAndBearerCredential() throws {
        let profile = CloudAPIProfile(
            name: "Test provider",
            baseURL: "https://api.example.com/v1",
            model: "provider-model")
        var config = ModelConfig()
        config.temperature = 0.25
        config.topP = 0.8
        // 客户端真写了上限才转发（owner 2026-12-03 拆门）：requestedMaxTokens
        // 是「请求里给过」的证据，maxTokens 只是本地推理参数。
        config.maxTokens = 321
        config.requestedMaxTokens = 321
        config.toolChoice = ToolChoiceSelection(mode: .required)

        let messages = [
            JSONValue.any(["role": "system", "content": "stable instruction"]),
            JSONValue.any(["role": "user", "content": "current request"]),
        ]
        let tools = [
            JSONValue.any([
                "type": "function",
                "function": [
                    "name": "lookup",
                    "description": "Look up a record",
                    "parameters": ["type": "object", "properties": [String: Any]()],
                ],
            ]),
        ]

        let request = try OpenAICompatibleClient.makeRequest(
            profile: profile,
            apiKey: "sk-test-cloud-key",
            messages: messages,
            tools: tools,
            config: config)

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(
            request.url?.absoluteString,
            "https://api.example.com/v1/chat/completions")
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"),
            "Bearer sk-test-cloud-key")
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Accept"),
            "text/event-stream")

        let bodyData = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "provider-model")
        XCTAssertEqual(body["stream"] as? Bool, true)
        // ModelConfig carries Float; compare through Double so the assertion
        // tests the configured value itself instead of Float's decimal rounding.
        XCTAssertEqual(body["temperature"] as? Double, Double(config.temperature))
        XCTAssertEqual(body["top_p"] as? Double, Double(config.topP))
        XCTAssertEqual(body["max_tokens"] as? Int, 321)
        XCTAssertEqual(body["tool_choice"] as? String, "required")
        XCTAssertNil(body["reasoning_effort"])
        XCTAssertNotNil(body["messages"] as? [[String: Any]])
        XCTAssertNotNil(body["tools"] as? [[String: Any]])

        // Local-engine-only sampler and KV settings must never leak upstream.
        XCTAssertNil(body["top_k"])
        XCTAssertNil(body["min_p"])
        XCTAssertNil(body["repeat_penalty"])
        XCTAssertNil(body["kv_cache"])
    }

    /// 本地默认上限不许冒充云端预算（owner 2026-12-03 拆门）。
    ///
    /// `config.maxTokens` 的 4096 是「本地推理参数」（设置页就把它归在
    /// MLX/LLaMA.cpp 分组）；以前它被无条件塞进云端 body，上游照着 4096 收尾，
    /// 客户端收到 `incomplete / max_output_tokens`。请求没写上限就不该发这个
    /// 字段，供应商按自己的默认走。
    func testRequestOmitsMaxTokensWhenClientDidNotAsk() throws {
        let profile = CloudAPIProfile(
            baseURL: "https://api.example.com/v1",
            model: "provider-model")
        var config = ModelConfig()          // maxTokens = 默认 4096
        XCTAssertNil(config.requestedMaxTokens)
        let messages = [JSONValue.any(["role": "user", "content": "hello"])]

        let request = try OpenAICompatibleClient.makeRequest(
            profile: profile,
            apiKey: "sk-test-cloud-key",
            messages: messages,
            tools: nil,
            config: config)
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody))
                as? [String: Any])

        XCTAssertNil(
            body["max_tokens"],
            "客户端没给上限时不得转发本地默认值：\(body["max_tokens"] ?? "nil")")
    }

    func testRequestForwardsReasoningEffortDeterministically() throws {
        let profile = CloudAPIProfile(
            baseURL: "https://api.example.com/v1",
            model: "reasoning-model")
        var config = ModelConfig()
        config.reasoningEffort = "high"
        let messages = [JSONValue.any(["role": "user", "content": "hello"])]

        func makeRequest() throws -> URLRequest {
            try OpenAICompatibleClient.makeRequest(
                profile: profile,
                apiKey: "test-key",
                messages: messages,
                tools: nil,
                config: config)
        }

        let first = try makeRequest()
        let second = try makeRequest()
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(first.httpBody)) as? [String: Any])
        XCTAssertEqual(body["reasoning_effort"] as? String, "high")
        XCTAssertEqual(first.httpBody, second.httpBody)
    }

    /// 模型名不再是这条声明的必填项：清单由 SimiGo 拿 Key 探测。空模型只在
    /// 「探测不可用且没兜底」时才真的建不出路由（见 CloudAPIModelProbeTests）。
    func testProfileWithoutModelNameIsValidButBuildsNoRoute() throws {
        let profile = CloudAPIProfile(model: "  ")
        XCTAssertNoThrow(try profile.validate())
        XCTAssertThrowsError(
            try CloudAPIGenerationProvider(profile: profile, apiKey: "test-key")
        ) { error in
            XCTAssertEqual(error as? CloudAPIProfileError, .missingRequiredField)
        }
    }


    func testCloudProviderReceivesCanonicalIRMessageAndToolShape() throws {
        let messages: [JSONValue] = [
            .object(["role": .string("user"), "content": .string("Search the brief")]),
            .object([
                "role": .string("assistant"),
                "content": .null,
                "tool_calls": .array([
                    .object([
                        "id": .string("call-brief"),
                        "type": .string("function"),
                        "function": .object([
                            "name": .string("simigo_is_search"),
                            "arguments": .string(#"{"query":"brief","include_brief":true}"#),
                        ]),
                    ])
                ]),
            ]),
        ]
        let tools: [JSONValue] = [
            .object([
                "type": .string("function"),
                "function": .object([
                    "name": .string("simigo_is_search"),
                    "description": .string("Search IS"),
                    "parameters": .object(["type": .string("object")]),
                    "strict": .bool(true),
                ]),
            ])
        ]
        let ir = try XCTUnwrap(IngressNormalization.chat(messages: messages, tools: tools))
        let profile = CloudAPIProfile(
            baseURL: "https://api.example.com/v1",
            model: "cloud-reasoner")
        let request = try OpenAICompatibleClient.makeRequest(
            profile: profile,
            apiKey: "test-key",
            messages: ir.conversation.renderChatMessages(),
            tools: ir.conversation.renderChatTools(),
            config: ModelConfig())
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let outgoingMessages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(outgoingMessages.count, 2)
        XCTAssertNotNil(outgoingMessages[1]["tool_calls"] as? [[String: Any]])
        let outgoingTools = try XCTUnwrap(body["tools"] as? [[String: Any]])
        let function = try XCTUnwrap(outgoingTools.first?["function"] as? [String: Any])
        XCTAssertEqual(function["name"] as? String, "simigo_is_search")
        XCTAssertEqual(function["strict"] as? Bool, true)
    }

    /// 供应商发了 `[DONE]` 却没在最后一块里带 finish_reason：它已经声明
    /// 「本轮结束」，那只是省略，不是我们收到半截流。读成 unconfirmed 会
    /// 让客户端整轮作废（实测 codex：多轮工具腿后报
    /// "Incomplete response returned, reason: generation_unconfirmed"）。
    func testStreamEndingWithDoneButNoFinishReasonIsComplete() async throws {
        StubSSEURLProtocol.body = Data("""
        data: {"choices":[{"delta":{"content":"你好"},"finish_reason":null}]}

        data: {"choices":[{"delta":{"content":"。"},"finish_reason":null}]}

        data: [DONE]

        """.utf8)
        let provider = try StubSSEURLProtocol.makeProvider()
        let result = try await provider.generate(
            requestId: "done-no-reason",
            messages: [.object(["role": .string("user"), "content": .string("hi")])],
            tools: nil,
            config: ModelConfig(),
            onChunk: { _ in },
            onToolCall: { _ in },
            onReasoning: { _ in })
        XCTAssertEqual(result.text, "你好。")
        XCTAssertEqual(result.completion, .complete)
    }

    /// 没有 `[DONE]`、也没有 finish_reason：缺信号，不能读成成功。
    func testStreamCutWithoutDoneStaysUnconfirmed() async throws {
        StubSSEURLProtocol.body = Data("""
        data: {"choices":[{"delta":{"content":"半句"},"finish_reason":null}]}

        """.utf8)
        let provider = try StubSSEURLProtocol.makeProvider()
        let result = try await provider.generate(
            requestId: "cut",
            messages: [.object(["role": .string("user"), "content": .string("hi")])],
            tools: nil,
            config: ModelConfig(),
            onChunk: { _ in },
            onToolCall: { _ in },
            onReasoning: { _ in })
        XCTAssertEqual(result.completion, .unconfirmed)
    }

}

/// 只回一段 SSE 的 stub：把「供应商怎么结束这一轮」变成可控输入。
private final class StubSSEURLProtocol: URLProtocol {
    nonisolated(unsafe) static var body = Data()

    static func makeProvider() throws -> CloudAPIGenerationProvider {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubSSEURLProtocol.self]
        let profile = CloudAPIProfile(
            baseURL: "https://api.example.com/v1",
            model: "deepseek-v4.1-flash-1017")
        return try CloudAPIGenerationProvider(
            profile: profile, apiKey: "test-key",
            session: URLSession(configuration: configuration))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
