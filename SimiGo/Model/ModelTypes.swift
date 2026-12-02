import Foundation

// MARK: - Helper Functions

nonisolated public func modelName(from path: String) -> String {
    let comps = path.split(separator: "/")
    if let i = comps.firstIndex(of: "snapshots"), i > 0 {
        let repositoryName = comps[i - 1].description
        return repositoryName
            .replacingOccurrences(of: "models--", with: "")
            .replacingOccurrences(of: "--", with: "/")
    }
    let url = URL(fileURLWithPath: path)
    return url.deletingPathExtension().lastPathComponent
}

// MARK: - Error

public enum RuntError: LocalizedError, Sendable {
    case notLoaded
    case loadFailed(String)
    case generationFailed(String)
    case toolChoiceNotSatisfied(String)
    case toolCallingUnsupported(String)
    case invalidModelDirectory(String)
    case modelNotSupported(String)

    public var errorDescription: String? {
        switch self {
        case .notLoaded: return "模型未加载"
        case .loadFailed(let r): return "模型加载失败: \(r)"
        case .generationFailed(let r): return "生成失败: \(r)"
        case .toolChoiceNotSatisfied(let detail):
            return "tool_choice_not_satisfied: \(detail)"
        case .toolCallingUnsupported(let detail):
            return "tool_calling_unsupported: \(detail)"
        case .invalidModelDirectory(let p): return "无效的模型目录: \(p)"
        case .modelNotSupported(let r): return "不支持的模型: \(r)"
        }
    }

    public var toolChoiceFailureCode: String? {
        switch self {
        case .toolChoiceNotSatisfied: return "tool_choice_not_satisfied"
        case .toolCallingUnsupported: return "tool_calling_unsupported"
        default: return nil
        }
    }

    public var toolChoiceFailureStatus: Int? {
        switch self {
        case .toolChoiceNotSatisfied: return 422
        case .toolCallingUnsupported: return 501
        default: return nil
        }
    }
}

// MARK: - Model Kind & Info

nonisolated public enum ModelKind: Equatable, Sendable {
    case gguf
    case mlx

    public var displayName: String {
        switch self {
        case .gguf: return "llama.cpp"
        case .mlx: return "MLX Native"
        }
    }

    public var isPythonBackend: Bool { false }
    public var pipPackage: String? { nil }
}

nonisolated public struct ModelInfo: Equatable, Sendable {
    public let path: String
    public let kind: ModelKind
    public let mmprojPath: String?
    public let draftModelPath: String?

    public init(path: String, kind: ModelKind, mmprojPath: String? = nil, draftModelPath: String? = nil) {
        self.path = path
        self.kind = kind
        self.mmprojPath = mmprojPath
        self.draftModelPath = draftModelPath
    }

    public var name: String { modelName(from: path) }
    public var backendName: String { kind.displayName }
    public var isVisualModel: Bool { mmprojPath != nil }
}

// MARK: - Tool-choice contract

/// Request-level OpenAI tool selection. This is a caller contract, not a model
/// capability claim: NativeMLX validates the emitted tool event before treating
/// a required-tool turn as successful.
nonisolated public enum ToolChoiceMode: String, Codable, Equatable, Sendable {
    case auto
    case none
    case required
    case function
}

nonisolated public struct ToolChoiceSelection: Codable, Equatable, Sendable {
    public let mode: ToolChoiceMode
    public let functionName: String?

    public init(mode: ToolChoiceMode, functionName: String? = nil) {
        self.mode = mode
        self.functionName = functionName
    }

    /// Accepts both Responses ({type:function,name:...}) and Chat Completions
    /// ({type:function,function:{name:...}}) wire forms. Nil means the
    /// request omitted tool_choice and therefore retains the OpenAI default.
    public static func parse(_ raw: Any?) -> ToolChoiceSelection? {
        guard let raw else { return ToolChoiceSelection(mode: .auto) }
        if raw is NSNull { return ToolChoiceSelection(mode: .auto) }
        if let value = raw as? String, let mode = ToolChoiceMode(rawValue: value),
           mode != .function {
            return ToolChoiceSelection(mode: mode)
        }
        guard let object = raw as? [String: Any],
              object["type"] as? String == "function" else {
            return nil
        }
        let nested = object["function"] as? [String: Any]
        guard let name = (object["name"] as? String) ?? (nested?["name"] as? String),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return ToolChoiceSelection(
            mode: .function,
            functionName: name.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public var requiresToolCall: Bool {
        mode == .required || mode == .function
    }

    public var permitsToolCall: Bool {
        mode != .none
    }

    public var wireName: String {
        if mode == .function { return "function:" + (functionName ?? "") }
        return mode.rawValue
    }

    public func isSatisfied(by toolNames: [String]) -> Bool {
        switch mode {
        case .auto:
            return true
        case .none:
            return toolNames.isEmpty
        case .required:
            return !toolNames.isEmpty
        case .function:
            guard !toolNames.isEmpty, let functionName else { return false }
            return toolNames.allSatisfy { $0 == functionName }
        }
    }
}

// MARK: - Model Configuration

nonisolated public struct ModelConfig: Codable, Equatable, Sendable {
    /// 出厂默认（合成 init 为 internal，无法用于 public API 默认参数）。
    public init() {}

    public var temperature: Float = 1.0
    public var topP: Float = 0.9
    public var topK: Int = 20
    public var minP: Float = 0.05
    public var maxTokens: Int = 4096
    public var gpuLayers: Int = 99
    public var ctxSize: Int = 131072
    public var useChatTemplate: Bool = true
    public var trustRemoteCode: Bool = true
    public var jinja: Bool = false
    public var chatTemplate: String = ""
    public var codexMode: Bool = false
    public var flashAttention: Bool = true
    public var useMTP: Bool = false
    public var specDraftNMax: Int = 2
    public var disableThinking: Bool = true
    public var presencePenalty: Float = 0.0
    public var repeatPenalty: Float = 1.05
    public var sleepIdleSeconds: Int = 600
    public var isMoE: Bool = false
    public var moeMaxSlots: Int = 256
    public var kvCache: KVCacheSettings?
    /// Ephemeral request-level tool policy. Optional so older on-disk model
    /// configuration files remain decodable and default to auto.
    public var toolChoice: ToolChoiceSelection?
    /// Request-scoped OpenAI model selector. Nil in persisted/UI model config;
    /// set by HTTPServer from the request's `model` field before dispatch.
    public var requestedModelID: String?
    /// Request-scoped Responses reasoning tier. Forwarded to OpenAI-compatible
    /// cloud routes as `reasoning_effort`; local runtimes ignore it.
    public var reasoningEffort: String?
    /// 请求级输出上限：只有客户端在请求里真写了 `max_*_tokens` 才非 nil。
    /// `maxTokens` 是「本地推理参数」（UI 分组就写着仅 MLX/LLaMA.cpp），把它
    /// 塞进云端转发就是拿本地默认 4096 给供应商定预算——上游照着收尾，客户端
    /// 收到 incomplete/max_output_tokens（owner 2026-12-03 拆门）。
    public var requestedMaxTokens: Int?

    nonisolated public static func fromModel(_ path: String) -> ModelConfig {
        let fm = FileManager.default
        let paths = [
            path + "/generation_config.json",
            (path as NSString).deletingLastPathComponent + "/generation_config.json"
        ]
        for p in paths where fm.fileExists(atPath: p) {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: p)),
               let cfg = try? JSONDecoder().decode(ModelConfig.self, from: data) {
                return cfg
            }
        }
        return ModelConfig()
    }

    nonisolated public func merging(_ other: ModelConfig?) -> ModelConfig {
        other ?? self
    }
}

/// 官方 `KVCacheConfiguration` 的最小映射（nil = 官方默认 fullPrecision、不限容量）。
///
/// 策略名与官方预设一一对应：`affine4` / `affine8`（Affine 量化）、
/// `turboQuality` / `turboBalanced` / `turboMemory`（TurboQuant 官方预设）、
/// `fullPrecision`。注意：切换 KV 策略或容量会使官方 token 账本失效，
/// 下一轮请求将全量 prefill（README_base §5.1.1）。
nonisolated public struct KVCacheSettings: Codable, Equatable, Sendable {
    public var strategy: String?
    public var maxTokens: Int?
    public var preservedPrefixTokens: Int?

    public init(
        strategy: String? = nil,
        maxTokens: Int? = nil,
        preservedPrefixTokens: Int? = nil
    ) {
        self.strategy = strategy
        self.maxTokens = maxTokens
        self.preservedPrefixTokens = preservedPrefixTokens
    }
}

// MARK: - Model Capability Contract（P1-1）

/// 能力三态。unsupported = 明确知道不支持；unverified = 尚未验证。
/// 不允许从"无证据"推断 unsupported（SimiGo 不猜测）。
nonisolated public enum CapabilityStatus: String, Codable, Equatable, Sendable {
    case supported
    case unsupported
    case unverified
}

/// 能力集合：模型/协议层能力，三态。
nonisolated public struct ModelCapabilitySet: Codable, Equatable, Sendable {
    public var chat: CapabilityStatus = .unverified
    public var streaming: CapabilityStatus = .unverified
    public var toolCalling: CapabilityStatus = .unverified
    public var vision: CapabilityStatus = .unverified
    public var reasoning: CapabilityStatus = .unverified
    public var structuredOutput: CapabilityStatus = .unverified

    public init() {}
}

/// 运行约束/特征——描述当前 Runtime 形态，不与能力混装。
nonisolated public struct RuntimeCharacteristics: Codable, Equatable, Sendable {
    public var concurrency: String
    /// KV 配置变更时的失效策略声明（P0-5）。
    public var cacheInvalidation: String
    /// 显式约束清单（如串行化开关的缘由）。
    public var constraints: [String]
    public var maxKVSize: Int?

    public init(concurrency: String, cacheInvalidation: String, constraints: [String], maxKVSize: Int?) {
        self.concurrency = concurrency
        self.cacheInvalidation = cacheInvalidation
        self.constraints = constraints
        self.maxKVSize = maxKVSize
    }
}

/// 协议端点能力。
nonisolated public struct ProtocolCapabilities: Codable, Equatable, Sendable {
    public var chatCompletions: CapabilityStatus = .unverified
    public var textCompletions: CapabilityStatus = .unverified
    public var responses: CapabilityStatus = .unverified

    public init() {}
}

/// P1-1 能力契约：来源分离的显式声明。
/// 四层来源（declared / backend / runtime / config）在此解析层汇成最终三态；
/// 未知能力保持 unverified，不反向驱动 Runtime 行为（不自动 serialize/切换 cache）。
nonisolated public struct ModelCapabilityContract: Codable, Equatable, Sendable {
    public var backend: String
    public var architecture: String?
    public var contextLength: Int?
    /// The window this runtime will actually admit: the model's declared
    /// maximum narrowed by the configured request budget. Clients that size
    /// their prompts from `/v1/models` need this number, not the raw
    /// architecture limit.
    public var effectiveContextLength: Int?
    public var capabilities: ModelCapabilitySet
    public var runtime: RuntimeCharacteristics
    public var protocolEndpoints: ProtocolCapabilities

    public init(
        backend: String,
        architecture: String?,
        contextLength: Int?,
        effectiveContextLength: Int? = nil,
        capabilities: ModelCapabilitySet,
        runtime: RuntimeCharacteristics,
        protocolEndpoints: ProtocolCapabilities
    ) {
        self.backend = backend
        self.architecture = architecture
        self.contextLength = contextLength
        self.effectiveContextLength = effectiveContextLength
        self.capabilities = capabilities
        self.runtime = runtime
        self.protocolEndpoints = protocolEndpoints
    }
}

/// Which ES/IS continuation authorities this backend actually wires.
///
/// The protocol surface is the same for every runtime, so a client cannot tell
/// from the route list that `settlement_consumption` or `managed_continuation`
/// is unavailable until it calls one. This declaration is the queryable answer:
/// it is derived from the handlers the server was constructed with, never from
/// what a backend would like to support. `unverified` is used when nothing was
/// declared — an absence of evidence is not evidence of absence.
nonisolated public struct RuntimeAuthorityStatus: Codable, Equatable, Sendable {
    public var continuationAdmission: CapabilityStatus
    public var continuationSettlement: CapabilityStatus
    public var kvRepresentation: CapabilityStatus
    public var settlementConsumption: CapabilityStatus
    public var managedContinuation: CapabilityStatus

    public init(
        continuationAdmission: CapabilityStatus = .unverified,
        continuationSettlement: CapabilityStatus = .unverified,
        kvRepresentation: CapabilityStatus = .unverified,
        settlementConsumption: CapabilityStatus = .unverified,
        managedContinuation: CapabilityStatus = .unverified
    ) {
        self.continuationAdmission = continuationAdmission
        self.continuationSettlement = continuationSettlement
        self.kvRepresentation = kvRepresentation
        self.settlementConsumption = settlementConsumption
        self.managedContinuation = managedContinuation
    }
}

nonisolated public extension ModelCapabilityContract {
    /// V1 解析器：已实测架构族（兼容矩阵 2026-09-11/12 实证）走 runtime 数据，
    /// 未实测架构族全部保持 unverified——不从无证据推断。
    /// 已实测族：qwen3_5_moe（单请求/串行 ✓，并发 ⚠ 已由 serializeGeneration 缓解）、
    /// qwen3_moe（全 ✓ 含并发）。
    static func resolve(
        backend: String,
        modelType: String?,
        contextLength: Int?,
        serializeGeneration: Bool,
        maxKVSize: Int?
    ) -> ModelCapabilityContract {
        let verifiedFamilies: Set<String> = ["qwen3_5_moe", "qwen3_moe"]
        let verified = modelType.map { verifiedFamilies.contains($0) } ?? false

        var caps = ModelCapabilitySet()
        // 通用路径：任何经 ChatSession 加载的 LLM 均走 chat/streaming。
        caps.chat = .supported
        caps.streaming = .supported
        // 以下按兼容矩阵实测填充；未实测族保持 unverified。
        caps.toolCalling = verified ? .supported : .unverified
        caps.vision = .unsupported      // Runtime 未接入视觉输入处理（明确不支持）
        // thinking 过滤已实现；本运行时（MLX）不上报 reasoning 事件。
        // GGUF 受管入口的 reasoning 走 Chat 独立字段透出，不进结算。
        caps.reasoning = .unverified
        caps.structuredOutput = .unverified

        let concurrency = serializeGeneration
            ? "global single-flight (serializeGeneration=true)"
            : "per-session"

        var protocolCaps = ProtocolCapabilities()
        protocolCaps.chatCompletions = .supported
        protocolCaps.textCompletions = .supported
        protocolCaps.responses = verified ? .supported : .unverified

        return ModelCapabilityContract(
            backend: backend,
            architecture: modelType,
            contextLength: contextLength,
            capabilities: caps,
            runtime: RuntimeCharacteristics(
                concurrency: concurrency,
                cacheInvalidation: "kvFingerprint mismatch → 旧缓存失效，全量 prefill",
                constraints: serializeGeneration
                    ? ["serializeGeneration=true：并发生成跨 session 单飞（qwen3_5_moe 编译锁互堵缓解，2026-09-11 实测）"]
                    : [],
                maxKVSize: maxKVSize
            ),
            protocolEndpoints: protocolCaps
        )
    }
}

// MARK: - Generation Usage Report（P1-2）

/// 真实 token ledger 报告——NativeMLX 从官方 GenerateCompletionInfo 透出，
/// Responses/Chat 的 usage 字段消费此结构，不做估算。
/// Why a generation stopped. Only the engine can know this, so the value
/// travels with the text: engine → `GenerationResult` → protocol wire →
/// settlement gate.
///
/// Fail-closed: `.complete` is the only value that attests the served text is
/// the whole answer, so it is the only one whose turn may become a settled,
/// reusable conclusion. An engine that reported no termination signal yields
/// `.unconfirmed` — absence of the signal is never read as success.
nonisolated public enum GenerationCompletion: Equatable, Sendable {
    /// An EOS/stop token ended the stream: the answer is finished.
    case complete
    /// The generation budget ran out while the answer was still going.
    case capped
    /// The turn was cancelled mid-generation.
    case cancelled
    /// No termination signal was reported, so completeness cannot be proven.
    case unconfirmed

    /// The single rule every entry point uses to decide whether this turn's
    /// text may be registered as a settled, reusable result.
    public var isSettleable: Bool { self == .complete }

    /// The name carried on the wire beside a `finish_reason` that is only
    /// "not finished" without saying why.
    public var wireName: String {
        switch self {
        case .complete: return "complete"
        case .capped: return "capped"
        case .cancelled: return "cancelled"
        case .unconfirmed: return "unconfirmed"
        }
    }

    /// OpenAI-compatible `finish_reason` for Chat/Completions. Only `.complete`
    /// may claim `stop`; every other case says the answer did not finish, and
    /// the exact cause rides in the `simigo` block.
    public var finishReason: String {
        switch self {
        case .complete: return "stop"
        case .capped, .cancelled, .unconfirmed: return "length"
        }
    }

    /// Responses `incomplete_details.reason`. `max_output_tokens` is the wire's
    /// own code for a budget-capped answer; the cases with no standard code
    /// name themselves instead of borrowing one.
    public var incompleteReason: String? {
        switch self {
        case .complete: return nil
        case .capped: return "max_output_tokens"
        case .cancelled: return "generation_cancelled"
        case .unconfirmed: return "generation_unconfirmed"
        }
    }
}

/// 生成结果：文本 + 真实 usage（GenerateCompletionInfo 透传）+ 终止原因。
/// `completion` has no default: a producer that cannot say how generation
/// ended must say so, which is what keeps a budget-capped answer from ever
/// being reported—or settled—as a finished one.
nonisolated public struct GenerationResult: Sendable {
    public var text: String
    public var usage: GenerationUsageReport?
    public var completion: GenerationCompletion

    public init(
        text: String,
        usage: GenerationUsageReport?,
        completion: GenerationCompletion
    ) {
        self.text = text
        self.usage = usage
        self.completion = completion
    }
}

nonisolated public struct GenerationUsageReport: Codable, Equatable, Sendable {
    public var promptTokens: Int
    public var generationTokens: Int
    public var cachedPromptTokens: Int?
    public var cacheEfficiency: Double?
    public var ttftSeconds: TimeInterval?
    public var tokensPerSecond: Double?

    public init(
        promptTokens: Int,
        generationTokens: Int,
        cachedPromptTokens: Int? = nil,
        cacheEfficiency: Double? = nil,
        ttftSeconds: TimeInterval? = nil,
        tokensPerSecond: Double? = nil
    ) {
        self.promptTokens = promptTokens
        self.generationTokens = generationTokens
        self.cachedPromptTokens = cachedPromptTokens
        self.cacheEfficiency = cacheEfficiency
        self.ttftSeconds = ttftSeconds
        self.tokensPerSecond = tokensPerSecond
    }

    /// OpenAI usage 语义映射。
    public var inputTokens: Int { promptTokens }
    public var outputTokens: Int { generationTokens }
    public var totalTokens: Int { promptTokens + generationTokens }
}
