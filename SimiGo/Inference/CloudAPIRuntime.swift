import Foundation
import Synchronization
import SimiGoRuntimeContract

/// 供应商 `/models` 清单里的一条：id 是它自己的叫法，其余事实是它自己报的。
/// 没报就留空——缺上下文长度不等于 128k，只等于「不知道」。
nonisolated struct ProbedCloudModel: Sendable, Equatable {
    let id: String
    var displayName: String?
    var contextWindow: Int?
}

/// OpenAI-compatible streaming client used by CloudAPIRuntime. It deliberately
/// performs one upstream request per SimiGo generation: retries are left to the
/// Agent because a lost response may still have incurred provider-side work.
nonisolated final class OpenAICompatibleClient: @unchecked Sendable {
    private struct ToolDraft {
        var id = ""
        var name = ""
        var arguments = ""
    }

    enum Failure: LocalizedError, Sendable {
        case nonHTTPResponse
        case upstreamStatus(Int)
        case providerStreamError

        var errorDescription: String? {
            switch self {
            case .nonHTTPResponse:
                return "Cloud API returned a non-HTTP response"
            case .upstreamStatus(let status):
                return "Cloud API returned HTTP \(status)"
            case .providerStreamError:
                return "Cloud API reported an error inside the event stream"
            }
        }
    }

    private let profile: CloudAPIProfile
    private let apiKey: String
    private let endpoint: URL
    private let session: URLSession
    private let tasks = Mutex<[String: Task<GenerationResult, Error>]>([:])

    var activeRequestCount: Int { tasks.withLock { $0.count } }

    init(profile: CloudAPIProfile, apiKey: String, session: URLSession? = nil) throws {
        try profile.validate()
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw CloudAPIProfileError.missingRequiredField
        }
        self.profile = profile
        self.apiKey = trimmedKey
        endpoint = try profile.chatCompletionsURL()

        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieStorage = nil
            configuration.urlCache = nil
            configuration.httpShouldSetCookies = false
            configuration.timeoutIntervalForRequest = 3600
            configuration.timeoutIntervalForResource = 24 * 60 * 60
            self.session = URLSession(configuration: configuration)
        }
    }

    func generate(
        requestId: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        onChunk: @escaping @Sendable (String) -> Void,
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void,
        onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> GenerationResult {
        let task = Task<GenerationResult, Error> {
            try await self.stream(
                messages: messages,
                tools: tools,
                config: config,
                onChunk: onChunk,
                onToolCall: onToolCall,
                onReasoning: onReasoning)
        }
        tasks.withLock { $0[requestId] = task }
        defer { tasks.withLock { $0[requestId] = nil } }

        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        }
    }

    func cancel(requestId: String) {
        let task = tasks.withLock { $0.removeValue(forKey: requestId) }
        task?.cancel()
    }

    func cancelAll() {
        let running = tasks.withLock { state -> [Task<GenerationResult, Error>] in
            let values = Array(state.values)
            state.removeAll()
            return values
        }
        running.forEach { $0.cancel() }
    }

    static func makeRequest(
        profile: CloudAPIProfile,
        apiKey: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig
    ) throws -> URLRequest {
        try profile.validate()
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw CloudAPIProfileError.missingRequiredField }

        var body: [String: Any] = [
            "model": profile.model,
            "messages": messages.map { $0.toAny() },
            "stream": true,
            "stream_options": ["include_usage": true],
            "temperature": config.temperature,
            "top_p": config.topP,
            "presence_penalty": config.presencePenalty,
        ]
        // 上限只转发客户端真提过的（owner 2026-12-03 拆门）：`config.maxTokens`
        // 是本地推理参数、默认 4096，塞给云端等于替供应商定预算——上游照着它
        // 收尾，客户端就收到 incomplete/`max_output_tokens`。不写这个字段，供
        // 应商按自己的默认走。
        if let requested = config.requestedMaxTokens {
            body["max_tokens"] = requested
        }
        if let effort = config.reasoningEffort {
            body["reasoning_effort"] = effort
        }
        if let tools, !tools.isEmpty {
            body["tools"] = tools.map { $0.toAny() }
        }
        if let choice = config.toolChoice {
            switch choice.mode {
            case .auto, .none, .required:
                body["tool_choice"] = choice.mode.rawValue
            case .function:
                if let name = choice.functionName, !name.isEmpty {
                    body["tool_choice"] = [
                        "type": "function",
                        "function": ["name": name],
                    ]
                }
            }
        }

        var request = URLRequest(url: try profile.chatCompletionsURL())
        request.httpMethod = "POST"
        request.timeoutInterval = 3600
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: body, options: [.sortedKeys])
        return request
    }

    /// 用 SimiGo 自己保存的 Key 问供应商「你有哪些模型」。Agent 永远看不到
    /// 这把 Key，也不需要知道供应商是谁——它只认 `/v1/models` 里出来的 id。
    ///
    /// 远端清单是「供应商说它有什么」，不等于「这个账号能用什么」：ZCode 的
    /// provider 重构就把远端模型发现整个删了，改成 Host 声明、Agent 只消费
    /// 下行配置。SimiGo 这里保留探测，是因为清单本来就该由持有 Key 的一端给，
    /// 但只认供应商自己报的 id 和它自己报的事实，缺的一律留空，不猜。
    static func probeModels(
        profile: CloudAPIProfile, apiKey: String
    ) async throws -> [ProbedCloudModel] {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw CloudAPIProfileError.missingRequiredField }

        var request = URLRequest(url: try profile.modelsURL())
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        let (data, response) = try await URLSession(configuration: configuration)
            .data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw Failure.nonHTTPResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw Failure.upstreamStatus(http.statusCode)
        }
        return parseModels(data)
    }

    /// 供应商的清单按 OpenAI 兼容形状给：`{"data":[{"id":"…"}]}`。也接受
    /// `{"models":[…]}` 和顶层数组，条目可以是字符串或带 id/name 的对象——
    /// 「兼容」在真实供应商那里从来不是严格的一种形状。顺序保留供应商的
    /// 顺序，重复的 id 只留第一次。
    ///
    /// 顺手把几家真实供应商在这条清单里会报的事实读出来（上下文长度尤其
    /// 重要：ZCode 的迁移文档专门写过「只有字符串 id 时 contextWindow 会落到
    /// 128k 兜底值」这个坑）。字段名各家不同，没有就是没有。
    static func parseModels(_ data: Data) -> [ProbedCloudModel] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let entries: [Any]
        if let object = root as? [String: Any] {
            entries = (object["data"] as? [Any])
                ?? (object["models"] as? [Any])
                ?? []
        } else if let array = root as? [Any] {
            entries = array
        } else {
            return []
        }

        var seen = Set<String>()
        var models: [ProbedCloudModel] = []
        for entry in entries {
            let id: String?
            let displayName: String?
            let contextWindow: Int?
            if let text = entry as? String {
                id = text
                displayName = nil
                contextWindow = nil
            } else if let object = entry as? [String: Any] {
                id = (object["id"] as? String) ?? (object["name"] as? String)
                displayName = (object["display_name"] as? String)
                    ?? (object["displayName"] as? String)
                contextWindow = ["context_length", "context_window",
                                 "max_model_len", "max_context_length"]
                    .lazy
                    .compactMap { object[$0] as? Int }
                    .first
            } else {
                id = nil
                displayName = nil
                contextWindow = nil
            }
            guard let trimmedID = id?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmedID.isEmpty,
                  seen.insert(trimmedID).inserted
            else { continue }
            // Keep the reported window: occupancy must be measured against the
            // provider's own number, or a 1M-context model is scored against
            // 200K and reads as 5x over budget.
            ModelContextWindow.record(modelID: trimmedID, contextWindow: contextWindow)
            models.append(ProbedCloudModel(
                id: trimmedID,
                displayName: displayName?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                contextWindow: contextWindow))
        }
        return models
    }

    /// 只要 id 的那一面（面板与测试读它）。事实另外走 `parseModels`。
    static func parseModelIDs(_ data: Data) -> [String] {
        parseModels(data).map(\.id)
    }

    private func stream(
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        onChunk: @escaping @Sendable (String) -> Void,
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void,
        onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> GenerationResult {
        let request = try Self.makeRequest(
            profile: profile, apiKey: apiKey,
            messages: messages, tools: tools, config: config)
        // 出向预算事实：`-` 就是没带（供应商默认）。读日志即可判定这次是
        // 「客户端要的上限」还是「SimiGo 替它定的」——后者不应再出现。
        RuntimeTraceLogger.shared.trace(
            "[CLOUD_REQ] model=\(profile.model)"
                + " max_tokens=\(config.requestedMaxTokens.map(String.init) ?? "-")"
                + " effort=\(config.reasoningEffort ?? "-")")

        let startedAt = Date()
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw Failure.nonHTTPResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            if let effort = config.reasoningEffort {
                HTTPServer.traceResponsesReasoning(
                    requested: effort,
                    applied: "reasoning_effort=\(effort)",
                    disposition: .failed,
                    route: profile.model)
            }
            throw Failure.upstreamStatus(http.statusCode)
        }

        var lineBuffer = Data()
        var text = ""
        var finishReason: String?
        var usage: (prompt: Int, generation: Int, cached: Int?)?
        var drafts: [Int: ToolDraft] = [:]
        var firstTokenAt: Date?
        var streamFinished = false

        func consumeLine(_ data: Data) throws {
            let line = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("data:") else { return }
            let payload = line.dropFirst("data:".count)
                .trimmingCharacters(in: .whitespaces)
            if payload.isEmpty { return }
            if payload == "[DONE]" {
                streamFinished = true
                return
            }
            guard let eventData = payload.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: eventData)
                    as? [String: Any]
            else { return }

            if event["error"] != nil { throw Failure.providerStreamError }

            if let rawUsage = event["usage"] as? [String: Any],
               let prompt = (rawUsage["prompt_tokens"] as? NSNumber)?.intValue,
               let generation = (rawUsage["completion_tokens"] as? NSNumber)?.intValue {
                let details = rawUsage["prompt_tokens_details"] as? [String: Any]
                let cached = (details?["cached_tokens"] as? NSNumber)?.intValue
                usage = (prompt, generation, cached)
            }

            guard let choice = (event["choices"] as? [[String: Any]])?.first else {
                return
            }
            if let delta = choice["delta"] as? [String: Any] {
                if let content = delta["content"] as? String, !content.isEmpty {
                    if firstTokenAt == nil { firstTokenAt = Date() }
                    text += content
                    onChunk(content)
                }
                if let reasoning = delta["reasoning_content"] as? String,
                   !reasoning.isEmpty {
                    onReasoning(reasoning)
                }
                if let calls = delta["tool_calls"] as? [[String: Any]] {
                    for call in calls {
                        let index = (call["index"] as? NSNumber)?.intValue ?? 0
                        var draft = drafts[index] ?? ToolDraft()
                        if let id = call["id"] as? String, !id.isEmpty {
                            draft.id = id
                        }
                        if let function = call["function"] as? [String: Any] {
                            if let name = function["name"] as? String, !name.isEmpty {
                                draft.name += name
                            }
                            if let arguments = function["arguments"] as? String {
                                draft.arguments += arguments
                            }
                        }
                        drafts[index] = draft
                    }
                }
            }
            if let reason = choice["finish_reason"] as? String {
                finishReason = reason
            }
        }

        for try await byte in bytes {
            if Task.isCancelled { throw CancellationError() }
            if byte == UInt8(ascii: "\n") {
                try consumeLine(lineBuffer)
                lineBuffer.removeAll(keepingCapacity: true)
                if streamFinished { break }
            } else if byte != UInt8(ascii: "\r") {
                lineBuffer.append(byte)
            }
        }
        if !streamFinished, !lineBuffer.isEmpty { try consumeLine(lineBuffer) }
        if Task.isCancelled { throw CancellationError() }

        for (_, draft) in drafts.sorted(by: { $0.key < $1.key })
        where !draft.name.isEmpty {
            onToolCall(ParsedToolCall(
                id: draft.id.isEmpty ? UUID().uuidString : draft.id,
                name: draft.name,
                arguments: Self.arguments(from: draft.arguments)))
        }

        let finishedAt = Date()
        let delivered = !text.isEmpty || !drafts.isEmpty
        let completion: GenerationCompletion
        switch finishReason {
        case "stop", "tool_calls":
            completion = .complete
        case "length":
            completion = .capped
        default:
            // 供应商自己发了 `[DONE]`：这就是它声明的「本轮结束了」。这时
            // finish_reason 缺一条只是它的省略，不是我们收到了半截流——把它
            // 读成 unconfirmed 会让客户端整轮作废（实测：多轮工具腿之后
            // codex 报 "Incomplete response returned, reason:
            // generation_unconfirmed"，前几腿全白跑）。
            // 真断流（没等到 [DONE]）仍然 unconfirmed：缺信号绝不读成成功。
            if streamFinished, delivered {
                RuntimeTraceLogger.shared.trace(
                    "[CLOUD_STREAM] finish_reason=absent done=1"
                        + " chars=\(text.count) tools=\(drafts.count) → complete")
                completion = .complete
            } else {
                RuntimeTraceLogger.shared.trace(
                    "[CLOUD_STREAM] finish_reason=absent done=\(streamFinished ? 1 : 0)"
                        + " chars=\(text.count) tools=\(drafts.count) → unconfirmed")
                completion = .unconfirmed
            }
        }

        let usageReport: GenerationUsageReport? = usage.map { value in
            let ttft = firstTokenAt.map { $0.timeIntervalSince(startedAt) }
            let decodeSeconds = max(0.001, finishedAt.timeIntervalSince(
                firstTokenAt ?? startedAt))
            return GenerationUsageReport(
                promptTokens: value.prompt,
                generationTokens: value.generation,
                cachedPromptTokens: value.cached,
                cacheEfficiency: value.cached.map { Double($0) / Double(max(1, value.prompt)) },
                ttftSeconds: ttft,
                tokensPerSecond: Double(value.generation) / decodeSeconds)
        }
        return GenerationResult(text: text, usage: usageReport, completion: completion)
    }

    private static func arguments(from raw: String) -> [String: JSONValue] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object.mapValues { JSONValue.any($0) }
    }
}


/// A configured Cloud API generation target. The Agent-facing ID is the
/// provider's model name itself — no `cloud:` prefix (owner 2026-12-02). It
/// still cannot collide with a local model ID, and now by construction rather
/// than by naming: every local ID is a HuggingFace `org/name` path and thus
/// contains `/`, which a provider model name never does (`ModelRouteID`).
/// Requests sent upstream continue to use the provider's exact configured model.
nonisolated final class CloudAPIGenerationProvider: @unchecked Sendable {
    let profile: CloudAPIProfile
    let routeModelID: String
    let providerModelID: String
    private let client: OpenAICompatibleClient

    /// `model` 为空时用 profile 里手工填的那个；探测到的清单里每一条各建一个
    /// provider，路由 id 就是清单里的原名本身。
    init(
        profile: CloudAPIProfile,
        apiKey: String,
        model: String? = nil,
        displayName: String? = nil,
        contextWindow: Int? = nil,
        session: URLSession? = nil
    ) throws {
        let trimmedModel = (model ?? profile.model)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw CloudAPIProfileError.missingRequiredField
        }
        let normalized = CloudAPIProfile(
            id: profile.id,
            name: profile.name,
            baseURL: profile.baseURL,
            model: trimmedModel)
        try normalized.validate()
        self.profile = normalized
        self.routeModelID = trimmedModel
        self.providerModelID = trimmedModel
        self.displayName = displayName
        self.contextWindow = contextWindow
        self.client = try OpenAICompatibleClient(
            profile: normalized, apiKey: apiKey, session: session)
    }

    private let displayName: String?
    private let contextWindow: Int?

    var activeRequestCount: Int { client.activeRequestCount }

    var modelEntry: [String: Any] {
        var simigo: [String: Any] = [
            "runtime": "cloud_api",
            "kv_representation": "unsupported",
            "local_kv_continuation": false,
        ]
        // 供应商报了上下文长度就照实转述；没报就没有这一项——不要让下游
        // 把「不知道」当成一个具体的数（ZCode 那边就吃过 128k 兜底值的亏）。
        if let contextWindow {
            simigo["context_window"] = contextWindow
        }
        return [
            "id": routeModelID,
            "object": "model",
            "created": Int(Date().timeIntervalSince1970),
            "owned_by": "simigo-cloud-api",
            "display_name": displayName ?? "Cloud API · \(profile.name)",
            "provider_model": providerModelID,
            "simigo": simigo,
        ]
    }

    func generate(
        requestId: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        onChunk: @escaping @Sendable (String) -> Void,
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void,
        onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> GenerationResult {
        try await client.generate(
            requestId: requestId,
            messages: messages,
            tools: tools,
            config: config,
            onChunk: onChunk,
            onToolCall: onToolCall,
            onReasoning: onReasoning)
    }

    func cancel(requestId: String) { client.cancel(requestId: requestId) }
    func cancelAll() { client.cancelAll() }
}

/// Thread-safe, replaceable Cloud API route table. Reconfiguring credentials
/// affects new requests immediately; in-flight requests retain the provider
/// instance that accepted them, so their cancellation still reaches the right
/// URLSession task after a profile change.
nonisolated public final class CloudAPIRouteRegistry: @unchecked Sendable {
    private struct State {
        /// 实际生效的声明，按模型名本身索引。声明几条，`/v1/models`
        /// 就多出几条——不同 Agent 可以各选各的。
        var providers: [String: CloudAPIGenerationProvider] = [:]
        var active: [String: CloudAPIGenerationProvider] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    func install(_ provider: CloudAPIGenerationProvider?) {
        install(provider.map { [$0] } ?? [])
    }

    /// 整体替换声明表。在途请求不受影响：它们在自己的 `active` 槽里握着
    /// 接受它们的那份 provider，取消仍然打得到原来的 URLSession 任务。
    func install(_ providers: [CloudAPIGenerationProvider]) {
        var table: [String: CloudAPIGenerationProvider] = [:]
        for provider in providers {
            table[provider.routeModelID] = provider
        }
        state.withLock { $0.providers = table }
    }

    var modelEntries: [[String: Any]] {
        state.withLock { current in
            current.providers.keys.sorted().compactMap {
                current.providers[$0]?.modelEntry
            }
        }
    }

    var modelIDs: [String] {
        state.withLock { $0.providers.keys.sorted() }
    }

    /// 未指定 model 时的落点。列表有顺序就没意义，取字典序第一条，免得
    /// 每次配置变更后默认模型悄悄换人。
    var defaultModelID: String? {
        modelIDs.first
    }

    var activeRequestCount: Int {
        state.withLock { $0.active.count }
    }

    func contains(modelID: String) -> Bool {
        state.withLock { $0.providers[modelID] != nil }
    }

    func generate(
        requestId: String,
        modelID: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        onChunk: @escaping @Sendable (String) -> Void,
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void,
        onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> GenerationResult {
        let provider = state.withLock { current -> CloudAPIGenerationProvider? in
            guard let provider = current.providers[modelID] else { return nil }
            current.active[requestId] = provider
            return provider
        }
        guard let provider else {
            // A local id that is on disk but not serving is a switch, not a
            // missing cloud route. Saying "cloud model is not configured" here
            // sent one operator looking at the wrong settings page.
            if modelID == ModelRouteID.localAlias
                || ModelHubCatalog.plan(for: modelID) != nil {
                switch ModelHubCatalog.localServe(modelID) {
                case .switching(let target):
                    throw ServiceError.backendNotAvailable(
                        "正在装载本地模型 \(target)（一次冷 prefill）；"
                            + "装好后重发这一轮即可，不需要再调 load 接口")
                case .serving(let id):
                    throw ServiceError.backendNotAvailable(
                        "\(id) 已在本机服务；当前监听者不是它的宿主，重发一次由它接手")
                case .nothingOnDisk:
                    break
                }
            }
            throw ServiceError.backendNotAvailable(
                "Cloud API model is not configured or no longer available: \(modelID)")
        }
        defer { state.withLock { $0.active[requestId] = nil } }
        return try await provider.generate(
            requestId: requestId,
            messages: messages,
            tools: tools,
            config: config,
            onChunk: onChunk,
            onToolCall: onToolCall,
            onReasoning: onReasoning)
    }

    /// Cancels only a request that this registry admitted to a Cloud provider.
    /// Local-runtime cancellation callbacks also visit this registry; falling
    /// back to the current provider would let an unrelated local request cancel
    /// a cloud request if their request IDs ever coincide.
    @discardableResult
    func cancel(requestId: String) -> Bool {
        let provider = state.withLock { current in
            current.active.removeValue(forKey: requestId)
        }
        guard let provider else { return false }
        provider.cancel(requestId: requestId)
        return true
    }

    func cancelAll() {
        let providers = state.withLock { current -> [CloudAPIGenerationProvider] in
            let candidates = Array(current.providers.values) + Array(current.active.values)
            current.active.removeAll()
            var seen = Set<ObjectIdentifier>()
            return candidates.filter { seen.insert(ObjectIdentifier($0)).inserted }
        }
        providers.forEach { $0.cancelAll() }
    }
}

/// Remote provider runtime. It owns the product HTTPServer just like the local
/// runtimes, so every caller still passes through SimiGo's identity, IS,
/// Digest-substitution, settlement, and answer-reuse path before generation.
final class CloudAPIRuntime: Runtime, @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var server: HTTPServer?
        var client: OpenAICompatibleClient?
        var running = false
    }

    private let profile: CloudAPIProfile
    private let apiKey: String
    private let state = Mutex(State())

    init(profile: CloudAPIProfile, apiKey: String) {
        self.profile = profile
        self.apiKey = apiKey
    }

    var isRunning: Bool { state.withLock { $0.running } }
    var isGenerating: Bool { state.withLock { $0.client?.activeRequestCount ?? 0 > 0 } }
    var isInProcess: Bool { false }

    func start(_ info: ModelInfo, port: Int) async throws {
        try await start(port: port)
    }

    func start(port: Int) async throws {
        let node = await MainActor.run {
            InferenceNodeConfiguration.shared.snapshot()
        }
        let client = try OpenAICompatibleClient(profile: profile, apiKey: apiKey)
        let server = await MainActor.run {
            HTTPServer(
                port: port,
                modelId: profile.model,
                bindHost: node.bindHost,
                bonjourEnabled: node.bonjourEnabled,
                // Owner 2026-11-28 (L31): digest compaction defaults ON for the
                // Cloud API backend. Arm B is a rendering-layer prompt
                // compression, independent of KV cache — fewer prompt tokens
                // directly mean lower provider cost and shorter prefill, so
                // "no local KV to inspect" is not a reason to keep it off.
                digestCompactionDefaultKeep: 2,
                generateHandler: { requestId, _, _, _, messages, tools, config,
                    onChunk, onToolCall, onReasoning in
                    try await client.generate(
                        requestId: requestId,
                        messages: messages,
                        tools: tools,
                        config: config,
                        onChunk: onChunk,
                        onToolCall: onToolCall,
                        onReasoning: onReasoning)
                },
                forkBranchHandler: { _, _, _, _ in
                    throw RuntError.generationFailed(
                        "Cloud API backend does not expose local KV branch snapshots")
                },
                deleteBranchHandler: { _, _, _, _ in
                    throw RuntError.generationFailed(
                        "Cloud API backend does not expose local KV branch snapshots")
                },
                listBranchesHandler: { _, _ in (live: [], checkpoints: []) },
                checkHealthHandler: { [weak self] in
                    await self?.checkHealth() ?? false
                },
                cancelGenerationHandler: { requestId in
                    client.cancel(requestId: requestId)
                },
                baseConfigProvider: { ModelConfig() },
                // A provider-managed KV cache is not a representation that
                // SimiGo can export, inspect, or restore as a local branch.
                kvRepresentationAvailable: .unsupported
            )
        }

        try LOCALBHostRuntime.applyDefault(
            to: server,
            bindHost: node.bindHost,
            hostDirectory: nil,
            plaintextCompatibilityPort: node.localCompatibilityPort)
        do {
            try await server.startAndWaitUntilReady()
        } catch {
            client.cancelAll()
            await MainActor.run { server.stop() }
            throw error
        }
        state.withLock {
            $0.server = server
            $0.client = client
            $0.running = true
        }
    }

    func stop() async {
        let (server, client) = state.withLock { current -> (HTTPServer?, OpenAICompatibleClient?) in
            let snapshot = (current.server, current.client)
            current.server = nil
            current.client = nil
            current.running = false
            return snapshot
        }
        client?.cancelAll()
        if let server {
            await MainActor.run { server.stop() }
        }
    }

    /// This is a local runtime-liveness check only. It intentionally does not
    /// issue provider probes, which could consume quota or create hidden calls.
    func checkHealth() async -> Bool { isRunning }
}
