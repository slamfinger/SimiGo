import Foundation
import Synchronization
import SimiGoRuntimeContract

/// One entry in the provider's `/models` list: `id` is the provider's own name,
/// and every other fact is only what the provider itself reports.
/// Absent means empty: a missing context length is not 128k, it is "unknown".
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
        // Forward a token limit only when the client set one: `config.maxTokens`
        // is a local inference parameter (default 4096), so sending it to a cloud
        // provider would set that provider's budget and truncate the reply to
        // incomplete/`max_output_tokens`. Omit the field; the provider defaults.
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

    /// Asks the provider which models it has, using the Key SimiGo itself holds.
    /// The Agent never sees that Key or the provider; it only knows `/v1/models` ids.
    ///
    /// The remote list is what the provider says it has, not what this account
    /// can use. Probing stays here because the list belongs to the side holding
    /// the Key, but only provider-reported ids and provider-reported facts are
    /// accepted: anything missing stays empty rather than being guessed.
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

    /// Providers emit the list in an OpenAI-compatible shape:
    /// `{"data":[{"id":"…"}]}`. `{"models":[…]}` and a top-level array are also
    /// accepted, and an entry may be a string or an object with id/name —
    /// "compatible" is never one strict shape across real providers. Provider
    /// order is preserved and duplicate ids keep only their first occurrence.
    ///
    /// Also reads the facts real providers report in this same list. Context
    /// length matters most: a string-only id must not fall back to a 128k
    /// default. Field names differ per provider; absent means absent.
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

    /// The ids-only view the panel and tests read; facts go through `parseModels`.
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
        // Outbound budget fact: `-` means none sent (provider default). The log
        // alone shows whether the limit was the client's; SimiGo must not set it.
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
            // The provider sent `[DONE]` itself: that is its own declaration that
            // the turn is over. A missing finish_reason here is its omission, not a
            // truncated stream — reading it as unconfirmed voids the client's whole
            // turn and discards every tool leg already spent on it.
            // No `[DONE]` means truncation, still unconfirmed: silence is not success.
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
/// provider's model name itself — no `cloud:` prefix. It cannot collide with
/// a local model ID by construction: every local ID is a HuggingFace
/// `org/name` path and thus contains `/`, which a provider model name never
/// does (`ModelRouteID`). Requests sent upstream use the provider's exact
/// configured model.
nonisolated final class CloudAPIGenerationProvider: @unchecked Sendable {
    let profile: CloudAPIProfile
    let routeModelID: String
    let providerModelID: String
    private let client: OpenAICompatibleClient

    /// An empty `model` uses the one filled in by hand in the profile; every entry
    /// in the probed list becomes its own provider, routed by its original id.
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
            model: trimmedModel,
            wire: profile.wire)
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
        // Pass the context length through only when the provider reports it;
        // otherwise omit it so downstream never reads "unknown" as a number.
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

/// One upstream SimiGo can forward to verbatim: the declared wire plus the key to
/// present on it. Produced by a table lookup, never by probing the provider.
nonisolated public struct PassthroughRoute: Sendable {
    public let profile: CloudAPIProfile
    public let apiKey: String

    public init(profile: CloudAPIProfile, apiKey: String) {
        self.profile = profile
        self.apiKey = apiKey
    }
}

/// Thread-safe, replaceable Cloud API route table. Reconfiguring credentials
/// affects new requests immediately; in-flight requests retain the provider
/// instance that accepted them, so their cancellation still reaches the right
/// URLSession task after a profile change.
nonisolated public final class CloudAPIRouteRegistry: @unchecked Sendable {
    private struct State {
        /// The declarations actually in effect, keyed by model name itself. Each
        /// declaration adds one more entry to `/v1/models`, so Agents can pick.
        var providers: [String: CloudAPIGenerationProvider] = [:]
        var active: [String: CloudAPIGenerationProvider] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    func install(_ provider: CloudAPIGenerationProvider?) {
        install(provider.map { [$0] } ?? [])
    }

    /// Replaces the whole declaration table. In-flight requests keep the provider
    /// they were accepted by in their `active` slot, so cancel still reaches it.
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

    /// Fallback when no model is specified: the lexicographically first name, so
    /// the default model never silently changes when the list is reordered.
    var defaultModelID: String? {
        modelIDs.first
    }

    var activeRequestCount: Int {
        state.withLock { $0.active.count }
    }

    func contains(modelID: String) -> Bool {
        state.withLock { $0.providers[modelID] != nil }
    }

    /// A same-wire upstream: the provider declared a protocol SimiGo can forward
    /// verbatim instead of decoding to Chat Completions and re-encoding. Nil for
    /// `chat`, which stays on the translating path.
    func passthroughRoute(modelID: String) -> PassthroughRoute? {
        let profile = state.withLock { current -> CloudAPIProfile? in
            guard let provider = current.providers[modelID],
                  provider.profile.wire != .chat
            else { return nil }
            return provider.profile
        }
        guard let profile else { return nil }
        guard let key = try? CloudAPIKeychainStore.shared.read(
            credentialID: profile.credentialID)
        else { return nil }
        return PassthroughRoute(profile: profile, apiKey: key)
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
                // Digest compaction defaults ON for the Cloud API backend:
                // it is rendering-layer prompt compression, independent of KV
                // cache. Fewer prompt tokens directly mean lower provider cost
                // and shorter prefill, so "no local KV to inspect" is not a
                // reason to keep it off.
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
