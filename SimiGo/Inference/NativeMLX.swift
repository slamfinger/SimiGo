import Foundation
import CryptoKit
import LOCALBCore
import Synchronization
import MLX
import MLXLMCommon
import MLXLLM
import MLXHuggingFace
import MLXVLM
import Tokenizers
import LOCALBCore
import SimiGo2Experimental
import SimiGoRuntimeContract

/// Select the next idle LRU candidate without consuming protected in-flight entries.
/// Shared by count- and pressure-driven eviction; pure so it can be tested without a model.
enum SessionEvictionSelection {
    static func takeNextUnprotected<Candidate>(
        _ candidates: inout [Candidate],
        isInFlight: (Candidate) -> Bool
    ) -> Candidate? {
        guard let index = candidates.firstIndex(where: { !isInFlight($0) }) else {
            return nil
        }
        return candidates.remove(at: index)
    }

    /// Re-check the live state at the final removal boundary, not only the snapshot.
    static func isEvictable(inFlightRequestId: String?) -> Bool {
        inFlightRequestId == nil
    }

    /// Active protection: the most recently active session other than the current
    /// key's is exempt from eviction. This prevents digest round-trip requests—
    /// which arrive between user rounds when the main session is not in flight—
    /// from evicting a freshly rebuilt primary shard when that shard alone
    /// exceeds warmTokenBudget. Pure function, testable without a model.
    static func activeProtectedKey(
        _ entries: [(key: String, lastActivity: Date)], keeping currentKey: String
    ) -> String? {
        entries.filter { $0.key != currentKey }
            .max { $0.lastActivity < $1.lastActivity }?.key
    }
}

/// Avoid O(history) transcript comparisons for adoption candidates that already
/// fail a cheaper compatibility gate. The false prefix placeholder deliberately
/// asks the existing eligibility function for its first metadata rejection;
/// only .notStrictPrefix means every cheaper gate passed and the comparison is due.
enum SessionAdoptionPrefixCheck {
    static func isStrictPrefixRequired(
        _ candidate: SessionAdoption.Candidate,
        for request: SessionAdoption.Request,
        compare: () -> Bool
    ) -> Bool {
        guard SessionAdoption.eligibility(candidate, for: request) == .notStrictPrefix else {
            return false
        }
        return compare()
    }
}

/// Global MLX buffer reclamation is a pressure response, not a consequence
/// of ordinary count-based LRU. Keeping reusable buffers avoids turning every
/// count-only eviction into a cold allocation path for the sessions that remain.
enum SessionEvictionCacheReclaim {
    static func shouldPurgeGlobalCache(
        swapPressure: Bool,
        residencyPressure: Bool
    ) -> Bool {
        pressureReason(
            swapPressure: swapPressure,
            residencyPressure: residencyPressure
        ) != nil
    }

    /// Stable reason code shared by both optional-pool and global-buffer reclaim.
    /// Swap wins when both signals are present so traces remain deterministic.
    static func pressureReason(
        swapPressure: Bool,
        residencyPressure: Bool
    ) -> String? {
        if swapPressure { return "swap_pressure" }
        if residencyPressure { return "residency_pressure" }
        return nil
    }
}

/// The same in-flight marker protects generation and lifecycle operations from LRU.
enum SessionOperationLease {
    static func canAcquire(currentOwner: String?) -> Bool {
        currentOwner == nil
    }

    /// A stale releaser must never clear a lease acquired by a different operation.
    static func releasing(currentOwner: String?, operationID: String) -> String? {
        currentOwner == operationID ? nil : currentOwner
    }
}

/// Native MLX runtime. Inference state is owned by the official ChatSession API.
/// SimiGo retains only service state around that API.
public final class NativeMLX: Runtime, @unchecked Sendable {
    /// Semantic KV-cache identity for THIS in-process runtime instance (owns one
    /// ModelContainer / KV set). Instance-scoped and meaningful, NOT a raw memory
    /// address, so cross-process cache non-sharing can be audited by comparing it.
    public let cacheIdentity: String = "cache-" + UUID().uuidString.lowercased()
    nonisolated final class ManagedSession: @unchecked Sendable {
        let session: ChatSession
        var history: [Chat.Message]
        /// Message-level transcript in SimiGo JSON form (client echo form for
        /// assistant turns). Persisted next to an official cache snapshot so a
        /// reloaded session continues the delta contract; NOT a token ledger.
        var historyJSON: [JSONValue]
        var lastActivity = Date()
        /// KV configuration fingerprint at session creation. Configuration change
        /// forbids reuse of old cache.
        let kvFingerprint: String?
        /// Tool schema used by the last successfully completed generation.
        /// Nil means the cache's tool-template prefix is unknown (e.g. restored
        /// checkpoint or a generation interrupted before completion).
        var toolSchemaFingerprint: String?
        /// Restored from checkpoint snapshot via performLoad: vendor side lacks a
        /// conversation ledger (ChatSession "raw cache without transcript" mode),
        /// so delta-only prefix continuation is used and the info attribution block
        /// is skipped entirely. End-of-turn telemetry credits cacheTokensBefore
        /// back into cacheHit attribution, avoiding misinterpretation of cacheEff=0.00.
        let isRestoredSnapshot: Bool
        /// The gate identity of the live execution. It is assigned when a
        /// generation uses the session; restored sessions acquire it lazily.
        var executionKey: AgentExecutionKey?
        /// A successful generation makes the live execution newer than its
        /// durable checkpoint until the automatic checkpoint completes.
        var checkpointDirty = false
        /// Fork point provenance set by forkSessionBranch. Stamped into checkpoint
        /// metadata on every child performSave because fork provenance is a permanent
        /// lineage attribute of the branch, not just of the first persist.
        var pendingForkPoint: BranchForkPoint? = nil
        /// Runtime-only field (not persisted) holding the previous turn completion's
        /// vendor mode and cacheEff. Nil after restart forces conservative hedging:
        /// unknown state must not skip restore.
        var lastCompletionMode: String?
        var lastCompletionCacheEff: Double?
        /// Thinking configuration at creation. nil means not recorded; cross-request
        /// adoption must reject because unknown is not compatible. Same-key reuse
        /// uses the existing kvFingerprint gate; this field adds a criterion for
        /// adopting an unfamiliar shard under a different request-level sessionId.
        let thinkingDisabled: Bool?
        /// Active generation or lifecycle-operation owner. The eviction planner
        /// treats every non-nil owner as protected; fork/save use operation-scoped ids.
        var inFlightRequestId: String?

        init(
            session: ChatSession,
            history: [Chat.Message],
            historyJSON: [JSONValue] = [],
            kvFingerprint: String? = nil,
            isRestoredSnapshot: Bool = false,
            thinkingDisabled: Bool? = nil
        ) {
            self.session = session
            self.history = history
            self.historyJSON = historyJSON
            self.kvFingerprint = kvFingerprint
            self.isRestoredSnapshot = isRestoredSnapshot
            self.thinkingDisabled = thinkingDisabled
            self.checkpointDirty = false
        }
    }

    /// Eviction report from evictSessionsIfNeeded, consumed by admission observation
    /// for row-level accounting.
    private struct SessionEvictionReport {
        var evicted = 0
        var evictedTokens = 0
        var warmSessions = 0
        var warmTokens = 0
        /// Residency byte dimension reading; all zero when residency is unknown,
        /// so the dimension does not trigger eviction.
        var warmBytes = 0
        var evictedBytes = 0
        var byteBudget = 0
    }

    struct State {
        var modelContainer: ModelContainer?
        /// Oversized models are served by the segmented runtime
        /// instead of the container path; nil for fitting models.
        var oversized: OversizedRuntime?
        var httpServer: HTTPServer?
        var isRunning = false
        var lifecycle: Lifecycle = .stopped
        var lastActivity = Date()
        var sessions: [String: ManagedSession] = [:]
        var modelCapabilityContract: ModelCapabilityContract?
        var activeRequestTasks: [String: Task<GenerationResult, Error>] = [:]
        /// Request intent survives the async ensureLoaded → task-registration
        /// gap. Suspend must not unload the runtime while this is non-empty.
        var pendingRequestIds: Set<String> = []
        /// The first completion after load includes kernel first-compile and weight
        /// residency costs. These costs may only be consumed once and must not be
        /// used as throughput evidence; they are reset on load or restore completion.
        var postLoadWarmup = PostLoadWarmupTracker()
    }

    enum Lifecycle: Equatable {
        case stopped
        case loading
        case running
        case suspending
        case suspended
        case resuming
    }

    let state = Mutex(State())
    let modelPath: String
    let baseConfig: ModelConfig
    /// Active session byte residency metric derived from model config.json geometry.
    /// nil when geometry unreadable → byte dimension disabled: it is better not to
    /// evict than to evict warm sessions with a guessed constant.
    private let residency: LiveSessionResidency?
    private let lifecycleGate = RuntimeLifecycleGate()
    let gateHolder = Mutex(SessionGenerationGate())
    /// Execution lineage log bounded to 128 entries; records queries only and does
    /// not influence decisions.
    let lineage = ExecutionLineage()
    /// Read-only observability recorder. It never participates in
    /// cache-hit decisions or the inference lifecycle — each hook is a single
    /// increment beside an existing trace/engine value. See NativeMLXObservation.
    public let observation = NativeMLXObservation()
    let traceLogger = RuntimeTraceLogger.shared
    private let toolGovernance = ToolGovernance { line in
        RuntimeTraceLogger.shared.trace(line)
    }
    private let cloudAPIRoutes: CloudAPIRouteRegistry
    /// False when the process-lifetime gateway owns the only listener: the
    /// engine builds its backend but never binds a port, so a model switch
    /// cannot cancel a live cloud stream.
    private let servesHTTP: Bool
    /// Budget identity (model + tokenizer content fingerprint + template format)
    /// cached once per model path. The tokenizer fingerprint is a content hash of
    /// tokenizer files; recomputing per request would turn the gate itself into a
    /// new overhead source.
    private let budgetIdentityCache =
        Locked<(path: String, model: String, tokenizer: String)?>(nil)

    public var isInProcess: Bool { true }
    /// Backend view for the process-lifetime gateway. Present whenever this
    /// engine loaded with `servesHTTP: false`: the exact same handler set it
    /// would have served on its own listener, minus the listener.
    public var gatewayBackend: HTTPServer.Backend? {
        state.withLock { $0.httpServer?.backendSnapshot }
    }
    public var isGenerating: Bool {
        state.withLock { !$0.activeRequestTasks.isEmpty || !$0.pendingRequestIds.isEmpty }
            || cloudAPIRoutes.activeRequestCount > 0
    }
    public var isRunning: Bool { state.withLock { $0.isRunning } }

    public init(
        info: ModelInfo,
        config: ModelConfig,
        cloudAPIRoutes: CloudAPIRouteRegistry = CloudAPIRouteRegistry(),
        servesHTTP: Bool = true
    ) {
        self.modelPath = info.path
        self.baseConfig = config
        self.cloudAPIRoutes = cloudAPIRoutes
        self.servesHTTP = servesHTTP
        self.residency = LiveSessionResidency.resolve(modelPath: info.path)
        state.withLock {
            $0.modelCapabilityContract = Self.buildCapabilityContract(
                modelPath: info.path, config: config
            )
        }
        Memory.memoryLimit = RuntimeTuning.mlxMemoryLimitBytes
        Memory.cacheLimit = RuntimeTuning.mlxCacheLimitBytes
    }

    /// Declared model_type and context length read from the model repository's
    /// config.json.
    private nonisolated static func readDeclaredCapabilities(
        modelPath: String
    ) -> (modelType: String?, contextLength: Int?) {
        guard
            let data = try? Data(
                contentsOf: URL(fileURLWithPath: modelPath)
                    .appendingPathComponent("config.json")
            ),
            let obj = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any]
        else { return (nil, nil) }
        let modelType = obj["model_type"] as? String
        // Composite checkpoints (e.g. Qwen3.5 MoE VLM) keep the text-model
        // geometry under `text_config`; the top level then has no
        // max_position_embeddings and the old parser declared no window at all.
        let textConfig = obj["text_config"] as? [String: Any]
        let contextLength = (obj["max_position_embeddings"] as? Int)
            ?? (obj["ctxSize"] as? Int)
            ?? (textConfig?["max_position_embeddings"] as? Int)
            ?? (textConfig?["ctxSize"] as? Int)
        return (modelType, contextLength)
    }

    /// Source-separated parser combining declared, measured, and config data into
    /// a three-state contract. Architectures not measured remain unverified and do
    /// not drive runtime behavior.
    private nonisolated static func buildCapabilityContract(
        modelPath: String, config: ModelConfig
    ) -> ModelCapabilityContract {
        let declared = readDeclaredCapabilities(modelPath: modelPath)
        var contract = ModelCapabilityContract.resolve(
            backend: "NativeMLX",
            modelType: declared.modelType,
            contextLength: declared.contextLength,
            serializeGeneration: RuntimeTuning.serializeGeneration,
            maxKVSize: RuntimeTuning.maxKVSize
        )
        // The safety gate admits min(configured ctxSize, declared window).
        // Publish that same value so a client cannot configure a prompt the
        // gate will refuse.
        contract.effectiveContextLength = Self.contextSafetyBudget(
            config: config, base: config, contract: contract)
        return contract
    }

    /// Public query entry consumed by HTTPServer's capabilitiesProvider.
    public func capabilityContract() -> ModelCapabilityContract? {
        state.withLock { $0.modelCapabilityContract }
    }

    // MARK: - Context Safety Gate

    /// Effective context budget: the tighter of request/base ctx config and the
    /// model's declared length. If both are invalid, the gate is closed (nil).
    private nonisolated static func contextSafetyBudget(
        config: ModelConfig,
        base: ModelConfig,
        contract: ModelCapabilityContract?
    ) -> Int? {
        let configured = config.ctxSize > 0 ? config.ctxSize : base.ctxSize
        guard configured > 0 else { return nil }

        if let declared = contract?.contextLength, declared > 0, declared < configured {
            return declared
        }
        return configured
    }

    /// Exact content token count via tokenizer verification. Only string content
    /// is counted, not rendered templates. Content tokens form a strict lower
    /// bound of rendered prompt tokens; if this lower bound exceeds the budget,
    /// the actual prompt definitely exceeds it, ensuring no false positives.
    /// Tools text is included in the count.
    private nonisolated static func contentTokenDemand(
        messages: [JSONValue],
        tools: [JSONValue]?,
        container: ModelContainer
    ) async -> Int {
        var leaves: [String] = []
        collectStringLeaves(messages, into: &leaves)
        if let tools {
            collectStringLeaves(tools, into: &leaves)
        }
        guard !leaves.isEmpty else { return 0 }

        let text = leaves.joined(separator: "\n")
        let tokenizer = await container.tokenizer
        return tokenizer.encode(text: text, addSpecialTokens: false).count
    }

    /// Tokenize only when the byte upper bound could move this request into
    /// another prefill-step tier. Long warm sessions with small deltas stay on
    /// the cheap path even when their total cached context is large.
    nonisolated static func shouldRefinePrefillContextEstimate(
        roughContextTokens: Int,
        maximumContentTokenUpperBound: Int
    ) -> Bool {
        guard maximumContentTokenUpperBound > roughContextTokens else { return false }
        return prefillStepTier(for: maximumContentTokenUpperBound)
            != prefillStepTier(for: roughContextTokens)
    }

    /// Tier identity only. Keep the experimental step-size file read out of the
    /// sizing preflight; the actual configured step is still selected once later.
    private nonisolated static func prefillStepTier(for contextTokens: Int) -> Int {
        switch contextTokens {
        case ..<64_000: return 0
        case ..<96_000: return 1
        default: return 2
        }
    }

    /// Use a tokenizer-derived content-token lower bound only when it changes
    /// the selected prefill-step tier. Chat-template tokens are not included;
    /// the engine's own prefill telemetry remains the actual rendered count.
    /// For reused sessions, the cached prefix is an engine count and only the
    /// incoming delta content is tokenized.
    nonisolated static func refinedPrefillContextEstimate(
        roughContextTokens: Int,
        cacheTokensBefore: Int?,
        tokenizedIncomingContentLowerBound: Int?,
        cachedPrefixIsMeasured: Bool
    ) -> Int {
        guard let tokenizedIncomingContentLowerBound else { return roughContextTokens }
        let cachedPrefixTokens = cachedPrefixIsMeasured
            ? max(0, cacheTokensBefore ?? 0) : 0
        let contentLowerBoundContext =
            cachedPrefixTokens + max(0, tokenizedIncomingContentLowerBound)
        guard contentLowerBoundContext > roughContextTokens else { return roughContextTokens }
        let roughStep = Self.prefillStepTier(for: roughContextTokens)
        let contentLowerBoundStep = Self.prefillStepTier(for: contentLowerBoundContext)
        return contentLowerBoundStep != roughStep ? contentLowerBoundContext : roughContextTokens
    }

    /// A tool-schema identity is reusable only after a generation using that
    /// schema completes. Interrupted/failed attempts may have changed the live
    /// ChatSession prefix without committing the corresponding history ledger.
    nonisolated static func toolSchemaFingerprintAfterGenerationAttempt(
        currentFingerprint: String,
        completed: Bool
    ) -> String? {
        completed ? currentFingerprint : nil
    }

    /// Stable identity for the ordered tool declaration list. Object keys
    /// are sorted; array order and scalar types are preserved.
    nonisolated static func toolSchemaFingerprint(_ tools: [JSONValue]?) -> String {
        guard let tools, !tools.isEmpty else { return "none" }
        var canonical = ""
        for tool in tools {
            appendCanonicalToolValue(tool, into: &canonical)
        }
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func appendCanonicalToolValue(
        _ value: JSONValue,
        into sink: inout String
    ) {
        func appendField(_ tag: String, _ text: String, to sink: inout String) {
            sink.append(tag)
            sink.append(String(text.utf8.count))
            sink.append(":")
            sink.append(text)
        }
        switch value {
        case .string(let text):
            appendField("s", text, to: &sink)
        case .number(let number):
            appendField("n", String(describing: number), to: &sink)
        case .bool(let flag):
            sink.append(flag ? "b1" : "b0")
        case .null:
            sink.append("z")
        case .array(let values):
            sink.append("a")
            sink.append(String(values.count))
            sink.append("[")
            for item in values {
                appendCanonicalToolValue(item, into: &sink)
            }
            sink.append("]")
        case .object(let object):
            let keys = object.keys.sorted()
            sink.append("o")
            sink.append(String(keys.count))
            sink.append("{")
            for key in keys {
                appendField("k", key, to: &sink)
                if let item = object[key] {
                    appendCanonicalToolValue(item, into: &sink)
                }
            }
            sink.append("}")
        }
    }

    /// Content byte size. Since token count ≤ byte count, a byte budget check
    /// allows requests to pass without tokenization. Regular requests have zero
    /// tokenization cost; only giant payloads incur a single exact tokenization
    /// verification.
    private nonisolated static func contentByteDemand(
        messages: [JSONValue],
        tools: [JSONValue]?
    ) -> Int {
        var total = 0
        for value in messages {
            accumulateStringBytes(in: value, into: &total)
        }
        if let tools {
            for value in tools {
                accumulateStringBytes(in: value, into: &total)
            }
        }
        return total
    }

    private nonisolated static func accumulateStringBytes(
        in value: JSONValue,
        into total: inout Int
    ) {
        switch value {
        case .string(let string):
            total += string.utf8.count
        case .array(let items):
            for item in items {
                accumulateStringBytes(in: item, into: &total)
            }
        case .object(let object):
            for item in object.values {
                accumulateStringBytes(in: item, into: &total)
            }
        default:
            break
        }
    }

    /// Per-request prompt component measurement (bytes, no tokenization, pure
    /// telemetry, no behavior change). Because client agent prefix, tool schemas,
    /// and skills vary with client and config, prompt composition must be measured
    /// per request; no hardcoded assumption like 'total minus injected blocks =
    /// client overhead' is allowed (zcode/qoder/codex differ). bytes/4 is the
    /// existing product token estimation metric. system=client prefix, tools=tool
    /// schemas, user/assistant/tool=conversation history (including IS injected
    /// blocks and the current query).
    private nonisolated static func tracePromptComposition(
        messages: [JSONValue], tools: [JSONValue]?, requestId: String
    ) {
        var byRole: [String: Int] = [:]
        for m in messages {
            var role = "?"
            if case .object(let obj) = m { role = obj["role"]?.string ?? "?" }
            var b = 0
            accumulateStringBytes(in: m, into: &b)
            byRole[role, default: 0] += b
        }
        var toolBytes = 0
        if let tools { for t in tools { accumulateStringBytes(in: t, into: &toolBytes) } }
        let total = byRole.values.reduce(0, +) + toolBytes
        RuntimeTraceLogger.shared.trace(
            "[PROMPT_COMPOSE] r=\(RuntimeTraceLogger.short(requestId)) msgs=\(messages.count)"
                + " systemB=\(byRole["system"] ?? 0) userB=\(byRole["user"] ?? 0)"
                + " assistantB=\(byRole["assistant"] ?? 0) toolB=\(byRole["tool"] ?? 0)"
                + " toolsB=\(toolBytes) totalB=\(total) estTok=\(total / 4)")
    }

    private nonisolated static func collectStringLeaves(
        _ values: [JSONValue],
        into sink: inout [String]
    ) {
        for value in values {
            switch value {
            case .string(let string):
                sink.append(string)
            case .array(let items):
                collectStringLeaves(items, into: &sink)
            case .object(let object):
                // Key names (role/tool names, etc.) are template structure constants
                // and are not counted.
                collectStringLeaves(Array(object.values), into: &sink)
            default:
                break
            }
        }
    }

    // MARK: - Session Client Split

    /// In-memory session table key: Base64URL encode the full storageKey, then
    /// optionally append a system-prompt shard fingerprint. The encoded body does
    /// not contain '#', so no legitimate user branch name can cause a string alias
    /// with another branch's shard key. Checkpoint, prefix pool, fork lineage, and
    /// disk naming still use the original storageKey. When there is no system first
    /// message, the key is unchanged, ensuring full backward compatibility. The
    /// determination uses the first Chat.Message after flattening via
    /// makeChatMessages, which unifies both string and array forms of raw content.
    /// Encode the complete storage identity before appending a client shard.
    /// Base64URL has no '#', so a user-supplied branch containing the old
    /// '#sp-' marker cannot collide with a system-prompt shard belonging to a
    /// different logical branch.
    nonisolated static func baseSessionMapKey(storageKey: String) -> String {
        let encoded = Data(storageKey.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "simigo-session-v2:" + encoded
    }

    nonisolated static func sessionMapKey(
        storageKey: String, firstMessage: (role: String, content: String)?
    ) -> String {
        let base = baseSessionMapKey(storageKey: storageKey)
        guard let firstMessage,
              firstMessage.role == "system",
              !firstMessage.content.isEmpty else {
            return base
        }
        return base + "#sp-" + ExecutionPolicy.fingerprint(firstMessage.content)
    }

    /// Key-external operations (save/load/fork) resolve the session table key:
    /// the encoded exact base key is tried first; on miss, only the shard prefix
    /// of that base key is scanned to find the most recently active shard.
    /// nonisolated because it is called from within a withExclusive @Sendable
    /// closure; the state lock itself is thread-safe.
    nonisolated func resolveSessionMapKey(for storageKey: String) -> String {
        state.withLock { state in
            let base = Self.baseSessionMapKey(storageKey: storageKey)
            guard state.sessions[base] == nil else { return base }
            let prefix = base + "#sp-"
            return state.sessions
                .filter { $0.key.hasPrefix(prefix) }
                .sorted { $0.value.lastActivity > $1.value.lastActivity }
                .first?.key ?? base
        }
    }

    // MARK: - Composite VLM checkpoint routing

    /// Compound VLM checkpoint determination (e.g., ukisai/Swift-1.5-4bit-MLX,
    /// mavis Gemma4-26B-MoE): The same model_type (qwen3_5 / gemma4) is
    /// registered in both text and VLM factories, but the text model cannot consume
    /// weight layouts with `language_model.*` / `visual.*` prefixes. The criterion
    /// uses **weight key layout**, not architectures, because some models (e.g.,
    /// mavis dense QAT Q5) share the architecture name but have unprefixed weights
    /// and must be routed through the text factory, not misrouted.
    nonisolated static func isCompositeVLMCheckpoint(path: String) -> Bool {
        let prefixes = [
            "language_model.", "visual.", "vision_tower.", "multi_modal_projector.",
        ]
        func hasCompositeKey(_ keys: some Sequence<String>) -> Bool {
            keys.contains { key in
                prefixes.contains { key.hasPrefix($0) }
            }
        }
        let fm = FileManager.default
        let indexURL = URL(fileURLWithPath: path + "/model.safetensors.index.json")
        if let data = fm.contents(atPath: indexURL.path),
           let index = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let weightMap = index["weight_map"] as? [String: Any]
        {
            return hasCompositeKey(weightMap.keys)
        }
        // Single-file layout: safetensors header = 8 bytes LE header length + JSON metadata.
        let singleURL = URL(fileURLWithPath: path + "/model.safetensors")
        guard
            let handle = try? FileHandle(forReadingFrom: singleURL),
            let lenData = try? handle.read(upToCount: 8),
            lenData.count == 8,
            let headerData = try? handle.read(
                upToCount: Int(lenData.withUnsafeBytes { $0.load(as: UInt64.self) })),
            let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any]
        else { return false }
        defer { try? handle.close() }
        return hasCompositeKey(header.keys.filter { $0 != "__metadata__" })
    }

    /// Unified model loading entry: text pipeline first, fallback to VLM factory for composite layouts.
    ///
    /// The text factory recognizes known model types (e.g., qwen3_5_moe, gemma4 dense) and
    /// always tries the text path first—this stack is validated. Only when loading fails and the
    /// checkpoint is a composite VLM layout (language/vision weights with prefixes the text stack
    /// cannot consume, such as expert keys of Gemma4-MoE, or purely VLM-only types) does
    /// it fall back to VLMModelFactory.
    nonisolated static func loadModelContainer(path: String) async throws -> ModelContainer {
        do {
            return try await LLMModelFactory.shared.loadContainer(
                from: URL(fileURLWithPath: path),
                using: #huggingFaceTokenizerLoader())
        } catch let textError {
            guard isCompositeVLMCheckpoint(path: path) else { throw textError }
            // Release transient weights from the text attempt before retrying, to avoid ~20 GB double memory pressure.
            Memory.clearCache()
            do {
                return try await VLMModelFactory.shared.loadContainer(
                    from: URL(fileURLWithPath: path),
                    using: #huggingFaceTokenizerLoader())
            } catch {
                // Log failure reasons from both paths to avoid losing half the clues in later diagnostics.
                throw RuntError.loadFailed(
                    "text path: \(textError.localizedDescription)"
                        + "; vlm fallback: \(error.localizedDescription)")
            }
        }
    }

    /// Protocol witness (Runtime). Defaults to the shared transport-policy
    /// decision with no caller-supplied LOCALB configuration.
    public func start(_ info: ModelInfo, port: Int) async throws {
        try await startWithLOCALB(
            info, port: port,
            localbTransportIdentity: nil,
            localbRequestAuthorization: nil
        )
    }

    /// Start with an EXPLICIT caller-supplied LOCALB configuration
    /// (test/management-plane injection). Never a fallback and never a
    /// default open rule: when both arguments are nil this is exactly the
    /// default-resolution path, which opens the operational LOCALB host
    /// (transport identity + request authorization from one verified
    /// context) or stays transport-only fail-closed before activation.
    public func startWithLOCALB(
        _ info: ModelInfo,
        port: Int,
        localbTransportIdentity: LOCALBTransportIdentityHandle?,
        localbRequestAuthorization: (coordinator: LOCALBPairingCoordinator,
                                     trustedCheckpoint: () throws -> LOCALBRegistryCheckpoint)?,
        localbHostDirectory: URL? = nil,
        keychainStore: LOCALBKeychainSignerStore = LOCALBKeychainSignerStore(),
        transportIdentityStore: LOCALBTransportIdentityStore =
            LOCALBTransportIdentityStore()
    ) async throws {
        try await lifecycleGate.withLock { [weak self] in
            guard let self else { throw RuntError.notLoaded }
            guard !self.state.withLock({ $0.isRunning }) else { return }

            logMemory("beforeLoad")
            self.state.withLock { $0.lifecycle = .loading }
            // Oversized models route to the segmented engine
            // (controller-driven segment residency + strict Execution State
            // sessions); every other model loads through the unchanged
            // container path below.
            var container: ModelContainer?
            if OversizedRuntime.supports(path: info.path) {
                let oversized = OversizedRuntime(info: info)
                try await oversized.startWithLOCALB(
                    info,
                    port: port,
                    localbTransportIdentity: localbTransportIdentity,
                    localbRequestAuthorization: localbRequestAuthorization,
                    localbHostDirectory: localbHostDirectory,
                    keychainStore: keychainStore,
                    transportIdentityStore: transportIdentityStore,
                    startsHTTPServer: false
                )
                self.state.withLock { $0.oversized = oversized }
            } else {
                container = try await Self.loadModelContainer(path: info.path)
                traceLogger.trace(
                    "[MLX] loadRoute text-first composite=\(Self.isCompositeVLMCheckpoint(path: info.path)) model=\(modelName(from: info.path))")
            }
            let modelId = modelName(from: info.path)
            let nodeConfiguration = await MainActor.run {
                let current = InferenceNodeConfiguration.shared.snapshot()
                if current.listenerPort != port {
                    let configuredPort = InferenceNodeDefaults.listenerPort(
                        forConfiguredPort: port)
                    InferenceNodeConfiguration.configure(
                        bindHost: current.bindHost,
                        advertisedHost: current.advertisedHost,
                        port: configuredPort,
                        bonjourEnabled: current.bonjourEnabled
                    )
                }
                return InferenceNodeConfiguration.shared.snapshot()
            }
            Self.enforceDefaultBranchCheckpointRetention(
                retaining: self.state.withLock {
                    Set($0.sessions.values.compactMap { $0.executionKey?.storageKey })
                })

            // Resolved once at load time (not per request): the IS producer
            // identity is a pure re-derivation from the snapshot on disk. One
            // resolution feeds both values, so they cannot describe different
            // files (see `ProducerIdentity.identities`).
            let informationSeeds = ProducerIdentity.identities(fromPath: info.path)
            // The semantic producer binding and both physical-KV paths share
            // this one load-time resolution. Re-hashing the same directory later
            // could make an already-loaded engine use a different namespace if
            // local weight files are replaced while it remains resident.
            budgetIdentityCache.set((
                path: info.path,
                model: informationSeeds.producer.model,
                tokenizer: informationSeeds.producer.tokenizer))
            let informationProducer = InformationTurnProducer(
                modelIdentity: informationSeeds.model,
                identity: informationSeeds.producer)

            // Digest-compaction default declared off the engine itself (owner
            // The loaded model's own KV cache factory is the
            // sole authority — no model-family hardcoding here. All layers
            // trimmable ⇒ trimmable engine ⇒ declare 0 (compaction would
            // shorten the reusable prefix, opposite of arm-A semantics); any
            // non-trimmable layer (GDN, maxTrimCount≡0) ⇒ sparse ⇒ declare 2.
            // No answer (factory failure, empty cache set) ⇒ nil ⇒ the renderer
            // keeps the historical 0 and records it. Boundary: a runtime draft
            // cache that is non-trimmable would make the live session untrimmable
            // while this main-layer probe says trimmable — that combination then
            // defaults OFF, which is the conservative side (compacting when the
            // engine could have reused is the riskier error).
            let engineCompactionDefaultKeep: Int?
            if let container {
                engineCompactionDefaultKeep = await container.perform { context in
                    guard let caches = try? context.model.newCache(parameters: nil),
                          !caches.isEmpty
                    else { return nil as Int? }
                    return caches.allSatisfy { $0.isTrimmable } ? 0 : 2
                }
            } else {
                engineCompactionDefaultKeep = nil
            }

            // Capture the independent, thread-safe registry rather than the
            // NativeMLX runtime in the server's long-lived callbacks.
            let cloudRoutes = cloudAPIRoutes
            let server = await MainActor.run {
                HTTPServer(
                    port: nodeConfiguration.listenerPort,
                    modelId: modelId,
                    bindHost: nodeConfiguration.bindHost,
                    bonjourEnabled: nodeConfiguration.bonjourEnabled,
                    digestCompactionDefaultKeep: engineCompactionDefaultKeep,
                    generateHandler: { [weak self] requestId, agentId, sessionId, branchId, messages, tools, config, onChunk, onToolCall, onReasoning in
                        // Routing criterion: is this name a cloud route? Not whether it matches the local weight name.
                        // There is only one local slot; what occupies it is determined by SimiGo's choice (load on click).
                        // The client's hardcoded local name must never evict it.
                        if let requestedModelID = config.requestedModelID,
                           cloudRoutes.contains(modelID: requestedModelID) {
                            return try await cloudRoutes.generate(
                                requestId: requestId,
                                modelID: requestedModelID,
                                messages: messages,
                                tools: tools,
                                config: config,
                                onChunk: onChunk,
                                onToolCall: onToolCall,
                                onReasoning: onReasoning)
                        }
                        guard let self else { throw RuntError.notLoaded }
                        return try await self.generate(
                            requestId: requestId,
                            agentId: agentId,
                            sessionId: sessionId,
                            logicalBranchId: branchId,
                            messages: messages,
                            tools: tools,
                            config: config,
                            onChunk: onChunk,
                            onToolCall: onToolCall
                        )
                    },
                    forkBranchHandler: { [weak self] agentId, sessionId, sourceBranch, targetBranch in
                        guard let self else { throw RuntError.notLoaded }
                        return try await self.forkSessionBranch(
                            agentId: agentId,
                            sessionId: sessionId,
                            sourceBranch: sourceBranch,
                            targetBranch: targetBranch
                        )
                    },
                    deleteBranchHandler: { [weak self] agentId, sessionId, branchId, _ in
                        guard let self else {
                            throw BranchLifecycleError.branchUnknown(
                                sessionId: sessionId, branchId: branchId)
                        }
                        return try await self.deleteSessionBranch(
                            agentId: agentId,
                            sessionId: sessionId,
                            logicalBranchId: branchId
                        )
                    },
                    listBranchesHandler: { [weak self] agentId, sessionId in
                        guard let self else { return (live: [], checkpoints: []) }
                        let branches = self.listSessionBranches(
                            agentId: agentId,
                            sessionId: sessionId
                        )
                        return (live: branches.liveBranches, checkpoints: branches.checkpointFiles)
                    },
                    checkHealthHandler: { [weak self] in
                        await self?.checkHealth() ?? false
                    },
                    additionalModelEntriesProvider: {
                        cloudRoutes.modelEntries + ModelHubCatalog.entries()
                    },
                    cancelGenerationHandler: { [weak self] requestId in
                        cloudRoutes.cancel(requestId: requestId)
                        self?.cancelGeneration(requestId: requestId)
                    },
                    capabilitiesProvider: { [weak self] in
                        self?.capabilityContract()
                    },
                    baseConfigProvider: { [weak self] in
                        self?.baseConfig ?? ModelConfig()
                    },
                    continuationAdmission: { [weak self] esStateID, acceptInvalidatedDependency in
                        guard let self else { throw ContinuationAdmissionFailure.unavailable }
                        let modelPath = self.modelPath
                        // The admission's verified bindings are carried forward:
                        // the settlement gate binds THIS request's result against
                        // exactly what this admission verified.
                        let admitted = try await MainActor.run {
                            try ProducerIdentity.recoverForContinuation(
                                stateID: esStateID, modelPath: modelPath,
                                acceptInvalidatedDependency: acceptInvalidatedDependency)
                        }
                        return ContinuationAdmissionOutcome(
                            esStateID: esStateID,
                            settlementID: admitted.settlementID,
                            recoveredValue: admitted.recoveredValue,
                            verifiedBindings: admitted.verifiedBindings,
                            kvBindings: admitted.kvBindings,
                            producerBindings: admitted.producerBindings,
                            riskNotices: admitted.riskNotices)
                    },
                    continuationSettlement: makeNativeMLXContinuationSettlementHandler(
                        modelPath: self.modelPath
                    ),
                    settlementConsumption: makeSettlementConsumptionHandler(
                        modelPath: self.modelPath
                    ),
                    managedContinuation: makeNativeMLXManagedContinuationHandler(
                        modelPath: self.modelPath,
                        generate: { [weak self] request, messages in
                            guard let self else { throw RuntError.notLoaded }
                            return try await self.generate(
                                requestId: request.requestId,
                                agentId: request.agentId,
                                sessionId: request.sessionId,
                                logicalBranchId: request.logicalBranchId,
                                messages: messages,
                                tools: request.tools,
                                config: request.config,
                                onChunk: { _ in },
                                onToolCall: { _ in }
                            )
                        }
                    ),
                    // This runtime owns the KV representation in-process and
                    // can export/restore it, so the declaration is verified by
                    // the handlers above being present.
                    kvRepresentationAvailable: .supported,
                    informationTurnProducer: { informationProducer },
                    requestBudget: { [weak self] requestId, agentId, sessionId,
                        branchId, messages, tools, config, budgetHeaderMs in
                        guard let self else {
                            return RequestBudgetVerdict.unavailable()
                        }
                        return await self.requestBudgetVerdict(
                            requestId: requestId,
                            agentId: agentId,
                            sessionId: sessionId,
                            logicalBranchId: branchId,
                            messages: messages,
                            tools: tools,
                            config: config,
                            budgetHeaderMs: budgetHeaderMs)
                    }
                )
            }

            // One shared transport-policy decision for every
            // listener site. Secure by default; LAN binds can never fall
            // back to plaintext; legacy plaintext only via explicit loopback
            // opt-in (SIMIGO_TRANSPORT=legacy-http). Fail-closed decisions
            // surface as typed start() errors.
            if servesHTTP, let localbTransportIdentity {
                // Explicit caller-supplied configuration (test/management-
                // plane injection): a fully verified transport identity
                // plus, optionally, the LOCALB request-authorization host.
                // Explicit configuration — never a fallback and never a
                // default open rule; the policy path stays the default.
                server.configureLOCALBTransport(
                    identity: localbTransportIdentity,
                    plaintextCompatibilityPort: nodeConfiguration.localCompatibilityPort
                )
                if let localbRequestAuthorization {
                    server.configureLOCALBRequestAuthorization(
                        coordinator: localbRequestAuthorization.coordinator,
                        trustedCheckpoint: localbRequestAuthorization
                            .trustedCheckpoint
                    )
                }
            } else if servesHTTP {
                // Default resolution: an activated LOCALB host supplies
                // BOTH the transport identity and request authorization
                // from one verified context; before activation this stays
                // transport-only and protected routes remain fail-closed.
                // Verification failures propagate as typed start() errors.
                try LOCALBHostRuntime.applyDefault(
                    to: server,
                    bindHost: nodeConfiguration.bindHost,
                    hostDirectory: localbHostDirectory,
                    keychainStore: keychainStore,
                    transportIdentityStore: transportIdentityStore,
                    plaintextCompatibilityPort: nodeConfiguration.localCompatibilityPort
                )
            }
            if servesHTTP {
                try await server.startAndWaitUntilReady()
            }

            self.state.withLock {
                $0.modelContainer = container
                $0.httpServer = server
                $0.isRunning = true
                $0.lifecycle = .running
                $0.lastActivity = Date()
                $0.sessions.removeAll()
                $0.postLoadWarmup.modelLoaded()
            }

            // B-6: Cross-session token prefix pool hook (base configuration namespace).
            NativeMLXPrefixPool.shared.installHook(
                modelID: modelName(from: info.path),
                kvFingerprint: baseConfig.kvCache.map { String(describing: $0) },
                thinkingDisabled: baseConfig.disableThinking,
                engineIdentity: informationSeeds.producer
            )

            self.traceLogger.trace("NativeMLX ready: model=\(modelId) port=\(nodeConfiguration.port)")
            logMemory("afterLoad")
        }
    }

    public func stop() async {
        await lifecycleGate.withLockVoid { [weak self] in
            guard let self else { return }
            logMemory("beforeUnload")

            // Close runtime admission first, but retain the model and session
            // table until all operations admitted through the shared gate drain.
            let (server, tasks, gate) = self.state.withLock { state in
                let server = state.httpServer
                let tasks = Array(state.activeRequestTasks.values)
                let gate = self.gateHolder.withLock { $0 }
                state.httpServer = nil
                state.isRunning = false
                state.lifecycle = .stopped
                return (server, tasks, gate)
            }

            // Close the shared operation gate before awaiting MainActor shutdown.
            // This prevents queued keyed/unkeyed work from entering during server teardown.
            await gate.beginShutdown()
            // Cloud routes are process-level and the gateway keeps serving them:
            // unloading this engine is not a reason to cancel a cloud stream.

            if let server {
                await MainActor.run { server.stop() }
            }
            for task in tasks { task.cancel() }
            for task in tasks { _ = try? await task.value }
            await gate.awaitDrain()

            // No fork/load/save/generation/prompt-preparation operation can
            // publish or use a session after this point.
            let oversized = self.state.withLock { state -> OversizedRuntime? in
                let oversized = state.oversized
                state.oversized = nil
                state.sessions.removeAll()
                state.modelContainer = nil
                state.activeRequestTasks.removeAll()
                state.pendingRequestIds.removeAll()
                state.lifecycle = .stopped
                return oversized
            }

            _ = PrefixMemoryPool.shared.purge(reason: "shutdown")
            if let oversized {
                await oversized.stop()
            }

            Memory.clearCache()
            malloc_zone_pressure_relief(nil, 0)
            let settleDeadline = Date().addingTimeInterval(RuntimeTuning.memorySettleTimeoutSeconds)
            var lastFootprint = RuntimeTuning.footprintBytes()
            var stableRounds = 0
            while Date() < settleDeadline, stableRounds < 4 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                let fp = RuntimeTuning.footprintBytes()
                if fp != lastFootprint {
                    stableRounds = 0
                    lastFootprint = fp
                } else {
                    stableRounds += 1
                    malloc_zone_pressure_relief(nil, 0)
                }
            }
            logMemory("settled")

            // Finalization scan: calls still pending here can no longer receive a
            // late client result, so record them as anomalies before teardown.
            toolGovernance.reportOrphans(requestId: "finalize")

            // The previous gate is terminal after beginShutdown(). A stopped
            // NativeMLX instance may be started again, so publish a fresh gate
            // only after every old operation and resource release has drained.
            self.gateHolder.withLock { $0 = SessionGenerationGate() }

            self.traceLogger.trace("NativeMLX stopped")
            self.traceLogger.flush()
        }
    }

    public func checkHealth() async -> Bool {
        state.withLock { $0.isRunning && $0.httpServer != nil }
    }

    private func ensureLoaded() async throws {
            if state.withLock({ $0.oversized }) != nil { return }

        let needsResume = state.withLock { $0.isRunning && $0.modelContainer == nil }
        guard needsResume else { return }

        try await lifecycleGate.withLock { [weak self] in
            guard let self else { throw RuntError.notLoaded }
            guard self.state.withLock({ $0.isRunning && $0.modelContainer == nil }) else { return }

            self.state.withLock { $0.lifecycle = .resuming }
            traceLogger.trace("[LIFECYCLE] resume_started")
            let resumeBegan = Date()
            do {
                let container = try await Self.loadModelContainer(path: self.modelPath)
                self.state.withLock {
                    $0.modelContainer = container
                    $0.lifecycle = .running
                    $0.lastActivity = Date()
                    $0.postLoadWarmup.modelLoaded()
                }
                let elapsedMs = Int(Date().timeIntervalSince(resumeBegan) * 1000)
                traceLogger.trace("[LIFECYCLE] resume_done ms=\(elapsedMs)")
                observation.noteResume()
            } catch {
                self.state.withLock {
                    $0.lifecycle = .suspended
                    $0.modelContainer = nil
                }
                traceLogger.trace("[LIFECYCLE] resume_failed err=\(error.localizedDescription)")
                throw RuntError.loadFailed(error.localizedDescription)
            }
        }
    }

    /// Adaptive idle timeout, computed in three tiers:
    ///
    /// · **No hot KV** (never ran, or session empty): residency is only worth one 5 s reload, so `idleResidencyNoSessionSeconds` applies.
    ///   Without hot KV, a long timeout would trade minutes of idle for a 5 s reload.
    /// · **With hot KV**: 240–360 s. Unloading discards the entire session, leading to a full cold prefill
    ///   (58.3–98.4 s) on next use. Multi-turn continuity relies on keep-alive. KV custody belongs to
    ///   upstream `mlx-swift-lm`, and until it provides reusable cross-unload cache, this window must
    ///   not shorten—except under pressure (yellow/red pressure reduces to `pressureSuspendIdleSeconds`,
    ///
    /// Rebuild duration is estimated using measured throughput from the context (`prefillThroughputFloor(contextTokens:)`),
    /// not a fixed 150 tok/s for 512-token documents—that would inflate a 28K session estimate to 247 s, triple the real 58 s.
    /// The shortest idle window adaptiveIdleTimeout() can ever return. An idle
    /// shorter than this is definitively ineligible, so the admission-closing
    /// `.suspending` barrier is never opened for it — without this floor the
    /// watchdog flipped the barrier every tick and reverted ~470 ms later
    /// (adaptive timeout needs per-session cacheProgress), which rejected any
    /// request landing in between as "not loaded" and then let the retry pass.
    private static var minimumSuspendIdleSeconds: TimeInterval {
        #if DEBUG
        if let override = RuntimeTuning.suspendIdleTimeoutOverrideSeconds {
            return override
        }
        #endif
        return RuntimeTuning.idleResidencyFloorSeconds
    }

    /// The idle threshold that actually applies at a given OS pressure level
    /// (1 = normal, 2 = warning, 4 = critical). Under real pressure the loaded
    /// weights keep the whole machine yellow, so the keep-warm reuse window is
    /// traded for memory; comfortable memory keeps the base window untouched.
    nonisolated static func suspendIdleThreshold(
        base: TimeInterval, pressureLevel: Int32
    ) -> TimeInterval {
        guard RuntimeTuning.pressureSuspendEnabled,
              pressureLevel >= 2 else { return base }
        return min(base, RuntimeTuning.pressureSuspendIdleSeconds)
    }

    /// Direct read of the same gauge Activity Monitor shows.
    private static func memoryPressureLevel() -> Int32 {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.stride
        guard sysctlbyname(
            "kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0
        else { return 0 }
        return level
    }

    private func adaptiveIdleTimeout() async -> TimeInterval {
        #if DEBUG
        if let override = RuntimeTuning.suspendIdleTimeoutOverrideSeconds {
            return override
        }
        #endif
        let sessions = state.withLock { Array($0.sessions.values) }
        var maxTokens = 0
        for managed in sessions {
            let tokens = await managed.session.cacheProgress()?.main ?? 0
            maxTokens = max(maxTokens, tokens)
        }
        guard maxTokens > 0 else { return RuntimeTuning.idleResidencyNoSessionSeconds }
        let estimate = Double(maxTokens)
            / RuntimeTuning.prefillThroughputFloor(contextTokens: maxTokens) + 60
        // Clamp residency window: floor ensures coverage of tool gaps, cap bounds large sessions (see RuntimeTuning).
        return min(RuntimeTuning.idleResidencyCapSeconds,
                   max(RuntimeTuning.idleResidencyFloorSeconds, estimate))
    }

    public func suspendIfIdle() async -> Bool {
        do {
            return try await lifecycleGate.withLock { [weak self] in
                guard let self else { return false }
                // First reject new generation admission without reading any
                // ChatSession state. Save/Fork/Load/Delete are not reflected in
                // activeRequestTasks, so their gate activity must drain before
                // adaptiveIdleTimeout reads cacheProgress from the session table.
                let pressureLevel = Self.memoryPressureLevel()
                let shouldSuspend = self.state.withLock { state -> Bool in
                    guard state.isRunning,
                          state.lifecycle == .running,
                          state.modelContainer != nil,
                          state.activeRequestTasks.isEmpty,
                          state.pendingRequestIds.isEmpty,
                          Date().timeIntervalSince(state.lastActivity)
                            >= Self.suspendIdleThreshold(
                                base: Self.minimumSuspendIdleSeconds,
                                pressureLevel: pressureLevel) else {
                        return false
                    }
                    state.lifecycle = .suspending
                    return true
                }
                guard shouldSuspend else { return false }

                let gate = self.gateHolder.withLock { $0 }
                do {
                    return try await gate.withQuiescence { [weak self] in
                        guard let self else { return false }
                        // The operation gate is now closed and drained. Only now
                        // inspect ChatSession cache progress and calculate the
                        // adaptive idle window against a stable session snapshot.
                        let timeout = await self.adaptiveIdleTimeout()
                        let threshold = Self.suspendIdleThreshold(
                            base: timeout, pressureLevel: Self.memoryPressureLevel())
                        let stillEligible = self.state.withLock { state in
                            state.isRunning &&
                            state.lifecycle == .suspending &&
                            state.modelContainer != nil &&
                            state.activeRequestTasks.isEmpty &&
                            state.pendingRequestIds.isEmpty &&
                            Date().timeIntervalSince(state.lastActivity) >= threshold
                        }
                        guard stillEligible else {
                            self.state.withLock {
                                if $0.lifecycle == .suspending { $0.lifecycle = .running }
                            }
                            return false
                        }

                        // Retry checkpoint persistence once. Failed writes do not
                        // keep the model resident; ES/IS settled anchors remain the
                        // only continuity authority and this path claims no recovery.
                        var kvPersist = RuntimeTuning.branchCheckpointsEnabled
                            ? "not_attempted" : "disabled"
                        if RuntimeTuning.rollforwardEnabled || RuntimeTuning.conditionalRestoreEnabled {
                            let dirty = self.state.withLock { state in
                                state.sessions.compactMap {
                                    _, managed -> (AgentExecutionKey, ManagedSession)? in
                                    guard managed.checkpointDirty,
                                          let executionKey = managed.executionKey else {
                                        return nil
                                    }
                                    return (executionKey, managed)
                                }
                            }
                            if RuntimeTuning.branchCheckpointsEnabled, !dirty.isEmpty {
                                var unreleased: [String] = []
                                if let container = self.state.withLock({ $0.modelContainer }) {
                                    kvPersist = "attempted"
                                    // Every gate-managed operation (including prompt
                                    // preparation) has drained. Don't re-enter the
                                    // closed gate; save directly in this exclusive window.
                                    for (executionKey, managed) in dirty {
                                        do {
                                            _ = try await self.performSave(
                                                key: executionKey.storageKey,
                                                traceKey: executionKey.traceKey,
                                                container: container,
                                                managed: managed,
                                                directory: Self.defaultBranchCheckpointStore(),
                                                modelPath: self.modelPath)
                                            managed.checkpointDirty = false
                                        } catch {
                                            unreleased.append(executionKey.traceKey)
                                            self.traceLogger.trace(
                                                "[LIFECYCLE] checkpoint_write_failed key=\(executionKey.traceKey)"
                                                    + " err=\(error.localizedDescription)")
                                        }
                                    }
                                } else {
                                    kvPersist = "skipped_container_unavailable"
                                    unreleased = dirty.map { executionKey, _ in executionKey.traceKey }
                                    self.traceLogger.trace(
                                        "[LIFECYCLE] checkpoint_write_skipped reason=container_unavailable"
                                            + " count=\(dirty.count)")
                                }
                                if !unreleased.isEmpty {
                                    self.traceLogger.trace(
                                        "[LIFECYCLE] suspend_releases_unsettled count=\(unreleased.count)"
                                            + " settled=false authority=es_is_anchor")
                                }
                            }
                        }

                        // Admission remains closed while old model/session
                        // references are removed, preventing concurrent republish.
                        var sessionsBefore = 0
                        var containerPresentBefore = false
                        var sessionsAfter = -1
                        var containerAbsentAfter = false
                        let releasedCount = self.state.withLock { state -> Int in
                            sessionsBefore = state.sessions.count
                            containerPresentBefore = state.modelContainer != nil
                            state.lifecycle = .suspended
                            state.modelContainer = nil
                            state.sessions.removeAll()
                            state.lastActivity = Date()
                            sessionsAfter = state.sessions.count
                            containerAbsentAfter = state.modelContainer == nil
                            return sessionsBefore
                        }
                        self.observation.noteReferenceRelease(
                            sessionsReleased: releasedCount,
                            sessionsAfter: sessionsAfter,
                            containerPresentBefore: containerPresentBefore,
                            containerAbsentAfter: containerAbsentAfter)
                        _ = PrefixMemoryPool.shared.purge(reason: "suspend")
                        Memory.clearCache()
                        self.observation.noteResourceReclaim()
                        malloc_zone_pressure_relief(nil, 0)
                        self.traceLogger.trace(
                            "[LIFECYCLE] suspend_done released_sessions=\(releasedCount)"
                                + " kv_persist=\(kvPersist)"
                                + " idleTimeout=\(Int(timeout))s"
                                + " threshold=\(Int(threshold))s"
                                + " pressure=\(Self.memoryPressureLevel())")
                        self.observation.noteSuspend()
                        return true
                    }
                } catch {
                    self.state.withLock {
                        if $0.lifecycle == .suspending { $0.lifecycle = .running }
                    }
                    throw error
                }
            }
        } catch {
            traceLogger.trace(
                "[LIFECYCLE] suspend_failed err=\(error.localizedDescription)")
            return false
        }
    }

    nonisolated func generationGateKey(
        for executionKey: AgentExecutionKey
    ) throws -> AgentExecutionKey {
        guard RuntimeTuning.serializeGeneration else { return executionKey }
        return try AgentExecutionKey(
            agentId: executionKey.agentId,
            sessionId: "__global_generation__",
            logicalBranchId: executionKey.logicalBranchId
        )
    }

    /// Claim a session-table object for a lifecycle operation that may suspend.
    /// Identity and lease ownership are checked under the same state lock used by LRU.
    func claimSessionOperation(
        _ managed: ManagedSession,
        mapKey: String,
        operationID: String
    ) throws {
        try state.withLock { state in
            guard let live = state.sessions[mapKey], live === managed else {
                throw RuntError.generationFailed(
                    "session changed before lifecycle operation claim")
            }
            guard SessionOperationLease.canAcquire(currentOwner: live.inFlightRequestId) else {
                throw RuntError.generationFailed(
                    "session is already in use by another operation")
            }
            live.inFlightRequestId = operationID
        }
    }

    /// Release only this operation's marker and only while the same object is live.
    func releaseSessionOperation(
        _ managed: ManagedSession,
        mapKey: String,
        operationID: String
    ) {
        state.withLock { state in
            guard let live = state.sessions[mapKey], live === managed else { return }
            live.inFlightRequestId = SessionOperationLease.releasing(
                currentOwner: live.inFlightRequestId,
                operationID: operationID)
        }
    }

    // MARK: - Request budget

    /// Post-render token count: using the same `processor.prepare` and same `tools/additionalContext`
    /// as the engine's `ChatSession`, the resulting token sequence is what will be pre-filled this turn.
    private static func budgetRenderedTokens(
        chat: [Chat.Message],
        tools: [ToolSpec]?,
        additionalContext: [String: any Sendable]?,
        container: ModelContainer
    ) async -> [Int]? {
        do {
            let input = try await container.prepare(
                input: UserInput(
                    chat: chat,
                    tools: tools,
                    additionalContext: additionalContext))
            return input.text.tokens.asArray(Int.self)
        } catch {
            return nil
        }
    }

    /// Identity of the model actually resident in this NativeMLX instance.
    /// The cache is seeded from the load-time resolution and is deliberately not
    /// re-derived per request: changing files under the same path does not change
    /// the weights already loaded into the engine.
    private func currentEngineIdentity() -> SettlementIdentityBinding.Identity {
        let path = modelPath
        var cached = budgetIdentityCache.value
        if cached?.path != path {
            let identity = ProducerIdentity.identity(fromPath: path)
            let entry = (
                path: path,
                model: identity.model,
                tokenizer: identity.tokenizer
            )
            budgetIdentityCache.set(entry)
            cached = entry
        }
        guard let cached, !cached.model.isEmpty, !cached.tokenizer.isEmpty else {
            return .absent
        }
        return SettlementIdentityBinding.Identity(
            model: cached.model, tokenizer: cached.tokenizer)
    }

    /// The fork-site namespace guard reports through the poolBindFailed path
    /// instead of force-unwrapping: unreachable while admit runs the same
    /// identity check first, but a runtime bomb if that precondition moves.
    private struct PoolNamespaceUnspecified: Error {}
    private struct PoolMessageBoundaryUnspecified: Error {}

    private func budgetIdentity(thinkingDisabled: Bool) -> RequestBudgetIdentity? {
        let identity = currentEngineIdentity()
        // Template identity: tokenizer fingerprint covers tokenizer_config.json (including raw chat_template)
        // and vocab files. The only per-request switch that alters template behavior is thinking, which
        // is part of the identity—samples with thinking disabled must not be fed to requests with thinking enabled.
        return RequestBudgetIdentity(
            model: identity.model,
            tokenizer: identity.tokenizer,
            template: "thinking=\(thinkingDisabled ? "disabled" : "enabled")")
    }

    private static func budgetInactiveVerdict(
        _ kind: RequestBudgetVerdictKind,
        bucket: String,
        budgetMs: Int,
        maxTokens: Int,
        tokens: Int = 0,
        digest: String = ""
    ) -> RequestBudgetVerdict {
        RequestBudgetVerdict(
            kind: kind,
            promptTokens: tokens,
            estimatedPrefillMs: 0,
            budgetMs: budgetMs,
            prefillBudgetMs: RequestBudgetController.prefillBudgetMs(
                budgetMs: budgetMs, maxTokens: maxTokens),
            samples: 0,
            bucket: bucket,
            promptDigest: digest,
            rateTokPerSecond: nil,
            priorProcessed: nil,
            priorTotal: nil,
            priorElapsedMs: nil,
            priorRequestID: nil,
            cached: false,
            memoryMatchedTokens: 0)
    }

    /// Called after IS injection preparation completes, before any SSE header and generation start.
    ///
    /// The decision input must be the rendered prompt tokens (template + tools + thinking context fully applied),
    /// not byte estimates or lower bounds. Cold turns count the full render; hot turns with same-key session
    /// and prefix match only count delta (hot bucket). The gate does not participate in KV reuse decisions;
    /// it only rejects when estimates/observations indicate the budget would be exceeded, preventing repeated pre-fill of the same input.
    public func requestBudgetVerdict(
        requestId: String,
        agentId: String?,
        sessionId: String,
        logicalBranchId: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        budgetHeaderMs: Int? = nil
    ) async -> RequestBudgetVerdict {
        let budgetMs = budgetHeaderMs.flatMap { $0 > 0 ? $0 : nil }
            ?? RuntimeTuning.requestBudgetMs
        let maxTokens = config.maxTokens > 0 ? config.maxTokens : baseConfig.maxTokens
        let gate = gateHolder.withLock { $0 }
        do {
            return try await gate.withUnkeyedOperation { [weak self] in
                guard let self else {
                    return Self.budgetInactiveVerdict(
                        .estimateUnavailable, bucket: "unknown",
                        budgetMs: budgetMs, maxTokens: maxTokens)
                }
                return await self.requestBudgetVerdictAdmitted(
                    requestId: requestId,
                    agentId: agentId,
                    sessionId: sessionId,
                    logicalBranchId: logicalBranchId,
                    messages: messages,
                    tools: tools,
                    config: config,
                    budgetHeaderMs: budgetHeaderMs)
            }
        } catch {
            return Self.budgetInactiveVerdict(
                .estimateUnavailable, bucket: "unknown",
                budgetMs: budgetMs, maxTokens: maxTokens)
        }
    }

    /// Prompt preparation runs under a drainable unkeyed permit. Read-only
    /// preparation remains concurrent with other requests.
    private func requestBudgetVerdictAdmitted(
        requestId: String,
        agentId: String?,
        sessionId: String,
        logicalBranchId: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        budgetHeaderMs: Int? = nil
    ) async -> RequestBudgetVerdict {
        let budgetMs =
            budgetHeaderMs.flatMap { $0 > 0 ? $0 : nil } ?? RuntimeTuning.requestBudgetMs
        let maxTokens = config.maxTokens > 0 ? config.maxTokens : baseConfig.maxTokens
        RequestBudgetController.shared.prepare()

        // Research mode: prefix pool hits provide a warm representation that the gate cannot model (when a token-boundary
        // hit in the pool means no full prefill this turn). Product default is off; enabling is experimental:
        // the gate truthfully declares non-effectiveness and must not report a pass as a block.
        let restorePolicy = ExecutionPolicy.ConditionalRestoreConfiguration.current()
        if RuntimeTuning.prefixPoolEnabled {
            let verdict = Self.budgetInactiveVerdict(
                .poolActive, bucket: "unknown", budgetMs: budgetMs, maxTokens: maxTokens)
            traceLogger.trace(
                "[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=pool_active gate=inactive reason=prefix_pool_enabled")
            return verdict
        }
        guard budgetMs > 0 else {
            let verdict = Self.budgetInactiveVerdict(
                .disabled, bucket: "unknown", budgetMs: budgetMs, maxTokens: maxTokens)
            traceLogger.trace("[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=disabled gate=inactive")
            return verdict
        }
        guard let container = state.withLock({ $0.modelContainer }) else {
            let verdict = Self.budgetInactiveVerdict(
                .estimateUnavailable, bucket: "unknown",
                budgetMs: budgetMs, maxTokens: maxTokens)
            traceLogger.trace(
                "[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=estimate_unavailable gate=inactive reason=model_not_loaded")
            return verdict
        }
        guard
            let executionKey = try? AgentExecutionKey.resolve(
                agentId: agentId,
                sessionId: sessionId,
                logicalBranchId: logicalBranchId)
        else {
            let verdict = Self.budgetInactiveVerdict(
                .estimateUnavailable, bucket: "unknown",
                budgetMs: budgetMs, maxTokens: maxTokens)
            traceLogger.trace(
                "[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=estimate_unavailable gate=inactive reason=identity_unresolved")
            return verdict
        }

        let thinkingDisabled = config.disableThinking || baseConfig.disableThinking
        let toolChoice = config.toolChoice ?? ToolChoiceSelection(mode: .auto)
        let effectiveTools = Self.toolsForChoice(tools, selection: toolChoice)
        let kvSettings = config.kvCache ?? baseConfig.kvCache
        let kvFingerprint = kvSettings.map { String(describing: $0) }
        let toolSpecs = Self.makeToolSpecs(effectiveTools)
        let additionalContext: [String: any Sendable]? =
            thinkingDisabled ? ["enable_thinking": false] : nil

        var incoming = Self.makeChatMessages(messages)
        if incoming.isEmpty {
            let verdict = Self.budgetInactiveVerdict(
                .emptyTranscript, bucket: "unknown",
                budgetMs: budgetMs, maxTokens: maxTokens)
            traceLogger.trace(
                "[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=empty_transcript gate=inactive")
            return verdict
        }

        guard let identity = budgetIdentity(thinkingDisabled: thinkingDisabled)
        else {
            let verdict = Self.budgetInactiveVerdict(
                .estimateUnavailable, bucket: "unknown",
                budgetMs: budgetMs, maxTokens: maxTokens)
            traceLogger.trace(
                "[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=estimate_unavailable gate=inactive reason=identity_unavailable")
            return verdict
        }

        // Hot/cold determination uses the same criteria as the generation path (mapKey + KV fingerprint + message prefix);
        // the only difference is purpose: here, no session migration occurs, only counting strategy is chosen.
        let mapKey = Self.sessionMapKey(
            storageKey: executionKey.storageKey,
            firstMessage: incoming.first.map { (role: $0.role.rawValue, content: $0.content) }
        )
        let existing = state.withLock { state -> (
            history: [Chat.Message],
            historyJSON: [JSONValue],
            kvFingerprint: String?
        )? in
            guard let managed = state.sessions[mapKey] else { return nil }
            return (
                history: managed.history,
                historyJSON: managed.historyJSON,
                kvFingerprint: managed.kvFingerprint
            )
        }
        var bucket = "cold"
        var cachedPrefixTokens = 0
        var gateMessages = messages
        if let existing,
            incoming.count > existing.history.count,
            existing.kvFingerprint == kvFingerprint {
            let echoNormalization = Self.normalizeToolEcho(
                messages, against: existing.historyJSON)
            let candidate = echoNormalization.changed
                ? Self.makeChatMessages(echoNormalization.messages) : incoming
            if Self.isPrefix(existing.history, of: candidate) {
                bucket = "hot"
                incoming = candidate
                if echoNormalization.changed {
                    gateMessages = echoNormalization.messages
                }
                if let historyTokens = await Self.budgetRenderedTokens(
                    chat: existing.history,
                    tools: toolSpecs,
                    additionalContext: additionalContext,
                    container: container
                ) {
                    cachedPrefixTokens = historyTokens.count
                }
            }
        }

        // Conditional Restore skips full prefill only when it genuinely takes over the turn, then the gate yields.
        // It requires all conditions: checkpoint persistence enabled, a live session hit,
        // the ledger's last assistant has tool_calls, and the delta size gate approves.
        // `conditionalRestoreEnabled` is true by default, but that flag alone does not mean the
        // gate is active: checkpoint persistence must also be enabled.
        if bucket == "hot", let existing,
            RuntimeTuning.branchCheckpointsEnabled,
            ExecutionPolicy.rollforwardRisk(lastJSON: existing.historyJSON.last),
            ExecutionPolicy.conditionalRestoreGate(
                configuration: restorePolicy,
                incoming: gateMessages,
                ledgerCount: existing.historyJSON.count) == .allowed {
            let verdict = Self.budgetInactiveVerdict(
                .restoreActive, bucket: bucket,
                budgetMs: budgetMs, maxTokens: maxTokens)
            traceLogger.trace(
                "[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=restore_active gate=inactive reason=conditional_restore_would_take_over")
            return verdict
        }

        guard
            let fullTokens = await Self.budgetRenderedTokens(
                chat: incoming,
                tools: toolSpecs,
                additionalContext: additionalContext,
                container: container)
        else {
            let verdict = Self.budgetInactiveVerdict(
                .estimateUnavailable, bucket: bucket,
                budgetMs: budgetMs, maxTokens: maxTokens)
            traceLogger.trace(
                "[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=estimate_unavailable gate=inactive reason=render_failed bucket=\(bucket)")
            return verdict
        }

        // Cold reconstruction turns consult the memory pool first; only boundaries that pass the adoption
        // gate (same namespace, ES identity word-for-word equality, chain hash reconciliation, bind authority)
        // count. Matched tokens reduce prefill proportionally; none found means 0, estimating full cold prefill.
        // Hot bucket does not stack: that prefix was already paid for by the live session; subtracting again
        // would double-deduct.
        let memoryMatched = bucket == "hot" ? 0 : memoryPoolCreditTokens(
            promptTokens: fullTokens,
            kvFingerprint: kvFingerprint,
            thinkingDisabled: thinkingDisabled,
            executionIdentity: executionKey.storageKey,
            authorityESStateID: executionKey.logicalBranchId)
        // Counting: cold = full rendered tokens, hot = delta not covered by live session. Memory pool deduction
        // is performed by the decision itself (the only subtraction in `decide`); here only the base is reported,
        // preventing mismatches where one estimate uses post-deduction and another pre-deduction.
        let tokens = bucket == "hot"
            ? max(1, fullTokens.count - cachedPrefixTokens)
            : fullTokens.count
        let digest = RequestBudgetDigest.of(
            tokens: fullTokens.map { Int32(truncatingIfNeeded: $0) },
            model: identity.model)
        let controller = RequestBudgetController.shared
        controller.rememberPromptDigest(requestID: requestId, digest: digest)
        let verdict = controller.decide(
            identity: identity,
            bucket: bucket,
            promptDigest: digest,
            tokens: tokens,
            budgetMs: budgetMs,
            maxTokens: maxTokens,
            memoryMatchedTokens: memoryMatched)
        // Structured record: the log line is for humans; the decision is for in-process consumers (acceptance/calibration).
        controller.recordVerdict(
            requestID: requestId, verdict: verdict,
            fullTokens: fullTokens.count, deltaTokens: tokens)
        // Routine admits are one line per request forever; anything else keeps the
        // default level. Verbose still restores every admit line verbatim.
        let budgetLine = budgetLogLine(
            requestId: requestId, verdict: verdict, fullTokens: fullTokens.count,
            deltaTokens: tokens)
        if verdict.kind == .admitWithinBudget {
            traceLogger.traceVerbose(budgetLine)
        } else {
            traceLogger.trace(budgetLine)
        }
        return verdict
    }

    /// Read-only pre-probe of the memory prefix pool, using the same adoption gate implementation
    /// (`PrefixMemoryPool.provenMatchTokenCount`): namespace, ES identity word-for-word equality, chain hash
    /// reconciliation, and `bindVerdict` authority must all pass. It does not clone, refresh `lastUsedAt`,
    /// or deauthorise: it reads authority with `peekBindAuthority`, so the consume point at the
    /// bind site is unchanged. Returns 0 if nothing found, and the gate estimates a full cold prefill
    /// and must never allow an attempt doomed to timeout just because a similar entry exists in the pool.
    private func memoryPoolCreditTokens(
        promptTokens: [Int],
        kvFingerprint: String?,
        thinkingDisabled: Bool,
        executionIdentity: String,
        authorityESStateID: String?
    ) -> Int {
        guard RuntimeTuning.prefixMemoryPoolEnabled, promptTokens.count > 1 else { return 0 }
        guard let namespace = NativeMLXPrefixPool.namespace(
            modelID: modelName(from: modelPath),
            kvFingerprint: kvFingerprint,
            thinkingDisabled: thinkingDisabled,
            engineIdentity: currentEngineIdentity())
        else { return 0 }
        let authority: ISKVBindAuthority.Lookup
        if let authorityESStateID {
            authority = NativeMLXPrefixPool.shared.peekBindAuthority(esStateID: authorityESStateID)
        } else {
            authority = .notGoverned
        }
        return PrefixMemoryPool.shared.provenMatchTokenCount(
            promptTokenIds: promptTokens,
            namespace: namespace,
            esStateID: executionIdentity,
            authority: authority
        ) ?? 0
    }

    private func budgetLogLine(
        requestId: String,
        verdict: RequestBudgetVerdict,
        fullTokens: Int,
        deltaTokens: Int
    ) -> String {
        var line =
            "[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=\(verdict.kind.wireName)" +
            " gate=\(verdict.gateWasActive ? "active" : "inactive")" +
            " bucket=\(verdict.bucket)" +
            " promptTokens=\(verdict.promptTokens)" +
            " renderedTokens=\(fullTokens) deltaTokens=\(deltaTokens)" +
            " budget=\(verdict.budgetMs)" +
            " prefillBudget=\(verdict.prefillBudgetMs)" +
            " estMs=\(verdict.estimatedPrefillMs)" +
            " samples=\(verdict.samples)"
        if let rate = verdict.rateTokPerSecond {
            line += String(format: " rate=%.1f", rate)
        }
        if !verdict.promptDigest.isEmpty {
            line += " digest=\(verdict.promptDigest.prefix(6))"
        }
        if verdict.cached {
            line += " cached=1"
        }
        if verdict.memoryMatchedTokens > 0 {
            line += " memMatched=\(verdict.memoryMatchedTokens)"
        }
        if let processed = verdict.priorProcessed, let total = verdict.priorTotal,
            let elapsed = verdict.priorElapsedMs {
            line += " priorAttempt=\(processed)/\(total)@\(elapsed)ms"
        }
        return line
    }

    public func generate(
        requestId: String = "internal-\(UUID().uuidString.prefix(8).lowercased())",
        agentId: String? = nil,
        sessionId: String = "default",
        logicalBranchId: String = "main",
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        onChunk: @escaping @Sendable (String) -> Void,
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void = { _ in }
    ) async throws -> GenerationResult {
        state.withLock { $0.lastActivity = Date() }
        // Tool-call echoes may arrive in later turns. Expire stale governance
        // observations before starting another generation, without clearing
        // still-live calls that are awaiting their external result.
        toolGovernance.pruneExpired()
        let toolChoice = config.toolChoice ?? ToolChoiceSelection(mode: .auto)
        let generationTools = Self.toolsForChoice(tools, selection: toolChoice)
        guard !toolChoice.requiresToolCall || !(generationTools?.isEmpty ?? true) else {
            throw RuntError.toolChoiceNotSatisfied(
                "\(toolChoice.wireName) requires a declared function tool")
        }
        // A request that lands inside the idle-suspend quiescence window
        // (.suspending) would be rejected as "not loaded" even though the
        // runtime resumes automatically a moment later. Wait out that short
        // window instead of failing the caller; a stopped runtime still fails
        // fast because its lifecycle never passes through .suspending.
        let suspendWaitDeadline = Date().addingTimeInterval(3)
        while state.withLock({ $0.lifecycle == .suspending }),
              Date() < suspendWaitDeadline {
            if Task.isCancelled { break }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        var reservationError: RuntError?
        state.withLock { state in
            guard SessionGenerationAdmission.allows(
                isRunning: state.isRunning,
                isSuspending: state.lifecycle == .suspending
            ) else {
                reservationError = .notLoaded
                return
            }
            guard state.activeRequestTasks[requestId] == nil,
                  !state.pendingRequestIds.contains(requestId) else {
                reservationError = .generationFailed("Duplicate request ID: \(requestId)")
                return
            }
            state.pendingRequestIds.insert(requestId)
        }
        if let reservationError {
            // Preserve the existing lineage contract: admission-time
            // notLoaded/duplicate failures are still failed executions.
            _ = try AgentExecutionKey.resolve(
                agentId: agentId,
                sessionId: sessionId,
                logicalBranchId: logicalBranchId
            )
            let executionId = UUID().uuidString.lowercased()
            lineage.begin(ExecutionRecord(
                executionId: String(executionId), requestId: requestId,
                agentId: agentId, sessionId: sessionId,
                logicalBranchId: logicalBranchId, status: .running,
                startedAt: Date()))
            lineage.end(executionId: String(executionId), status: .failed)
            throw reservationError
        }
        RuntimeStateReporter.shared.beginLocalInference(requestId)
        defer {
            RuntimeStateReporter.shared.endLocalInference(requestId)
            state.withLock {
                $0.pendingRequestIds.remove(requestId)
                $0.activeRequestTasks.removeValue(forKey: requestId)
                $0.lastActivity = Date()
            }
        }

        if let oversized = state.withLock({ $0.oversized }) {
            try OversizedRuntime.validateToolChoiceSupport(toolChoice, tools: generationTools)
            return try await oversized.handleGenerate(
                messages: messages, maxTokens: config.maxTokens, onChunk: onChunk
            )
        }
        // Loading weights and building kernels evaluates MLX work too: a device
        // or Metal failure here is the same class of fault as one during
        // generation.
        try await MLXErrorBoundary.run { try await ensureLoaded() }

        let executionKey = try AgentExecutionKey.resolve(
            agentId: agentId,
            sessionId: sessionId,
            logicalBranchId: logicalBranchId
        )
        // executionId keys Lineage and lifecycle terminal state; it emits no
        // [EXEC] begin tracepoint.
        let executionId = UUID().uuidString.lowercased()
        lineage.begin(ExecutionRecord(
            executionId: String(executionId), requestId: requestId,
            agentId: agentId, sessionId: sessionId,
            logicalBranchId: logicalBranchId, status: .running,
            startedAt: Date()))

        do {
        // Global generation serialization: constant gate key makes all generations across sessions single-threaded,
        // avoiding mlx lock contention during concurrent first compilation of qwen3_5_moe's dynamic compilation
        // architecture (sessions storage still uses real executionKey, only the mutex token is constant).
        let gateExecutionKey = try self.generationGateKey(for: executionKey)

        let gate = gateHolder.withLock { $0 }
        let task = Task<GenerationResult, Error> { [weak self] in
            guard let self else { throw RuntError.notLoaded }
            return try await gate.withExclusive(gateExecutionKey) {
                // QUEUED→RUNNING is set by the inference layer only after acquiring the generation gate,
                // keeping lifecycle status consistent with actual execution—requests in queue remain QUEUED.
                do {
                    try await RuntimeLifecycleCoordinator.shared.transition(
                        requestID: requestId,
                        to: .running
                    )
                } catch {
                    // If cancelled during queuing, conversion is invalid; treat as cancellation.
                    throw CancellationError()
                }
                return try await MLXErrorBoundary.run {
                    try await self.generateUsingChatSession(
                        requestId: requestId,
                        executionKey: executionKey,
                        executionId: executionId,
                        messages: messages,
                        tools: generationTools,
                        config: config,
                        onChunk: onChunk,
                        onToolCall: onToolCall
                    )
                }
            }
        }

        var registrationError: RuntError?
        state.withLock { state in
            guard state.isRunning else {
                registrationError = .notLoaded
                return
            }
            guard state.activeRequestTasks[requestId] == nil,
                  state.pendingRequestIds.contains(requestId) else {
                registrationError = .generationFailed("Duplicate request ID: \(requestId)")
                return
            }
            state.activeRequestTasks[requestId] = task
            state.pendingRequestIds.remove(requestId)
        }

        if let registrationError {
            task.cancel()
            throw registrationError
        }

        // The task is registered, so every exit from here is its teardown: note the
        // end before returning, after RELEASED on a cancel (traced as an invariant).
        defer { RuntimeLifecycleCoordinator.shared.noteRequestTaskEnded(requestID: requestId) }

        let result = try await withTaskCancellationHandler(
            operation: { try await task.value },
            onCancel: { task.cancel() }
        )
        lineage.end(executionId: String(executionId), status: .completed)
        return result
        } catch {
            let status: ExecutionStatus = error is CancellationError
                ? .cancelled : .failed
            lineage.end(executionId: String(executionId), status: status)
            throw error
        }
    }

    static nonisolated func diagnosticNormalizedMessages(
        sourceMessages: [JSONValue],
        incoming: [Chat.Message]
    ) -> [MessageSignatureDiagnostics.NormalizedMessage] {
        let objectMessages = sourceMessages.filter {
            if case .object = $0 { return true }
            return false
        }
        return incoming.enumerated().map { index, message in
            MessageSignatureDiagnostics.NormalizedMessage(
                role: message.role.rawValue,
                content: message.content,
                hasTool: message.tool != nil,
                sourceStructureSHA256: objectMessages.indices.contains(index)
                    ? MessageSignatureDiagnostics.sourceStructureSHA(objectMessages[index]) : nil)
        }
    }

    private func generateUsingChatSession(
        requestId: String,
        executionKey: AgentExecutionKey,
        executionId: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        onChunk: @escaping @Sendable (String) -> Void,
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void
    ) async throws -> GenerationResult {
        let diagnosticSourceMessages =
            MessageSignatureDiagnostics.enabled
            && MessageSignatureDiagnostics.isCurrentChatRequest(requestId)
            ? messages : nil
        var diagnosticReachedB5 = false
        var diagnosticRecordedB6 = false
        defer {
            if MessageSignatureDiagnostics.enabled,
               MessageSignatureDiagnostics.isCurrentChatRequest(requestId) {
                if !diagnosticReachedB5 {
                    MessageSignatureDiagnostics.recordMissing(
                        stage: "B5", requestID: requestId,
                        sessionID: MessageSignatureDiagnostics.diagnosticSessionID(executionKey.sessionId),
                        reason: "generation_exited_before_incoming", previousStage: "B4")
                }
                if !diagnosticRecordedB6 {
                    MessageSignatureDiagnostics.recordMissing(
                        stage: "B6", requestID: requestId,
                        sessionID: MessageSignatureDiagnostics.diagnosticSessionID(executionKey.sessionId),
                        reason: "generation_exited_before_metrics",
                        previousStage: diagnosticReachedB5 ? "B5" : "B4")
                }
            }
        }
        guard let container = state.withLock({ $0.modelContainer }) else {
            throw RuntError.notLoaded
        }
        // Configuration snapshot taken once per request; gate determination
        // and checkpoint save gate consume only the snapshot, preventing cross-timestamp mixing.
        let restorePolicy = ExecutionPolicy.ConditionalRestoreConfiguration.current()
        // The ES authority reads the value once within the function scope. Disk admission unbinds
        // it at the station; memory adoption (during engine prefill) must consume the same snapshot,
        // otherwise the second query gets `.notGoverned`—effectively self-admitting. Daily rounds without
        // registration yield `.notGoverned`.
        let bindLookup = NativeMLXPrefixPool.shared.peekBindAuthority(
            esStateID: executionKey.logicalBranchId)
        let toolChoice = config.toolChoice ?? ToolChoiceSelection(mode: .auto)

        // Inbound transcript normalization may rewrite the return shape; after that, it flows as var.
        var messages = messages
        var incoming = Self.makeChatMessages(messages)
        guard !incoming.isEmpty else {
            // Nothing was generated, so nothing can be attested as finished.
            return GenerationResult(text: "", usage: nil, completion: .unconfirmed)
        }

        let thinkingDisabled = config.disableThinking || baseConfig.disableThinking
        let kvSettings = config.kvCache ?? baseConfig.kvCache
        let kvConfiguration = try Self.makeKVCacheConfiguration(kvSettings)
        var params = GenerateParameters(
            maxTokens: config.maxTokens > 0 ? config.maxTokens : baseConfig.maxTokens,
            maxKVSize: RuntimeTuning.maxKVSize,
            temperature: config.temperature,
            topP: config.topP,
            topK: config.topK,
            minP: config.minP,
            repetitionPenalty: config.repeatPenalty,
            presencePenalty: config.presencePenalty
        )
        params.kvCache = kvConfiguration
        // Prefill progress visibility: a trace line every ≥16k tokens (engine pipeline via asyncEval,
        // value slightly ahead of GPU completion).
        let prefillLogged = Locked(0)
        // Actual prefill progress of a cancelled round: retry of the same payload uses this to judge that
        // this input cannot complete a run on this machine, rather than paying the cost anew each time.
        // startedAt records the time of the first progress callback: prefill duration must exclude
        // queuing/loading time, otherwise the projection of an unfinished round would count queue seconds
        // as prefill speed.
        let prefillProgress =
            Locked((processed: 0, total: 0, startedAt: Date?.none))
            params.prefill.progress = { processed, total in
                let startedAt = prefillProgress.value.startedAt ?? Date()
                prefillProgress.set((processed, total, startedAt))
                // 4096: with roll-forward delta approximately 12k, a mid-sequence zero heartbeat
                // can be misread as a hang; the threshold must be below the single-round delta magnitude.
                if processed == total || processed - prefillLogged.value >= 4096 {
                prefillLogged.set(processed)
                if processed >= total {
                    RuntimeTraceLogger.shared.trace("[MLX] prefill \(processed)/\(total)")
                } else {
                    RuntimeTraceLogger.shared.traceVerbose("[MLX] prefill \(processed)/\(total)")
                }
                if processed == total { self.observation.notePrefillTotal(total) }
            }
        }
        let toolSpecs = Self.makeToolSpecs(tools)
        let currentToolSchemaFingerprint = Self.toolSchemaFingerprint(tools)
        let additionalContext: [String: any Sendable]? = thinkingDisabled ? ["enable_thinking": false] : nil

        // CONTEXT SAFETY gate: byte shutter admits normal requests;
        // giant payloads are precisely checked via tokenizer—if lower bound exceeds context limit,
        // they are rejected. Otherwise, an over-context prompt enters doomed prefill,
        // leading to monotonic throughput degradation as KV grows.
        var contentTokenLowerBoundForSafety: Int? = nil
        if let budget = Self.contextSafetyBudget(
            config: config,
            base: baseConfig,
            contract: state.withLock({ $0.modelCapabilityContract })
        ) {
            let contentBytes = Self.contentByteDemand(messages: messages, tools: tools)
            if contentBytes > budget {
                let demand = await Self.contentTokenDemand(
                    messages: messages,
                    tools: tools,
                    container: container
                )
                contentTokenLowerBoundForSafety = demand
                if demand > budget {
                    // Storm first record keeps a full REJECT line;
                    // subsequent member records are suppressed, aggregated tail line from burstSuppressed closes out.
                    let burstMember = RejectBurstTracker.shared.noteReject(
                        key: executionKey.storageKey,
                        requestID: requestId,
                        demand: demand
                    )
                    if !burstMember {
                        traceLogger.trace(
                            "[CONTEXT SAFETY REJECT] demand=\(demand) budget=\(budget)" +
                            " contentBytes=\(contentBytes) action=require_L1_compaction"
                        )
                    }
                    throw NativeMLXValidationError.contextDemandExceeded(demand, budget)
                }
            }
        }

        // Immediately upon gate pass, flush any aggregated tail line of the reject storm for the same key, if present.
        RejectBurstTracker.shared.noteAdmitted(
            key: executionKey.storageKey
        )

        // Ownership transfer completes inside adoptLiveSession's critical section; this key is not subsequently rewritten.
        let mapKey = Self.sessionMapKey(
            storageKey: executionKey.storageKey,
            firstMessage: incoming.first.map { (role: $0.role.rawValue, content: $0.content) }
        )
        let existing = state.withLock { state -> (
            managed: ManagedSession,
            history: [Chat.Message],
            historyJSON: [JSONValue],
            kvFingerprint: String?
        )? in
            guard let managed = state.sessions[mapKey] else { return nil }
            return (
                managed: managed,
                history: managed.history,
                historyJSON: managed.historyJSON,
                kvFingerprint: managed.kvFingerprint
            )
        }
        var managed: ManagedSession
        var reusedSession = false
        // Route B prefix pool hit round: this session's representation comes from the shared pool snapshot (already reconciled),
        // so roll-forward does not need to perform conditional restore on it.
        var poolRestoredTurn = false
        /// For a reuse miss, this round forks the rewritten prefix onto the warm session;
        /// the engine's token-LCP policy trims (if trimmable) or internally rebuilds (for GDN models).
        var trimForkedTurn = false
        /// Ownership transfer: this round took over a live shard from another request-level identity key (transfer, not shared alias).
        /// On cancel, evict this round's shard together with same-origin aliases.
        var adoptedForeignShard = false

        let kvFingerprint = kvSettings.map { String(describing: $0) }

        if let existing,
           incoming.count > existing.history.count,
           existing.kvFingerprint == kvFingerprint,
           Self.isPrefix(existing.history, of: incoming) {
            managed = existing.managed
            state.withLock { state in
                if let current = state.sessions[mapKey], current === existing.managed {
                    current.lastActivity = Date()
                }
            }
            reusedSession = true
            // Inbound transcript tool echo normalization aligns the client-returned
            // tool turn shape (split text position, call position, re-serialized
            // parameters) to the ledger's authoritative shape, so the delta is purely
            // new messages and the engine never re-renders generated regions for
            // reconciliation.
            let echoNormalization = Self.normalizeToolEcho(
                messages, against: existing.historyJSON)
            if echoNormalization.changed {
                traceLogger.trace(
                    "[MLX] toolEchoNormalize key=\(executionKey.traceKey)" +
                    " merged=\(echoNormalization.mergedPairs)" +
                    " replaced=\(echoNormalization.replacedCalls)")
                messages = echoNormalization.messages
                incoming = Self.makeChatMessages(messages)
            }
        } else {
            // Reuse failure criteria: when prefix=false, the prefixMismatch above provides details;
            // count or fingerprint failures would otherwise be silent, but retry cold prefill timing (~600s)
            // sits just above the client reconnect threshold and must be observable.
            if let existing {
                let countOk = incoming.count > existing.history.count
                let fpOk = existing.kvFingerprint == kvFingerprint
                let prefixOk = Self.isPrefix(existing.history, of: incoming)
                if !countOk || !fpOk || !prefixOk {
                    traceLogger.trace(
                        "[MLX] reuseMiss count=\(countOk) fp=\(fpOk) prefix=\(prefixOk)" +
                        " history=\(existing.history.count) incoming=\(incoming.count)" +
                        " fpHistory=\(existing.kvFingerprint ?? "-") fpIncoming=\(kvFingerprint ?? "-")"
                    )
                    observation.noteReuseMiss()
                }
            }
            if let existing,
               incoming.count > existing.history.count,
               let mismatch = Self.firstPrefixMismatch(existing.history, of: incoming) {
                let historyMessage = existing.history[mismatch]
                let incomingMessage = incoming[mismatch]
                traceLogger.trace(
                    "[MLX] prefixMismatch index=\(mismatch) role=\(incomingMessage.role.rawValue)" +
                    " historyTool=\(historyMessage.tool != nil) incomingTool=\(incomingMessage.tool != nil)" +
                    " history=\(existing.history.count) incoming=\(incoming.count)"
                )
                traceLogger.trace(
                    Self.prefixDiffLine(
                        index: mismatch,
                        stored: historyMessage,
                        incoming: incomingMessage
                    )
                )
                observation.notePrefixMismatch()
            }
            // Route B prefix pool: before cold rebuild, first check the cross-session shared pool.
            // A hit restores via cacheLoad the same shape (snapshot KV + delta contract),
            // paying only for its own tail—47.6s cold tax becomes snapshot load + delta prefill.
            var poolRestored: ManagedSession?
            let engineIdentity = currentEngineIdentity()
            var poolAdmission = NativeMLXPrefixPool.shared.admit(
                modelID: modelName(from: modelPath),
                kvFingerprint: kvFingerprint,
                thinkingDisabled: thinkingDisabled,
                engineIdentity: engineIdentity,
                incoming: incoming.map { (role: $0.role.rawValue, content: $0.content) }
            )
            // Pre-authority: this edge is only gated when continuation admission occurs.
            // The ungoverned (daily) path preserves byte-identical behavior before pre-authority;
            // rejection means IS has not settled this prefix boundary for this ES, so fall back to cold prefill—
            // the representation existing on disk does not grant reuse permission.
            if let candidate = poolAdmission {
                let bindGate = NativeMLXPrefixPool.shared.checkBindAuthority(
                    esStateID: executionKey.logicalBranchId,
                    modelID: modelName(from: modelPath),
                    kvFingerprint: kvFingerprint,
                    thinkingDisabled: thinkingDisabled,
                    entry: candidate.entry,
                    engineIdentity: engineIdentity
                )
                if !bindGate.permitsBind {
                    traceLogger.trace(
                        "[MLX] isKvBindRejected reason=\(bindGate.rejectionReason ?? "kv_binding_blocked")"
                            + " messages=\(candidate.entry.tokenCount / PrefixMessageChain.wordsPerMessage)"
                            + " key=\(executionKey.traceKey)"
                    )
                    observation.noteISKVBindRejected()
                    poolAdmission = nil
                }
            }
            if let poolAdmission {
                do {
                    let snapshot = try await NativeMLXPrefixPool.shared.load(poolAdmission)
                    guard let coveredMessages = PrefixMessageChain.messageCount(
                        forWordCount: poolAdmission.entry.tokenCount
                    ) else { throw PoolMessageBoundaryUnspecified() }
                    let session = ChatSession(
                        container,
                        cache: snapshot.cache,
                        state: snapshot.state,
                        generateParameters: params,
                        additionalContext: additionalContext
                    )
                    let restored = ManagedSession(
                        session: session,
                        history: Array(incoming.prefix(coveredMessages)),
                        historyJSON: Array(messages.prefix(coveredMessages)),
                        kvFingerprint: kvFingerprint,
                        isRestoredSnapshot: true,
                        thinkingDisabled: thinkingDisabled
                    )
                    restored.executionKey = executionKey
                    restored.inFlightRequestId = requestId
                    state.withLock { $0.sessions[mapKey] = restored }
                    poolRestored = restored
                    // FORK-3 step-9: the child binds the SAME RepresentationRef
                    // the exporting parent bound — zero re-materialization is
                    // structural (the registry has no store parameter).
                    guard let poolNamespace = NativeMLXPrefixPool.namespace(
                        modelID: modelName(from: modelPath),
                        kvFingerprint: kvFingerprint,
                        thinkingDisabled: thinkingDisabled,
                        engineIdentity: engineIdentity)
                    else {
                        // namespace is nil means engineIdentity was not specified—should never reach here
                        // (admit already rejected with the same guard). Sibling paths all use guard/return,
                        // so here must not be an explosion either: take the same failure accounting
                        // as poolBindFailed.
                        throw PoolNamespaceUnspecified()
                    }
                    let boundRef = NativeMLXPrefixPool.representationRef(
                        namespace: poolNamespace,
                        boundaryHash: poolAdmission.entry.boundaryHash,
                        boundLength: poolAdmission.entry.tokenCount,
                        contentDigest: poolAdmission.entry.contentDigest)
                    let childBinding = NativeMLXPrefixPool.shared.bindings.bind(
                        executionID: executionKey.storageKey,
                        runtimeAddress: "live:\(executionKey.storageKey)",
                        ref: boundRef)
                    traceLogger.trace(
                        "[MLX] poolBind messages=\(coveredMessages) delta=\(incoming.count - coveredMessages)"
                            + " bindingGen=\(childBinding.generation)"
                            + " refHash=\(String(poolAdmission.entry.boundaryHash, radix: 16))"
                    )
                    NativeMLXPrefixPool.shared.note(
                        .bind, session: executionKey.storageKey,
                        tokens: poolAdmission.entry.tokenCount,
                        messages: coveredMessages)
                    observation.notePoolBindHit()
                } catch {
                    // Loud failure already self-healed in the adapter (entry removed);
                    // this round falls back to cold path, never silently continuing on an unreconciled representation.
                    NativeMLXPrefixPool.shared.note(
                        .bindFailed, session: executionKey.storageKey,
                        detail: error.localizedDescription)
                    traceLogger.trace(
                        "[MLX] poolBindFailed err=\(error.localizedDescription)")
                    observation.notePoolBindFailed()
                }
            }
            if let restored = poolRestored {
                managed = restored
                reusedSession = true
                poolRestoredTurn = true
            } else if existing == nil,
                      AgentExecutionKey.isRequestScopedSession(executionKey.storageKey),
                      let adopted = adoptLiveSession(
                        incoming: incoming,
                        kvFingerprint: kvFingerprint,
                        thinkingDisabled: thinkingDisabled,
                        owner: executionKey,
                        ownerKey: mapKey,
                        requestId: requestId) {
                // Cross-request live session continuation: when the client carries a new
                // request-level sessionId each round and the transcript appends
                // incrementally, a compatible shard from another request within the same
                // process can be adopted — this round pays only the delta instead of a
                // repeated cold prefill. Compatibility criteria live entirely in
                // SessionAdoption (same agent scope, strict prefix, kv fingerprint,
                // thinking config, not in-flight, request-level shard only); any failure
                // falls to the cold path below. Placed after the pool query: the pool is
                // off by default and never decides product behaviour, and when it is
                // enabled its precedence is preserved rather than shadowed here.
                //
                // Claim completes the ownership transfer (inside adoptLiveSession's lock):
                // the shard is detached from the original request key and registered under
                // this round's mapKey; the execution identity is rebound to this round's
                // request. Thereafter write-back, in-flight marking and cancel eviction all
                // hit this key. An original request replaying a shorter transcript fails
                // `historyCount < incomingCount`, so it is not adopted and falls to the
                // cold path — the branch advanced here never writes back into the original
                // request's mapping.
                managed = adopted.session
                reusedSession = true
                adoptedForeignShard = true
                let fromTail = adopted.fromKey.split(separator: "#").first?
                    .split(separator: "-").last.map { String($0.suffix(6)) }
                    ?? String(adopted.fromKey.suffix(6))
                traceLogger.trace(
                    "[MLX] sessionAdopt key=\(executionKey.traceKey)" +
                    " from=\(fromTail) own=transfer" +
                    " history=\(adopted.session.history.count)" +
                    " incoming=\(incoming.count)" +
                    " delta=\(incoming.count - adopted.session.history.count)"
                )
                observation.noteSessionAdopt()
            } else if RuntimeTuning.trimReuseEnabled,
                      let existing,
                      existing.kvFingerprint == kvFingerprint {
                // A message-level prefix gate failure (rewrite frontier replacement, or
                // a compaction that shrinks the transcript) must not discard warm KV
                // for a cold rebuild: the warm session is forked onto the rewritten
                // transcript instead. The engine's PromptCacheReusePolicy uses token-LCP
                // to decide — a cache that supports trimming (full attention) trims to
                // the common prefix and prefills only the divergent tail, while GDN
                // models (maxTrimCount=0) rebuild internally. For media or no-transcript
                // states the fork falls back to the .history cold path. The model family
                // is never hardcoded here: maxTrimCount is the engine's own gate. The
                // gate also does not require incoming.count > existing.history.count,
                // because compaction replaces old turns with a brief and shrinks the
                // count; count=false falls to cold rebuild.
                // fork+token-LCP holds for both growth and shrinkage.
                managed = await forkWarmDonor(
                    existing.managed.session, incoming: incoming, messages: messages,
                    mapKey: mapKey, executionKey: executionKey, requestId: requestId,
                    kvFingerprint: kvFingerprint, thinkingDisabled: thinkingDisabled)
                reusedSession = true
                trimForkedTurn = true
                observation.noteTrimFork()
                traceLogger.trace(
                    "[MLX] trimFork key=\(executionKey.traceKey)" +
                    " history=\(incoming.count - 1) incoming=\(incoming.count)" +
                    " warmHistory=\(existing.history.count)")
            } else if RuntimeTuning.trimReuseEnabled,
                      existing == nil,
                      AgentExecutionKey.isRequestScopedSession(executionKey.storageKey),
                      let donor = takeTrimForkDonor(
                        incoming: incoming,
                        kvFingerprint: kvFingerprint,
                        thinkingDisabled: thinkingDisabled,
                        owner: executionKey,
                        ownerKey: mapKey,
                        requestId: requestId) {
                // Cross-request fallback for history-less clients: such clients rewrite the full transcript
                // each round and carry a new request-level key, so adoption always notShorter and same-key fallback
                // has no existing session. Select the most recently active metadata-compatible shard whose first message
                // (client system shard) is byte-identical; fork it to this round's transcript; the engine token-LCP
                // decides trim or rebuild, and GDN (maxTrimCount=0) behaves identically to cold rebuild.
                // The first-message gate prevents different clients from borrowing each other's representations.
                // SIMIGO_TRIM_REUSE gate: when off, this branch is never entered; default behavior remains byte-identical.
                let warmHistory = donor.session.history.count
                managed = await forkWarmDonor(
                    donor.session.session, incoming: incoming, messages: messages,
                    mapKey: mapKey, executionKey: executionKey, requestId: requestId,
                    kvFingerprint: kvFingerprint, thinkingDisabled: thinkingDisabled)
                reusedSession = true
                trimForkedTurn = true
                observation.noteTrimFork()
                let fromTail = donor.fromKey.split(separator: "#").first?
                    .split(separator: "-").last.map { String($0.suffix(6)) }
                    ?? String(donor.fromKey.suffix(6))
                traceLogger.trace(
                    "[MLX] trimFork key=\(executionKey.traceKey)" +
                    " from=\(fromTail)" +
                    " history=\(incoming.count - 1) incoming=\(incoming.count)" +
                    " warmHistory=\(warmHistory) note=cross-request donor")
            } else {
                let history = Array(incoming.dropLast())
                let session = ChatSession(
                    container,
                    history: history,
                    generateParameters: params,
                    additionalContext: additionalContext,
                    tools: toolSpecs
                )
                managed = ManagedSession(
                    session: session,
                    history: history,
                    historyJSON: Array(messages.dropLast()),
                    kvFingerprint: kvFingerprint,
                    thinkingDisabled: thinkingDisabled
                )
                managed.executionKey = executionKey
                managed.inFlightRequestId = requestId
                reusedSession = false
                observation.noteColdRebuild()
                state.withLock { $0.sessions[mapKey] = managed }
                let baseMapKey = Self.baseSessionMapKey(
                    storageKey: executionKey.storageKey)
                if mapKey != baseMapKey {
                    // Display only the shard marker/fingerprint, never the
                    // encoded internal map-key body or the full storage key.
                    traceLogger.trace(
                        "[MLX] sessionClientSplit key=\(executionKey.traceKey)" +
                        "\(String(mapKey.dropFirst(baseMapKey.count)))" +
                        " note=system-prompt client shard"
                    )
                }
            }
        }

        // Claim the selected live session BEFORE Phase B, LRU/admission work, and
        // any generation-side cache access. New and pool-restored sessions are marked
        // before insertion; adopted sessions are marked during their atomic transfer.
        // Existing sessions are claimed under the same lock used by final eviction.
        // If this request lost the race and the map no longer points to this object,
        // fail closed instead of continuing on a detached ChatSession.
        let sessionClaimed = state.withLock { state -> Bool in
            guard let live = state.sessions[mapKey], live === managed else { return false }
            guard live.inFlightRequestId == nil || live.inFlightRequestId == requestId else {
                return false
            }
            live.inFlightRequestId = requestId
            return true
        }
        guard sessionClaimed else {
            throw RuntError.generationFailed(
                "session changed or is already in flight before generation claim")
        }
        defer {
            state.withLock { state in
                if let current = state.sessions[mapKey],
                   current.inFlightRequestId == requestId {
                    current.inFlightRequestId = nil
                }
            }
        }

        // Phase B roll-forward: when the ledger tail assistant contains multi-key tool_calls,
        // the next round's full template re-render may cause key-order divergence (TodoWrite family),
        // so same-key checkpoint restore enters fragment-continuation (raw-cache lacks a ledger,
        // so no comparison, thus no divergence). False-positive cost = loadSessionCache 0.01s;
        // false-negative cost = divergence tax 300-490s. Restore failure/incompatible falls back
        // to live session continuation. Conditional Restore adds a delta-size gate before triggering:
        // only small-delta rounds (based on fork sample: divergence always at tail, rebuild 170-248 vs
        // restored state 94-139 tok/s, so delta < 0.8×full always wins; large delta falls back to extend).
        var rolledForward = false
        // Hedge‑skip is only evaluated on turns that would trigger a restore
        // (reused session + tool tail). When the env flag is off, the check
        // is constant false, preserving byte‑identical behavior.
        let restoreRiskFires = RuntimeTuning.branchCheckpointsEnabled
            && reusedSession && !poolRestoredTurn && !trimForkedTurn
            && ExecutionPolicy.rollforwardRisk(lastJSON: managed.historyJSON.last)
        let hedgeSkip = restoreRiskFires
            && RuntimeTuning.expHedgeSkipEnabled
            && managed.lastCompletionMode == "extend"
            && (managed.lastCompletionCacheEff ?? 0) >= RuntimeTuning.expHedgeSkipThreshold
        if hedgeSkip {
            traceLogger.trace(
                "[MLX] action=hedgeSkip key=\(executionKey.traceKey)"
                + " lastMode=\(managed.lastCompletionMode ?? "-")"
                + " lastEff=\(managed.lastCompletionCacheEff.map { String(format: "%.2f", $0) } ?? "-")"
                + " threshold=\(RuntimeTuning.expHedgeSkipThreshold)")
        }
        if restoreRiskFires, !hedgeSkip {
            switch ExecutionPolicy.conditionalRestoreGate(
                configuration: restorePolicy,
                incoming: messages,
                ledgerCount: managed.historyJSON.count) {
            case .skipDisabled:
                break
            case .skipDeltaTooLarge(let estimate):
                traceLogger.trace(
                    "[MLX] action=rollforwardSkip key=\(executionKey.traceKey)"
                    + " reason=deltaTooLarge deltaTokensEst=\(estimate)")
            case .allowed:
                rollforward: do {
                let (restored, meta) = try await performLoad(
                    key: executionKey.storageKey, traceKey: executionKey.traceKey,
                    container: container, config: config, baseConfig: baseConfig,
                    directory: Self.defaultBranchCheckpointStore(), modelPath: modelPath)
                restored.executionKey = executionKey
                restored.inFlightRequestId = requestId
                // KV configuration fingerprint verification: checkpointed KV
                // state belongs to the configuration at save time. Fingerprint
                // mismatch means the restored state is stale for the current
                // configuration and must be discarded.
                guard restored.kvFingerprint == kvFingerprint else {
                    traceLogger.trace(
                        "[MLX] action=rollforwardSkip key=\(executionKey.traceKey)"
                        + " reason=kvFingerprintMismatch")
                    break rollforward
                }
                guard ExecutionPolicy.rollforwardCompatible(incoming: messages,
                                                 restoredHistory: meta.history) else {
                    // Production telemetry carries only the first divergence summary
                    // for field attribution; full diff lines (rollforwardDiffLine)
                    // stay in the research harness to avoid per‑turn trace bloat.
                    traceLogger.trace(
                        "[MLX] action=rollforwardSkip key=\(executionKey.traceKey)"
                            + " reason=checkpointStale "
                            + ExecutionPolicy.rollforwardFirstDiffSummary(
                                incoming: messages, restoredHistory: meta.history))
                    break rollforward
                }
                // Atomic replacement with identity guard: the restored session
                // may proceed only if it was successfully placed into the pool;
                // if the pool has replaced it with a different object, the
                // restore must be discarded. Otherwise generation runs on a
                // detached session, and writeback plus checkpoint would land
                // on an out‑of‑pool object.
                var replaced = false
                state.withLock {
                    if let live = $0.sessions[mapKey],
                       live === managed,
                       live.inFlightRequestId == requestId {
                        $0.sessions[mapKey] = restored
                        replaced = true
                    }
                }
                guard replaced else {
                    traceLogger.trace(
                        "[MLX] action=rollforwardSkip key=\(executionKey.traceKey)"
                        + " reason=sessionReplaced")
                    break rollforward
                }
                managed = restored
                rolledForward = true
                // Trace records dual estimates (log‑only, for gate calibration):
                // chars ÷ 4 underestimates CJK; a CJK‑aware metric is
                // recorded in parallel. Once enough real samples accumulate,
                // the gate and threshold are recalibrated together.
                let estAscii = ExecutionPolicy.estimateDeltaTokens(
                    incoming: messages, ledgerCount: managed.historyJSON.count)
                let estCJK = ExecutionPolicy.estimateDeltaTokensCJK(
                    incoming: messages, ledgerCount: managed.historyJSON.count)
                traceLogger.trace(
                    "[MLX] action=rollforward key=\(executionKey.traceKey)"
                    + " history=\(meta.history.count)"
                    + " deltaTokensEst=\(estAscii) deltaTokensCJK=\(estCJK)")
            } catch {
                traceLogger.trace(
                    "[MLX] action=rollforwardFailed key=\(executionKey.traceKey)"
                    + " err=\(error.localizedDescription)")
            }
            }
        }

        // Session LRU eviction on count and memory dimensions, followed by
        // warm‑session snapshot recording (calibration observation for
        // warmTokenBudget). Production noise reduction: admission rows are
        // emitted only on eviction or rollforward turns—the `rf=` field is
        // the payload for prefill_stats.py no‑mode detection; rollforward
        // and eviction turns retain the full row unchanged.
        let admission = await evictSessionsIfNeeded(keeping: mapKey)
        if admission.evicted > 0 || rolledForward {
            traceLogger.trace(
                "[MLX] admission warmSessions=\(admission.warmSessions)" +
                " warmTokens=\(admission.warmTokens)" +
                " swap=" + (RuntimeTuning.swapUsedBytes()
                    .map { String(format: "%.1fGB", Double($0) / Double(RuntimeTuning.gibibyte)) } ?? "n/a") +
                " evicted=\(admission.evicted) freedTokens=\(admission.evictedTokens)"
                + " rf=\(rolledForward ? 1 : 0)"
            )
        }

        let delta: [Chat.Message]
        if reusedSession {
            delta = Array(incoming.dropFirst(managed.history.count))
        } else {
            delta = incoming.last.map { [$0] } ?? []
        }

        guard !delta.isEmpty else {
            return GenerationResult(text: "", usage: nil, completion: .unconfirmed)
        }

        // Identity of the adopted turn is rebound inside the transfer
        // critical section of adoptLiveSession; lineage and durable writes
        // continue to use per‑request executionId, keeping identities
        // separate.
        state.withLock { state in
            if let current = state.sessions[mapKey], current === managed {
                current.executionKey = executionKey
            }
        }

        // function_call_output ingestion: only new tool messages from the
        // current turn are observed. Historical results were already observed
        // on first arrival; replaying them would flood the trace with
        // unknown_tc noise. New messages matching a dispatched invocation
        // become TOOL_RESULT (observed external execution result); misses,
        // duplicates, or invalid states become anomaly (never fake success).
        let newMessageStart = reusedSession
            ? managed.historyJSON.count
            : max(messages.count - 1, 0)

        let cacheTokensBefore = await managed.session.cacheProgress()?.main

        // Prefill step size is selected based on the final context size of
        // the turn (see RuntimeTuning for tier benchmarks).
        // GenerateParameters is a value type; stepSize must be chosen
        // before assignment to managed.session, otherwise the tier selection
        // has no effect.
        // For warm sessions, the cache prefix length uses the engine‑measured
        // token count; for cold sessions, it is estimated from the full
        // message body.
        let incomingDeltaMessages = Array(messages.dropFirst(newMessageStart))
        let usesMeasuredCachedPrefix =
            reusedSession
            && cacheTokensBefore != nil
            && managed.toolSchemaFingerprint == currentToolSchemaFingerprint
        let estimateMessages = usesMeasuredCachedPrefix ? incomingDeltaMessages : messages
        let estimateTools = usesMeasuredCachedPrefix ? nil : tools
        let incomingBytes = Self.contentByteDemand(
            messages: estimateMessages, tools: estimateTools)
        let cachedPrefixTokens = usesMeasuredCachedPrefix
            ? max(0, cacheTokensBefore ?? 0) : 0
        let roughContextEstimate = cachedPrefixTokens + incomingBytes / 4
        let maximumContentTokenUpperBound = cachedPrefixTokens + incomingBytes

        var tokenizedIncomingContentLowerBound: Int?
        if Self.shouldRefinePrefillContextEstimate(
            roughContextTokens: roughContextEstimate,
            maximumContentTokenUpperBound: maximumContentTokenUpperBound
        ) {
            if !usesMeasuredCachedPrefix, let contentTokenLowerBoundForSafety {
                // The context-safety gate already paid for this content-token
                // count. Reuse it rather than tokenizing the same full prompt twice.
                tokenizedIncomingContentLowerBound = contentTokenLowerBoundForSafety
            } else {
                tokenizedIncomingContentLowerBound = await Self.contentTokenDemand(
                    messages: estimateMessages,
                    tools: estimateTools,
                    container: container
                )
            }
        }
        let contextEstimate = Self.refinedPrefillContextEstimate(
            roughContextTokens: roughContextEstimate,
            cacheTokensBefore: cacheTokensBefore,
            tokenizedIncomingContentLowerBound: tokenizedIncomingContentLowerBound,
            cachedPrefixIsMeasured: usesMeasuredCachedPrefix
        )
        // A warm session already holds `cachedPrefixTokens` in KV; only the
        // remainder is prefilled, so the step follows the work, not the depth.
        let prefillTokens = max(0, contextEstimate - cachedPrefixTokens)
        params.prefill.stepSize = RuntimeTuning.prefillStepSize(
            prefillTokens: prefillTokens
        )
        // rebuild visibility: selecting the tier declares the turn's
        // expectation—when combined with a turn‑end cacheEff=0.00, this
        // provides a complete evidence chain for a render‑fork rebuild.
        let estimateSource: String
        if tokenizedIncomingContentLowerBound == nil {
            estimateSource = "bytes4"
        } else if contextEstimate == roughContextEstimate {
            estimateSource = "content-lower-bound-confirmed"
        } else {
            estimateSource = "content-lower-bound-adjusted"
        }
        traceLogger.trace(
            "[MLX] prefillStep=\(params.prefill.stepSize.map(String.init) ?? "512")"
                + " work=\(prefillTokens) est=\(contextEstimate) rough=\(roughContextEstimate)"
                + " source=\(estimateSource) reuse=\(reusedSession)"
        )
        Self.tracePromptComposition(messages: messages, tools: tools, requestId: requestId)
        if MessageSignatureDiagnostics.enabled,
           MessageSignatureDiagnostics.isCurrentChatRequest(requestId) {
            diagnosticReachedB5 = true
            let route = poolRestoredTurn ? "prefix_pool"
                : adoptedForeignShard ? "session_adopt"
                : trimForkedTurn ? "trim_fork"
                : reusedSession ? "prefix_extend" : "cold_rebuild"
            let mismatchIndex = existing.flatMap {
                Self.firstPrefixMismatch($0.history, of: incoming)
            }
            let sourceMessages = diagnosticSourceMessages ?? messages
            let normalized = Self.diagnosticNormalizedMessages(
                sourceMessages: sourceMessages, incoming: incoming)
            var fields: [String: Any] = [
                "route": route,
                "reused_session": reusedSession,
                "history_message_count": existing?.history.count as Any? ?? NSNull(),
                "input_message_count": sourceMessages.count,
                "normalization_dropped_count": sourceMessages.count - incoming.count,
                "prefix_mismatch_index": mismatchIndex as Any? ?? NSNull(),
                "tool_schema_sha256": currentToolSchemaFingerprint,
                "tool_count": tools?.count ?? 0,
                "cache_tokens_before": cacheTokensBefore as Any? ?? NSNull(),
            ]
            if let existing {
                fields["kv_fingerprint_match"] = existing.kvFingerprint == kvFingerprint
            } else {
                fields["kv_fingerprint_match"] = NSNull()
            }
            MessageSignatureDiagnostics.recordNormalized(
                requestID: requestId,
                sessionID: executionKey.sessionId,
                messages: normalized,
                previousMessages: sourceMessages,
                fields: fields)
        }
        // The probe may skip recording during suspend/resume windows
        // (early return on model_not_loaded). The generate side backfills
        // the recording so that orphan displacement has a comparison basis.
        // Only recorded when missing; normal turns (probe already recorded)
        // skip. Without this, warm‑orphan digest is always nil, and same‑
        // question retries are killed immediately by the fail‑safe. The
        // fingerprint matches the probe exactly: same render function +
        // same model identity → identical retry digest.
        if RequestBudgetController.shared.promptDigest(requestID: requestId) == nil,
           let identity = budgetIdentity(thinkingDisabled: thinkingDisabled),
           let renderedTokens = await Self.budgetRenderedTokens(
                chat: incoming, tools: toolSpecs,
                additionalContext: additionalContext, container: container) {
            RequestBudgetController.shared.rememberPromptDigest(
                requestID: requestId,
                digest: RequestBudgetDigest.of(
                    tokens: renderedTokens.map { Int32(truncatingIfNeeded: $0) },
                    model: identity.model))
        }

        managed.session.generateParameters = params
        managed.session.tools = toolSpecs
        managed.session.additionalContext = additionalContext

        for value in messages.dropFirst(newMessageStart) {
            guard case .object(let obj) = value,
                  (obj["role"]?.string ?? "").lowercased() == "tool",
                  let toolCallId = obj["tool_call_id"]?.string else { continue }
            let size = obj["content"]?.messageText.utf8.count
            toolGovernance.resultObserved(
                requestId: requestId,
                generationId: requestId,
                toolCallId: toolCallId,
                sizeBytes: size
            )
        }

        let streamStart = Date()
        var ttft: TimeInterval?

        var completedText = ""
        var toolCalls: [ToolCall] = []
        let filter = StreamTokenFilter(disableThinking: thinkingDisabled)
        var tokensPerSecond: Double?
        var promptTokens: Int?
        var generationTokens: Int?
        var promptSeconds: Double?
        var cachedPromptTokens: Int?
        var cacheEfficiency: Double?
        // The physical reuse path the engine actually executed this turn
        // (extend / extend‑main / exact‑n1 / rewind / fork‑no‑rewind /
        // rebuild / cold). Together with cacheHitTokens/promptTokens and
        // mode, this expresses the continuous hit‑rate semantics.
        var cacheReuseMode: String?
        // In fork‑no‑rewind, the fork point expressed as the longest common
        // prefix between the rendered prompt and the ledger, divided by
        // ledger length (in engine token space). It pinpoints the GDN
        // rebuild location.
        var cacheForkCommon: Int?
        var cacheForkLedger: Int?
        // Decoding visibility diagnostics: raw stream output vs. filtered
        // output. When rawB is large but emitB=0, the model is in long
        // thinking mode and the output is swallowed entirely—clients
        // experience hundreds of seconds of zero‑event silence.
        var rawEventCount = 0
        var rawChunkBytes = 0
        var emittedChunkBytes = 0
        // T‑1 is the engine's only witness of termination. The vendor
        // provides it only in info events; absence of the event means
        // absence of evidence—must not assume natural end, otherwise a
        // partial answer cut by budget would be declared complete.
        var stopReason: GenerateStopReason?

        // ES continuation authorization context: identity of the memory
        // prefix representation adopted this turn. The hook inside the
        // engine's `.prefillAll` strategy reads it; the entry is adopted
        // only when the ES identity matches exactly—no memory‑pool bypass
        // of permission checks. `bindLookup` is the same IS authority read
        // at function entry (the disk bind site may have retired it; it
        // must not be re‑queried here). Under managed continuation, memory
        // adoption and disk admission compare against the same digest.
        PrefixMemoryPool.shared.setAdoptionContext(
            executionKey.storageKey, authority: bindLookup)

        // The stream can mutate the vendor KV before it completes. Invalidate
        // the prior schema proof before entering it; cancellation/error paths may
        // retain a proven prefix, but must never leave the old schema identity on it.
        state.withLock {
            if let current = $0.sessions[mapKey], current === managed {
                current.toolSchemaFingerprint = Self.toolSchemaFingerprintAfterGenerationAttempt(
                    currentFingerprint: currentToolSchemaFingerprint, completed: false)
            }
        }

        for try await generation in managed.session.streamDetails(to: delta) {
            switch generation {
            case .chunk(let text):
                rawEventCount += 1
                rawChunkBytes += text.utf8.count
                ttft = ttft ?? Date().timeIntervalSince(streamStart)
                filter.feed(text) { chunk in
                    emittedChunkBytes += chunk.utf8.count
                    completedText.append(chunk)
                    onChunk(chunk)
                }
            case .toolCall(let call):
                rawEventCount += 1
                ttft = ttft ?? Date().timeIntervalSince(streamStart)
                let normalizedCall = ToolCall(
                    function: call.function,
                    id: call.id ?? UUID().uuidString
                )
                toolCalls.append(normalizedCall)

                let callId = normalizedCall.id ?? ""
                // encode‑once: a single JSONEncoder call per arguments.
                // The string form is used for the governance ledger; the
                // Data form is used for structured decoding. Deterministic
                // encoding ensures the two derivation paths produce
                // byte‑identical output.
                let argumentsData = try? JSONEncoder().encode(normalizedCall.function.arguments)
                let argumentsRaw = argumentsData.flatMap { String(data: $0, encoding: .utf8) }
                let decodedArguments = Self.decodeToolArguments(argumentsData)
                let arguments = decodedArguments ?? [:]

                // P1-3 ①: REQUESTED → VALIDATED; invalid → REJECTED(invalid_arguments).
                // Empty JSON objects are valid argument objects; only a failed
                // object decode is rejected. An empty dictionary is not failure.
                toolGovernance.requested(
                    requestId: requestId,
                    generationId: requestId,
                    toolCallId: callId,
                    tool: normalizedCall.function.name,
                    argumentsRaw: argumentsRaw
                )
                let argumentsValid = decodedArguments != nil
                if argumentsValid {
                    toolGovernance.validated(
                        requestId: requestId,
                        generationId: requestId,
                        toolCallId: callId
                    )
                } else {
                    toolGovernance.rejected(
                        requestId: requestId,
                        generationId: requestId,
                        toolCallId: callId,
                        code: .invalidArguments,
                        message: "arguments is not a JSON object"
                    )
                }

                if !toolChoice.permitsToolCall {
                    toolGovernance.rejected(
                        requestId: requestId,
                        generationId: requestId,
                        toolCallId: callId,
                        code: .policyDenied,
                        message: "tool_choice=none forbids tool calls"
                    )
                } else if argumentsValid {
                    onToolCall(
                        ParsedToolCall(
                            id: normalizedCall.id ?? "",
                            name: normalizedCall.function.name,
                            arguments: arguments
                        )
                    )
                }
            case .rejectedToolCall(let rejection):
                rawEventCount += 1
                // backend observation (undeclared_tool) → Runtime mapping
                // → REJECTED(unknown_tool). The official rejection lacks
                // a tool_call identity; tool_call_id is generated by the
                // Runtime (allowed by contract).
                let rejectedCallId = "rtc-rejected-\(UUID().uuidString.lowercased())"
                let rejectedTool = rejection.toolName ?? "-"
                toolGovernance.requested(
                    requestId: requestId,
                    generationId: requestId,
                    toolCallId: rejectedCallId,
                    tool: rejectedTool,
                    argumentsRaw: nil
                )
                toolGovernance.validated(
                    requestId: requestId,
                    generationId: requestId,
                    toolCallId: rejectedCallId
                )
                toolGovernance.rejected(
                    requestId: requestId,
                    generationId: requestId,
                    toolCallId: rejectedCallId,
                    code: .unknownTool,
                    message: "upstream rejectedToolCall reason=\(rejection.reason.rawValue)"
                )
                traceLogger.trace(
                    "[MLX] rejectedToolCall reason=\(rejection.reason.rawValue) tool=\(rejection.toolName ?? "-")"
                )
            case .reasoning:
                // The upstream separates the thinking channel from chunks
                // and delivers it as a distinct event. SimiGo's answer
                // bytes never contained thinking content. This turn only
                // counts the events but does not forward them: forwarding
                // would alter answer bytes and thus change ES settlement
                // identity—whether to include reasoning in the answer is
                // an experimental decision, not a side‑effect of dependency
                // upgrade.
                rawEventCount += 1
            case .steering:
                // SimiGo has no wire‑up for the steering channel (the host
                // entry of SessionSteering has no callers). Upstream events
                // are discarded as telemetry; they do not participate in
                // any settlement decision.
                rawEventCount += 1
            case .info(let info):
                tokensPerSecond = info.tokensPerSecond
                promptTokens = info.promptTokenCount
                promptSeconds = info.promptTime
                generationTokens = info.generationTokenCount
                cachedPromptTokens = info.cachedPromptTokenCount
                cacheEfficiency = info.cacheEfficiency
                // The upstream reports neither reuse mode strings nor fork
                // divergence points, so the same categories are derived from the
                // official readings: restore (snapshot restore with actual reuse),
                // cold, exact, prefix. fork-common and fork-ledger have no upstream
                // equivalent; those two fields stay nil — an observation gap that is
                // never fabricated.
                if managed.isRestoredSnapshot, info.cachedPromptTokenCount > 0 {
                    cacheReuseMode = "restore"
                } else if info.cachedPromptTokenCount <= 0 {
                    cacheReuseMode = "cold"
                } else if info.cachedPromptTokenCount >= info.totalPromptTokenCount {
                    cacheReuseMode = "exact"
                } else if trimForkedTurn {
                    // fork warm session + engine token‑LCP trim that
                    // actually reused a prefix (0 < cached < total). The
                    // fact is captured as trimForkedTurn derived from
                    // official readings, not a fabricated upstream mode
                    // string. When fork falls back to rebuild (cached <= 0),
                    // it is already classified as "cold" above.
                    cacheReuseMode = "rewind"
                } else {
                    cacheReuseMode = "prefix"
                }
                cacheForkCommon = nil
                cacheForkLedger = nil
                stopReason = info.stopReason
            }
        }

        filter.flush { chunk in
            completedText.append(chunk)
            onChunk(chunk)
        }

        // Invariant: cancellation must not produce a valid commit.
        // When the mlx‑swift‑lm stream's task is cancelled, the stream
        // ends normally instead of throwing CancellationError. If we
        // commit, incoming + empty assistant is written to managed.history,
        // causing every subsequent retry to count=false → reuse failure →
        // paying the full cold prefill each time.
        // Residual race: the stream may naturally end just before the
        // cancel takes effect. This cannot be eliminated at the session
        // layer; the window has been narrowed as much as possible.
        if Task.isCancelled {
            observation.noteCancelCommitSkip()
            traceLogger.trace(
                "[MLX] cancelCommitSkip session=\(executionKey.traceKey)" +
                " history=\(managed.history.count)" +
                " rawEv=\(rawEventCount) rawB=\(rawChunkBytes) emitB=\(emittedChunkBytes)"
            )
            // Budget observation for cancelled turns: record the actual
            // prefill progress and duration so the next retry of the same
            // payload can use it (this turn did not complete prefill, so
            // no speed sample is produced).
            // The first prefill after model load is also not steady‑state
            // evidence. When prefill completes, the warm‑up flag is consumed;
            // if not, it stays pending so the next turn still gets warm‑up
            // exemption.
            let prefill = prefillProgress.value
            let postLoadWarmupTurn = state.withLock { state -> Bool in
                if prefill.total > 0, prefill.processed >= prefill.total {
                    return state.postLoadWarmup.consumeCompletedPrefill()
                }
                return state.postLoadWarmup.isWarmupTurn
            }
            if prefill.total > 0, prefill.processed > 0,
                let startedAt = prefill.startedAt,
                !postLoadWarmupTurn,
                let digest = RequestBudgetController.shared.promptDigest(requestID: requestId),
                let identity = budgetIdentity(thinkingDisabled: thinkingDisabled)
            {
                RequestBudgetController.shared.recordObservedAttempt(
                    identity: identity,
                    bucket: reusedSession ? "hot" : "cold",
                    promptDigest: digest,
                    processed: prefill.processed,
                    total: prefill.total,
                    elapsed: Date().timeIntervalSince(startedAt),
                    requestID: requestId,
                    completed: prefill.processed >= prefill.total)
            } else if postLoadWarmupTurn, prefill.processed > 0 {
                traceLogger.trace(
                    "[BUDGET] skip_record reason=model_warmup cancelled=1" +
                    " processed=\(prefill.processed)/\(prefill.total)")
            }
            // Cancel‑cleanup invariant: a poisoned fragment left in the
            // table can cause subsequent prefix‑hit requests to hang with
            // zero output. Eviction forces the next request to create a
            // healthy session. The criteria live in `CancelEviction` (pure
            // function, testable). New fragments are evicted if they show
            // zero events and no reuse; fragments adopted from another
            // session are not evaluated on event count.
            // For zero‑event branches, upstream evidence (ledger vs physical
            // cache) is consulted first; only a proven consistent usable
            // prefix avoids eviction. Explicit readiness status is deferred
            // to the session lifecycle protocol.
            // Memory‑prefix capture for cancelled turns must happen before
            // eviction (session.clear()) and accepts only the engine's own
            // proof (`interruptedPrefixBoundary()`: consistent attention‑
            // layer offsets, verified against line count, token prefix, and
            // GDN recurrence state). If proof fails, only a rejection
            // reason is logged.
            // The snapshot is an independent representation of the session,
            // so `poisonedSessionEvict` semantics are unchanged: the
            // poisoned fragment is evicted, while provable prefix remains
            // in the pool so retries do not repay the same prefill.
            let capturedPrefixTokens = await NativeMLXPrefixPool.shared.captureInterruptedPrefix(
                managed.session,
                modelID: modelName(from: modelPath),
                kvFingerprint: kvFingerprint,
                thinkingDisabled: thinkingDisabled,
                engineIdentity: currentEngineIdentity(),
                esStateID: executionKey.storageKey,
                traceKey: executionKey.traceKey
            )
            let retention = await cancelledPrefixRetention(managed.session)
            switch CancelEviction.decide(
                rawEventCount: rawEventCount,
                reusedSameSession: reusedSession,
                adoptedForeignShard: adoptedForeignShard,
                retainedLedgerTokens: retention.ledgerTokens,
                cacheProcessedTokens: retention.processedTokens
            ) {
            case .keepResident:
                break
            case .retainProvenPrefix:
                // Observation on its own line: keep is not eviction — must not reuse eviction markers for keep.
                traceLogger.trace(
                    "[MLX] cancelPrefixRetain session=\(executionKey.traceKey)" +
                    " retainedTokens=\(retention.ledgerTokens)" +
                    " captured=\(capturedPrefixTokens)" +
                    " rawEv=\(rawEventCount)"
                )
            case .evictFreshShard:
                // Refusal reason on its own line: production forensics must distinguish
                // "ledger empty" from "ledger not empty but inconsistent with physical cache"
                // — both are evictions with different evidence. When `captured > 0` eviction
                // still occurs (poisoned shard not retained), but the engine-proven prefix enters the memory pool as independent representation; retry does not re-pay.
                traceLogger.trace(
                    "[MLX] cancelPrefixUnproven session=\(executionKey.traceKey)" +
                    " ledgerTokens=\(retention.ledgerTokens)" +
                    " processedTokens=\(retention.processedTokens)" +
                    " captured=\(capturedPrefixTokens)" +
                    " rawEv=\(rawEventCount)"
                )
                await evictInterruptedExecution(
                    managed: managed,
                    marker: CancelEviction.freshShardMarker,
                    sessionLabel: executionKey.traceKey
                )
            case .evictAdoptedShard:
                await evictInterruptedExecution(
                    managed: managed,
                    marker: CancelEviction.adoptedShardMarker,
                    sessionLabel: executionKey.traceKey
                )
            }
            throw CancellationError()
        }

        let emittedToolNames = toolCalls.map { $0.function.name }
        guard toolChoice.isSatisfied(by: emittedToolNames) else {
            // A turn that violated its tool-choice contract is not a usable
            // continuation. Drop this live shard before surfacing the failure so
            // rejected text cannot become history or a warm KV prefix.
            let hadLiveShard = state.withLock { liveState in
                liveState.sessions.values.contains { entry in
                    entry === managed || entry.session === managed.session
                }
            }
            await evictInterruptedExecution(
                managed: managed,
                marker: "toolChoiceRejected",
                sessionLabel: executionKey.traceKey
            )
            traceLogger.trace(
                "[MLX] toolChoiceNotSatisfied choice=\(toolChoice.wireName)" +
                " toolCalls=\(toolCalls.count) session=\(executionKey.traceKey)" +
                " discardedSession=\(hadLiveShard ? 1 : 0)")
            throw RuntError.toolChoiceNotSatisfied(
                "\(toolChoice.wireName) violated the tool-choice contract")
        }

        let assistant = Chat.Message.assistant(
            completedText,
            toolCalls: toolCalls.isEmpty ? nil : toolCalls
        )
        let completedHistory = incoming + [assistant]
        let completedHistoryJSON = messages + [
            Self.assistantToJSON(content: completedText, toolCalls: toolCalls)
        ]
        state.withLock { state in
            if let current = state.sessions[mapKey], current === managed {
                current.history = completedHistory
                current.historyJSON = completedHistoryJSON
                current.toolSchemaFingerprint = Self.toolSchemaFingerprintAfterGenerationAttempt(
                    currentFingerprint: currentToolSchemaFingerprint, completed: true)
                current.lastActivity = Date()
            }
            state.lastActivity = Date()
        }

        // Route B prefix pool end-of-turn export: register this turn's processed message stream +
        // fresh KV as shared boundary (best-effort, await inline — no race with next turn's use
        // of that session; serialization volume comparable to performSave above).
        if RuntimeTuning.prefixPoolEnabled {
            let poolHistory = completedHistory.map {
                (role: $0.role.rawValue, content: $0.content)
            }
            let poolSession = managed.session
            _ = await NativeMLXPrefixPool.shared.export(
                modelID: modelName(from: modelPath),
                kvFingerprint: kvFingerprint,
                thinkingDisabled: thinkingDisabled,
                engineIdentity: currentEngineIdentity(),
                executionID: executionKey.storageKey,
                branchID: executionKey.logicalBranchId,
                history: poolHistory
            ) { url in
                _ = try await poolSession.saveCache(to: url)
            }
            // B-6 token boundary: only exported from sessions based on kvSettings
            // (cross-plan class mis-installation cannot enter the pool — registered beta boundary).
            if kvFingerprint == baseConfig.kvCache.map({ String(describing: $0) }) {
                let tokenIds = await poolSession.cachedTokenIds()
                if !tokenIds.isEmpty {
                    await NativeMLXPrefixPool.shared.exportTokenBoundaries(
                        modelID: modelName(from: modelPath),
                        kvFingerprint: kvFingerprint,
                        thinkingDisabled: thinkingDisabled,
                        engineIdentity: currentEngineIdentity(),
                        tokenIds: tokenIds, session: poolSession
                    )
                }
            }
        }

        // Phase B: save checkpoint after each successful turn (roll-forward last known good;
        // Phase A cost ~0.15s @58k, negligible). Conditional Restore depends on fresh
        // ledger-end checkpoint; a stale checkpoint would cause over-rendering,
        // so always checkpoint when either flag is on.
        // One-shot request-scoped sessions (suffix *-request:UUID) do not participate
        // in cross-request KV reuse; durable receipt is never re-visited — skip
        // checkpoint.
        if RuntimeTuning.branchCheckpointsEnabled,
            (restorePolicy.legacyRollforwardEnabled || restorePolicy.conditionalRestoreEnabled),
            !AgentExecutionKey.isRequestScopedSession(executionKey.storageKey) {
            managed.checkpointDirty = true
            do {
                _ = try await performSave(
                    key: executionKey.storageKey, traceKey: executionKey.traceKey,
                    container: container, managed: managed,
                    directory: Self.defaultBranchCheckpointStore(), modelPath: modelPath)
                managed.checkpointDirty = false
                observation.noteCacheSave()
                Self.enforceDefaultBranchCheckpointRetention(
                    retaining: state.withLock { state in
                        Set(state.sessions.values.compactMap { $0.executionKey?.storageKey })
                    })
                lineage.attachCheckpoint(
                    executionId: String(executionId),
                    checkpointKey: executionKey.storageKey)
            } catch {
                // Do not discard the live execution on checkpoint failure.
                // suspendIfIdle will retry; until then the session remains the
                // authoritative newer state and is explicitly marked dirty.
                traceLogger.trace(
                    "[MLX] action=checkpointFailed key=\(executionKey.traceKey)"
                    + " err=\(error.localizedDescription)")
                observation.noteCheckpointFailed()
            }
        }

        // P1 session LRU scan: drive eviction after completion to reclaim memory.
        await evictSessionsIfNeeded(keeping: mapKey)

        // Restore path attribution fill-in: restored sessions lack vendor conversation ledger,
        // so the attribution block is skipped and info always shows cacheHit=0 / no mode
        // — but physically the optimal path reuses the N=cacheTokens prefix and only
        // pre-fills d=promptTokens. N and d are measured counts (from vendor cacheStatus + info);
        // cacheEff=N/(N+d) is provable, not hard-coded to 1 (delta is indeed pre-filled).
        // When vendor provides mode, use vendor's.
        var reportedCacheHit = cachedPromptTokens
        var reportedCacheEff = cacheEfficiency
        var reportedMode = cacheReuseMode
        if cacheReuseMode == nil, managed.isRestoredSnapshot,
           let n = cacheTokensBefore, n > 0, let d = promptTokens {
            reportedCacheHit = n
            reportedCacheEff = Double(n) / Double(n + d)
            reportedMode = "restore"
        }
        // Ordering critical: structured observation must see the completed value.
        // Logging after fill-in avoids a mismatch where log shows 9748 and
        // `cache_hit_tokens_engine_reported` shows 0, which would misclassify restore as cold start.
        observation.noteEngineTokens(prompt: promptTokens, cacheHit: reportedCacheHit,
                                     generation: generationTokens, mode: reportedMode,
                                     reused: reusedSession)
        // Record the previous turn's completion shape as input for the hedge-skip decision.
        managed.lastCompletionMode = reportedMode
        managed.lastCompletionCacheEff = reportedCacheEff

        // T-1: termination reason is only given by vendor's info event; without it
        // there is no evidence. Treat as `unconfirmed`. Both protocol layer and
        // settlement gate share this decision; missing signal must never equal natural end.
        let completion: GenerationCompletion
        switch stopReason {
        case .some(.stop): completion = .complete
        case .some(.length): completion = .capped
        case .some(.cancelled): completion = .cancelled
        // mlx-swift-lm 3.33.0 adds .interrupted for a generation that stopped
        // before a normal terminal reason. It is not a confirmed completion
        // and is not the same as an explicit cancellation; keep it fail-closed.
        case .some(.interrupted): completion = .unconfirmed
        // Official .steered: generation was redirected by steering, not ended naturally;
        // classify as `unconfirmed` (fail-closed, same as missing info event). Must not be presented as complete answer.
        case .some(.steered): completion = .unconfirmed
        case .none: completion = .unconfirmed
        }

        // End-of-turn completion line: per-turn true values for mode, reuse, cacheEff, ttft
        // captured via positional matrix. Pure telemetry, no behavior change; one line per turn.
        // Same values duplicated into structured observation — acceptance reads the observation,
        // no longer parses this text line.
        observation.noteEngineTiming(
            ttftSeconds: ttft, promptSeconds: promptSeconds,
            deltaMessages: delta.count, reused: reusedSession,
            cacheEfficiency: reportedCacheEff, reportedReuseMode: reportedMode)
        if MessageSignatureDiagnostics.enabled,
           MessageSignatureDiagnostics.isCurrentChatRequest(requestId) {
            diagnosticRecordedB6 = true
            let diagnosticRoute = poolRestoredTurn ? "prefix_pool"
                : adoptedForeignShard ? "session_adopt"
                : trimForkedTurn ? "trim_fork"
                : reusedSession ? "prefix_extend" : "cold_rebuild"
            MessageSignatureDiagnostics.recordMetrics(
                requestID: requestId,
                sessionID: executionKey.sessionId,
                promptTokens: promptTokens,
                cacheHitTokens: reportedCacheHit,
                generationTokens: generationTokens,
                cacheTokensBefore: cacheTokensBefore,
                cacheEfficiency: reportedCacheEff,
                reuseMode: reportedMode,
                ttftSeconds: ttft,
                promptSeconds: promptSeconds,
                deltaMessages: delta.count,
                reused: reusedSession,
                completion: String(describing: completion),
                forkCommonTokens: cacheForkCommon,
                forkLedgerTokens: cacheForkLedger,
                route: diagnosticRoute,
                kvStrategy: kvSettings?.strategy ?? "fullPrecision")
        }
        var log =
            "[MLX] session=\(executionKey.traceKey) messages=\(incoming.count)" +
            " exec=\(executionId.prefix(6))" +
            " history=\(managed.history.count) delta=\(delta.count) reuse=\(reusedSession)"
        if let kvSettings {
            log += " kv=\(kvSettings.strategy ?? "fullPrecision")"
        }
        if let ttft {
            log += String(format: " ttft=%dms", Int(ttft * 1000))
        }
        if let cacheTokensBefore {
            log += " cacheTokens=\(cacheTokensBefore)"
        }
        if let reportedCacheHit {
            log += " cacheHitTokens=\(reportedCacheHit)"
        }
        if let reportedCacheEff {
            log += String(format: " cacheEff=%.2f", reportedCacheEff)
        }
        if let reportedMode {
            log += " mode=\(reportedMode)"
        }
        if let c = cacheForkCommon, let l = cacheForkLedger {
            log += " fork@common=\(c)/\(l)"
        }
        if let promptTokens {
            log += " promptTokens=\(promptTokens)"
        }
        if let promptSeconds {
            log += String(format: " promptTime=%.1fs", promptSeconds)
        }
        if let tokensPerSecond {
            log += String(format: " tps=%.1f", tokensPerSecond)
        }
        // Keep the tool-decision inputs and outcome on every generation line.
        // This distinguishes auto-with-no-call from required-with-no-call without
        // logging tool schemas or arguments.
        log += " toolChoice=\(toolChoice.wireName)"
        log += " toolSchemas=\(tools?.count ?? 0)"
        log += " toolCalls=\(toolCalls.count)"
        if adoptedForeignShard {
            // Adoption means ownership transfer. `session=` is always this
            // turn's own request-scoped identity; `adopt=1` declares this turn took over
            // the live shard from another request key (ownership transfer), not a shared alias.
            log += " adopt=1"
        }
        log += " rawEv=\(rawEventCount) rawB=\(rawChunkBytes) emitB=\(emittedChunkBytes)"
        // Append at end without disturbing existing positional capture (mode/reuse/cacheEff/ttft
        // before it). genTokens/maxTokens allow direct determination of hitting ceiling without reverse-calculating tps.
        log += " stop=\(completion.wireName)" +
            " genTokens=\(generationTokens.map(String.init) ?? "nil")" +
            // `Optional(8)` is Swift debug interpolation, not a human-readable number.
            " maxTokens=\(params.maxTokens.map(String.init) ?? "-")"

        // Real prefill samples (cold/warm bucketing) plus same-payload completion
        // observations. info.promptTokenCount is the actual delta prefill for this turn
        // (separate from restore attribution's N=cacheHitTokens), promptTime is engine prefill
        // wall time. Restored snapshot turns have ledger determined by restore semantics; they are not part of this turn's rendering scope and are not sampled.
        //
        // The first completion turn after load pays kernel first-compile and weight
        // residency cost; its timing is not steady-state throughput. It only consumes
        // the warmup marker: not added to P10 rate window (otherwise cold-start floor
        // would persistently low-ball estimates), and not create a "completed" observation
        // for the same payload (otherwise retry would be rejected by this underestimated rate).
        // Only turns that actually ran prefill may consume the warmup marker; restore/pool-recovery turns did not pay compile/residency cost—if they consume it, the next real cold prefill would be mistaken as steady-state.
        let prefillRecordable = !managed.isRestoredSnapshot && !poolRestoredTurn
            && (promptTokens ?? 0) > 0 && (promptSeconds ?? 0) > 0
        let postLoadWarmupTurn = prefillRecordable
            ? state.withLock { $0.postLoadWarmup.consumeCompletedPrefill() }
            : false
        if prefillRecordable,
            let prefillTokens = promptTokens,
            let prefillSeconds = promptSeconds,
            let identity = budgetIdentity(thinkingDisabled: thinkingDisabled)
        {
            let bucket = reusedSession ? "hot" : "cold"
            if postLoadWarmupTurn {
                traceLogger.trace(
                    "[BUDGET] skip_record reason=model_warmup bucket=\(bucket)" +
                    " tokens=\(prefillTokens)" +
                    String(format: " seconds=%.1f", prefillSeconds))
            } else {
                RequestBudgetController.shared.recordPrefillSample(
                    identity: identity, bucket: bucket,
                    tokens: prefillTokens, seconds: prefillSeconds, source: "engine")
                if let digest = RequestBudgetController.shared.promptDigest(requestID: requestId) {
                    RequestBudgetController.shared.recordObservedAttempt(
                        identity: identity, bucket: bucket, promptDigest: digest,
                        processed: prefillTokens, total: prefillTokens,
                        elapsed: prefillSeconds, requestID: requestId, completed: true)
                }
            }
        }
        traceLogger.trace(log)

        // Turn-end return: between turns the process holds unused MLX cache buffers and
        // released malloc arenas; they are only useful for the next allocation, but
        // on a 20.6 GB model with 32 GB RAM, this pushes macOS into memory pressure and
        // makes the next reuse-prefill hit page faults. Observed: afterLoad cache=1621 MB,
        // before-shutdown cache=860 MB; single session swapUsed climbed from 5.6 GB to
        // 25.5 GB; a reuse-prefill of 1731 tokens inflated to 28 s.
        releaseIdleMemoryIfTight(trigger: "turn")

        // `usage` passes through vendor value as-is (including restore path attribution gaps):
        // P1-2 contract is official counts, no estimation; restore attribution fill-in belongs only to the runtime telemetry line above.
        let usage: GenerationUsageReport? = (promptTokens != nil && generationTokens != nil)
            ? GenerationUsageReport(
                promptTokens: promptTokens!,
                generationTokens: generationTokens!,
                cachedPromptTokens: cachedPromptTokens,
                cacheEfficiency: cacheEfficiency,
                ttftSeconds: ttft,
                tokensPerSecond: tokensPerSecond
            )
            : nil
        return GenerationResult(
            text: completedText, usage: usage, completion: completion)
    }

    /// When memory is tight, return idle memory this process holds; when not, do nothing,
    /// leaving buffers for next turn's reuse. Decision based on footprint, not "looks big":
    /// the model itself occupies 20 GB; only when footprint exceeds 3/5 of physical memory does it indicate the process is squeezing the machine.
    private nonisolated func releaseIdleMemoryIfTight(trigger: String) {
        // Release toggle: default is not to release (to keep KV reuse), `1` forces,
        // `auto` restores old footprint criterion. See RuntimeTuning.turnEndReleaseMode.
        let mode = RuntimeTuning.turnEndReleaseMode()
        let tight = mode == "force"
            || (mode == "auto"
                && RuntimeTuning.footprintBytes() > RuntimeTuning.idleReleaseFootprintBytes)
        if tight {
            Memory.clearCache()
            malloc_zone_pressure_relief(nil, 0)
        }
        // One line per turn: reading when not tight is also useful — it proves "did not cross the line", not "not measured".
        logMemory(tight ? "idle-release:\(trigger)" : "turn:\(trigger) mode=\(mode)")
    }

    /// Cross-request adoption of a live session shard. The criterion is a pure
    /// function (`SessionAdoption`, testably falsifiable); this function only takes a
    /// table snapshot, reconciles the prefix out of lock, and transfers atomically
    /// under lock.
    ///
    /// Adoption means ownership transfer, not a shared alias: within one critical
    /// section the shard is detached from the original request key, registered under
    /// `ownerKey`, and its execution identity rebound. At any moment only this turn
    /// holds the mutable session, and subsequent writes go only to this turn's
    /// mapping. The original key stops pointing at it, so a replay there (shorter
    /// history) misses the length criterion and goes cold.
    ///
    /// Adoption domain: one agent scope, request-scoped (`*-request:`) identities only.
    /// Two boundaries must not be crossed: requests from different agents must not
    /// borrow (isolation outranks the reuse benefit); real sessions with a stable
    /// sessionId must not borrow — that is cross-session sharing, which stays off.
    private func adoptLiveSession(
        incoming: [Chat.Message],
        kvFingerprint: String?,
        thinkingDisabled: Bool,
        owner: AgentExecutionKey,
        ownerKey: String,
        requestId: String
    ) -> (session: ManagedSession, fromKey: String)? {
        let table: [(
            key: String,
            entry: ManagedSession,
            history: [Chat.Message],
            kvFingerprint: String?,
            thinkingDisabled: Bool?,
            inFlightRequestId: String?,
            agentId: String?,
            lastActivity: Date,
            traceKey: String?
        )] = state.withLock { state in
            state.sessions.compactMap { key, entry in
                guard key != ownerKey else { return nil }
                guard AgentExecutionKey.isRequestScopedSession(
                    entry.executionKey?.storageKey ?? key
                ) else { return nil }
                return (
                    key: key,
                    entry: entry,
                    history: entry.history,
                    kvFingerprint: entry.kvFingerprint,
                    thinkingDisabled: entry.thinkingDisabled,
                    inFlightRequestId: entry.inFlightRequestId,
                    agentId: entry.executionKey?.agentId,
                    lastActivity: entry.lastActivity,
                    traceKey: entry.executionKey?.traceKey
                )
            }
        }
        guard !table.isEmpty else { return nil }
        // Prefix reconciliation runs outside the lock to avoid keeping the lock during O(history) comparisons.
        // During adoption, identity, in-flight state, and length are rechecked under the lock.
        // When serializeGeneration is true, no concurrent writer exists; the recheck is a defensive backstop.
        let request = SessionAdoption.Request(
            incomingCount: incoming.count,
            kvFingerprint: kvFingerprint,
            thinkingDisabled: thinkingDisabled,
            agentId: owner.agentId
        )
        let candidates = table.map { item in
            // Run cheap metadata/length gates first. Only candidates whose first
            // rejection is .notStrictPrefix pay for the full transcript walk.
            let metadataCandidate = SessionAdoption.Candidate(
                key: item.key,
                historyCount: item.history.count,
                historyIsStrictPrefixOfIncoming: false,
                kvFingerprint: item.kvFingerprint,
                thinkingDisabled: item.thinkingDisabled,
                inFlightRequestId: item.inFlightRequestId,
                agentId: item.agentId,
                lastActivity: item.lastActivity
            )
            let isStrictPrefix = SessionAdoptionPrefixCheck.isStrictPrefixRequired(
                metadataCandidate, for: request
            ) {
                Self.isPrefix(item.history, of: incoming)
            }
            return SessionAdoption.Candidate(
                key: item.key,
                historyCount: item.history.count,
                historyIsStrictPrefixOfIncoming: isStrictPrefix,
                kvFingerprint: item.kvFingerprint,
                thinkingDisabled: item.thinkingDisabled,
                inFlightRequestId: item.inFlightRequestId,
                agentId: item.agentId,
                lastActivity: item.lastActivity
            )
        }
        // Diagnostic short names: candidate rejection reasons must match the session= label in the trace.
        let candidateLabels = Dictionary(
            uniqueKeysWithValues: table.map {
                ($0.key,
                 $0.traceKey ?? "shard-" + String($0.key.suffix(6)))
            })
        guard let chosen = SessionAdoption.choose(candidates, for: request),
              let record = table.first(where: { $0.key == chosen.key })
        else {
            // The verification must distinguish “not inspected” from “inspected but no qualified candidate”:
            // output candidate count and per-candidate rejection reasons (short tag and reason code only, no content).
            let eligible = SessionAdoption.eligibleCandidates(candidates, for: request).count
            let reasons = candidates.map { candidate in
                "\(candidateLabels[candidate.key] ?? "?"):"
                    + (SessionAdoption.eligibility(candidate, for: request).reason ?? "eligible")
            }.joined(separator: ",")
            traceLogger.trace(
                "[MLX] sessionAdoptMiss key=\(owner.traceKey)"
                    + " candidates=\(candidates.count) eligible=\(eligible)"
                    + " reasons=\(reasons)"
            )
            // A reason code says only WHICH candidate lost, never at which message
            // or in what way — and "notPrefix" is exactly the verdict that needs a
            // content-level diff (representation drift vs a genuinely different
            // transcript). Diagnostics only; nothing below changes a decision.
            if let divergence = table.lazy.compactMap({ item -> (Int, Chat.Message, Chat.Message)? in
                guard let index = Self.firstPrefixMismatch(item.history, of: incoming),
                      index < item.history.count, index < incoming.count
                else { return nil }
                return (index, item.history[index], incoming[index])
            }).first {
                traceLogger.trace(
                    Self.prefixDiffLine(
                        index: divergence.0, stored: divergence.1, incoming: divergence.2))
            }
            return nil
        }
        let claimed: ManagedSession? = state.withLock { state in
            guard let entry = state.sessions[chosen.key],
                  entry === record.entry,
                  entry.inFlightRequestId == nil,
                  entry.history.count < incoming.count,
                  // The owner key must be idle: this branch is taken when the key has no live session.
                  // This is a recheck under the lock after the table snapshot may have been altered by another writer that claimed the same key.
                  state.sessions[ownerKey] == nil else { return nil }
            // Ownership transfer: detach the original key, rebind the execution identity, register under the current key,
            // all within a single critical section. After this, the round is the sole owner and writer of the mutable session,
            // and it accepts in-flight marking and eviction cancellation under the round’s key.
            state.sessions.removeValue(forKey: chosen.key)
            entry.inFlightRequestId = requestId
            entry.executionKey = owner
            entry.lastActivity = Date()
            state.sessions[ownerKey] = entry
            return entry
        }
        guard let claimed else {
            traceLogger.trace(
                "[MLX] sessionAdoptClaimLost key=\(owner.traceKey)"
                    + " from=\(candidateLabels[chosen.key] ?? "?") note=state-changed"
            )
            return nil
        }
        return (claimed, chosen.key)
    }

    /// A-leverage shared fork step: fork the donor’s warm representation onto the current rewrite transcription,
    /// and register the child under mapKey. Trim/rebuild decisions are made by the engine token-LCP (maxTrimCount);
    /// this layer does not hard-code model families. This step is shared by same-key A-leverage and cross-request donors.
    private func forkWarmDonor(
        _ donor: ChatSession,
        incoming: [Chat.Message],
        messages: [JSONValue],
        mapKey: String,
        executionKey: AgentExecutionKey,
        requestId: String,
        kvFingerprint: String?,
        thinkingDisabled: Bool
    ) async -> ManagedSession {
        let rewrittenPrefix = Array(incoming.dropLast())
        let forked = await donor.fork(history: rewrittenPrefix)
        let managed = ManagedSession(
            session: forked,
            history: rewrittenPrefix,
            historyJSON: Array(messages.dropLast()),
            kvFingerprint: kvFingerprint,
            thinkingDisabled: thinkingDisabled
        )
        managed.executionKey = executionKey
        managed.inFlightRequestId = requestId
        state.withLock { $0.sessions[mapKey] = managed }
        return managed
    }

    /// A-leverage cross-request donor (SIMIGO_TRIM_REUSE gate): after a miss, pick the most recently active request-level shard
    /// with compatible metadata and verbatim-equal first message; detach the original key (ownership transfer,
    /// same critical-section shape as adoptLiveSession). Do not register under ownerKey: the caller forks and registers
    /// the child; the donor representation is consumed by the fork, and the original key is released immediately
    /// to avoid two warm KV entries under swap pressure. Prefix placeholder false intentionally borrows only
    /// the metadata judgment of SessionAdoption: notShorter/notStrictPrefix = all length/prefix checks pass before adoption.
    private func takeTrimForkDonor(
        incoming: [Chat.Message],
        kvFingerprint: String?,
        thinkingDisabled: Bool,
        owner: AgentExecutionKey,
        ownerKey: String,
        requestId: String
    ) -> (session: ManagedSession, fromKey: String)? {
        let incomingFirst = incoming.first
        let table: [(
            key: String, entry: ManagedSession, historyCount: Int,
            firstMessageMatches: Bool, kvFingerprint: String?,
            thinkingDisabled: Bool?, inFlightRequestId: String?,
            agentId: String?, lastActivity: Date
        )] = state.withLock { state in
            state.sessions.compactMap { key, entry in
                guard key != ownerKey else { return nil }
                guard AgentExecutionKey.isRequestScopedSession(
                    entry.executionKey?.storageKey ?? key
                ) else { return nil }
                let first = entry.history.first
                let matches = first != nil && incomingFirst != nil
                    && first?.role == incomingFirst?.role
                    && first?.content == incomingFirst?.content
                return (
                    key: key, entry: entry, historyCount: entry.history.count,
                    firstMessageMatches: matches,
                    kvFingerprint: entry.kvFingerprint,
                    thinkingDisabled: entry.thinkingDisabled,
                    inFlightRequestId: entry.inFlightRequestId,
                    agentId: entry.executionKey?.agentId,
                    lastActivity: entry.lastActivity
                )
            }
        }
        guard !table.isEmpty else { return nil }
        let request = SessionAdoption.Request(
            incomingCount: incoming.count,
            kvFingerprint: kvFingerprint,
            thinkingDisabled: thinkingDisabled,
            agentId: owner.agentId
        )
        let chosen = table.filter { item in
            TrimForkDonor.isDonorEligible(
                SessionAdoption.Candidate(
                    key: item.key,
                    historyCount: item.historyCount,
                    historyIsStrictPrefixOfIncoming: false,
                    kvFingerprint: item.kvFingerprint,
                    thinkingDisabled: item.thinkingDisabled,
                    inFlightRequestId: item.inFlightRequestId,
                    agentId: item.agentId,
                    lastActivity: item.lastActivity
                ),
                for: request,
                firstMessageMatches: item.firstMessageMatches
            )
        }.max { $0.lastActivity < $1.lastActivity }
        guard let chosen else { return nil }
        let claimed: ManagedSession? = state.withLock { state in
            guard let entry = state.sessions[chosen.key],
                  entry === chosen.entry,
                  entry.inFlightRequestId == nil,
                  // The owner key must be idle: same lock-held recheck as in adoptLiveSession.
                  state.sessions[ownerKey] == nil else { return nil }
            state.sessions.removeValue(forKey: chosen.key)
            return entry
        }
        guard let claimed else { return nil }
        return (claimed, chosen.key)
    }

    /// Cancel-round prefix evidence probe: read-only, no inference.
    ///
    /// `cachedTokenIds()` is the session ledger: upstream `ChatSession.record()` re-bases it to this prefix segment only
    /// when all conditions hold — cancelled + physical cache progress proven + that cache can be trimmed layer by layer
    /// + post-trim count equals retainedTokenCount; otherwise it is empty. `cacheStatus().processedTokenCount`
    /// is the physical cache’s real progress. When both are non-empty and equal, this representation has already
    /// been proven by upstream, and this layer must not erase it with `clear()`. A read failure records -1
    /// (which can never equal the ledger) ⇒ no evidence, proceed with existing eviction. On production models
    /// (30× GDN recursive layers), `isTrimmable` is false and the ledger has been cleared by upstream ⇒ returns 0,
    /// word-for-word identical to pre-change behavior.
    private func cancelledPrefixRetention(
        _ session: ChatSession
    ) async -> (ledgerTokens: Int, processedTokens: Int) {
        let ledgerTokens = await session.cachedTokenIds().count
        let processedTokens = (try? await session.cacheStatus())?.processedTokenCount ?? -1
        return (ledgerTokens, processedTokens)
    }

    /// Evict an interrupted live execution: remove every entry pointing to the same ManagedSession
    /// or ChatSession from the pool (aliases), then release KV with the canonical `clear()`. Removals perform
    /// identity confirmation under the lock; only successfully removed entries proceed to the clear phase.
    private func evictInterruptedExecution(
        managed: ManagedSession,
        marker: String,
        sessionLabel: String
    ) async {
        let removedKeys: [String] = state.withLock { state in
            let matches = state.sessions.filter { _, entry in
                entry === managed || entry.session === managed.session
            }.map { $0.key }
            for key in matches { state.sessions.removeValue(forKey: key) }
            return matches
        }
        guard !removedKeys.isEmpty else { return }
        await managed.session.clear()
        traceLogger.trace(
            "[MLX] \(marker) session=\(sessionLabel)" +
            " history=\(managed.history.count)" +
            " aliases=\(removedKeys.count)" +
            " keys=" + removedKeys.map { String($0.suffix(6)) }.joined(separator: ",")
        )
    }

    /// P1 session LRU (count dimension) + P2 Admission (memory dimension): when count is over limit or under swap
    /// pressure, the least recently used sessions first have their KV released by the canonical `clear()`
    /// (outside the lock), then their buffers are reclaimed. The memory dimension pushes the sum of warm session
    /// KV tokens back under warmTokenBudget — parallel sessions pushing prefill into the swap ramp is a direct
    /// multiplier for the “rebuild × timeout” loop. A swap read of nil (unknown) does not trigger the memory dimension:
    /// unknown must not masquerade as pressure.
    @discardableResult
    private func evictSessionsIfNeeded(keeping currentKey: String) async -> SessionEvictionReport {
        // Only snapshots are taken inside the lock; token counting runs outside the lock. Between the snapshot
        // and removal, the dictionary may be mutated by deleteSessionBranch (which does not go through the gate)
        // or loadSessionCache, so final removals perform identity confirmation under the lock
        // (see the atomic removal section below).
        let snapshot: [(key: String, session: ChatSession, inFlight: Bool, protected: Bool)] = state.withLock { state in
            // Active protection: see SessionEvictionSelection.activeProtectedKey. When over limit, first evict other
            // idle sessions; soft-tolerate when there is nothing else to evict, never self-evict.
            let activeKey = SessionEvictionSelection.activeProtectedKey(
                state.sessions.map { (key: $0.key, lastActivity: $0.value.lastActivity) },
                keeping: currentKey)
            return state.sessions
                .filter { $0.key != currentKey }
                .sorted { $0.value.lastActivity < $1.value.lastActivity }
                .map {
                    (key: $0.key, session: $0.value.session,
                     inFlight: $0.value.inFlightRequestId != nil,
                     protected: $0.key == activeKey)
                }
        }
        let totalCount = state.withLock { $0.sessions.count }
        let currentSession = state.withLock { $0.sessions[currentKey]?.session }
        let swap = RuntimeTuning.swapUsedBytes()
        let swapPressure = (swap ?? 0) > RuntimeTuning.swapPressureThresholdBytes

        let currentTokens = await sessionTokens(currentSession)
        var lru: [(key: String, session: ChatSession, tokens: Int, inFlight: Bool, protected: Bool)] = []
        lru.reserveCapacity(snapshot.count)
        for candidate in snapshot {
            lru.append((
                candidate.key, candidate.session,
                await sessionTokens(candidate.session), candidate.inFlight,
                candidate.protected
            ))
        }
        var warmTokens = currentTokens + lru.reduce(0) { $0 + $1.tokens }

        var victims: [(key: String, session: ChatSession, tokens: Int)] = []
        // Count dimension (P1 original semantics): the overflow beyond sessionLimit.
        var overflow = max(0, totalCount - RuntimeTuning.sessionLimit)
        while overflow > 0,
              let candidate = SessionEvictionSelection.takeNextUnprotected(
                &lru, isInFlight: { $0.inFlight || $0.protected }) {
            overflow -= 1
            warmTokens -= candidate.tokens
            victims.append((candidate.key, candidate.session, candidate.tokens))
        }
        // Memory dimension (P2): under swap pressure, push the sum of warm tokens back under the budget.
        if swapPressure {
            while warmTokens > RuntimeTuning.warmTokenBudget,
                  let candidate = SessionEvictionSelection.takeNextUnprotected(
                    &lru, isInFlight: { $0.inFlight || $0.protected }) {
                warmTokens -= candidate.tokens
                victims.append((candidate.key, candidate.session, candidate.tokens))
            }
            // Soft-tolerance trace: protected session remains in pool while budget is still exceeded — this is by design
            // (first-pass calculation does not evict), not an eviction failure. Capacity leverage belongs to KV quantization
            // (P3); do not adjust the budget.
            if warmTokens > RuntimeTuning.warmTokenBudget,
               let active = lru.first(where: { $0.protected }) {
                traceLogger.trace(
                    "[MLX] evictProtectActive key=\(String(active.key.suffix(6)))" +
                    " tokens=\(active.tokens)" +
                    " overBudget=\(warmTokens - RuntimeTuning.warmTokenBudget)" +
                    " note=most-recent-other-session soft-tolerated"
                )
            }
        }
        // Residency byte dimension, not gated by swap: when cross-request adoption makes live session reuse
        // the norm, warm sessions must have a physical upper bound. Bound = model geometry × the two existing budgets
        // (sessionLimit copies of fixed state + warmTokenBudget tokens), introducing no new constant. Selection of
        // in-flight isolation + LRU is determined by ResidencyGovernor (proven in tests); the current shard is protected
        // by keeping and not included in the residents input. When residency is nil (geometry unavailable),
        // the entire dimension is disabled: unknown must not masquerade as pressure.
        var warmBytes = 0
        var ceilingBytes = 0
        var residencyFired = false
        if let residency {
            ceilingBytes = LiveSessionResidency.byteBudget(residency: residency)
            let residents = lru.map {
                ResidencyGovernor.Resident(
                    key: $0.key,
                    bytes: residency.estimatedBytes(processedTokens: $0.tokens),
                    isInFlight: $0.inFlight || $0.protected
                )
            }
            let plan = ResidencyGovernor.evictionPlan(
                residents,
                protectedBytes: residency.estimatedBytes(processedTokens: currentTokens),
                ceiling: ceilingBytes
            )
            warmBytes = plan.warmBytesAfter
            residencyFired = plan.fired
            if plan.fired {
                let victimKeys = Set(plan.victims)
                var kept: [(key: String, session: ChatSession, tokens: Int, inFlight: Bool, protected: Bool)] = []
                kept.reserveCapacity(lru.count)
                for candidate in lru {
                    if victimKeys.contains(candidate.key) {
                        warmTokens -= candidate.tokens
                        victims.append((candidate.key, candidate.session, candidate.tokens))
                    } else {
                        kept.append(candidate)
                    }
                }
                lru = kept
            }
        }

        // Prefix snapshots are optional cancelled-turn accelerators, not live
        // session state. Release them as soon as measured memory pressure is
        // present, before deciding whether any live session can be evicted.
        // This keeps the two independent residency pools from competing for
        // memory while preserving ordinary no-pressure cache reuse.
        let pressureReason = SessionEvictionCacheReclaim.pressureReason(
            swapPressure: swapPressure,
            residencyPressure: residencyFired
        )
        if let pressureReason {
            _ = PrefixMemoryPool.shared.purge(reason: pressureReason)
        }
        let purgeGlobalCache = pressureReason != nil

        var report = SessionEvictionReport()
        report.warmSessions = 1 + lru.count
        report.warmTokens = warmTokens
        report.warmBytes = warmBytes
        report.byteBudget = ceilingBytes
        // Residency curve: one line of pure telemetry per round, with no behaviour change. The metric is
        // geometry-estimated bytes; physical footprint lives elsewhere ([MEM] line and test-side footprint sampling) —
        // budget estimation precision does not imply an RSS/MLX hard limit at the same byte count. When geometry
        // cannot be parsed, record -1 (NOT_INSTRUMENTED); do not pass 0 as a fake metric.
        traceLogger.traceVerbose(
            "[MLX] residencyLedger sessions=\(report.warmSessions)"
                + " warmTokens=\(report.warmTokens)"
                + " ledgerBytes=\(residency == nil ? -1 : report.warmBytes)"
                + " ceilingBytes=\(residency == nil ? -1 : report.byteBudget)"
                + " plannedEvictions=\(victims.count)"
        )
        guard !victims.isEmpty else {
            if purgeGlobalCache {
                Memory.clearCache()
                malloc_zone_pressure_relief(nil, 0)
            }
            return report
        }

        // Atomic removal: under the lock, confirm identity for each entry (?.session === victim.session) before
        // removing from the pool; only successfully removed entries are allowed to proceed to the clear() phase.
        // Between the snapshot and removal, the dictionary may be mutated by deleteSessionBranch or loadSessionCache —
        // clearing without removal would leave a session with emptied KV in the pool for reuse, and the count dimension
        // would repeatedly select the same victims on every request, causing clear-thrashing.
        var removed: [(key: String, session: ChatSession, tokens: Int)] = []
        var skippedReplaced = 0
        var skippedInFlight = 0
        var skippedInFlightTokens = 0
        state.withLock { state in
            for victim in victims {
                guard let live = state.sessions[victim.key], live.session === victim.session else {
                    skippedReplaced += 1
                    continue
                }
                // Snapshot eligibility is advisory. A request may claim this session
                // while token counts / residency are being planned, so re-check the
                // live marker in the same critical section as removal.
                guard SessionEvictionSelection.isEvictable(
                    inFlightRequestId: live.inFlightRequestId) else {
                    skippedInFlight += 1
                    skippedInFlightTokens += victim.tokens
                    continue
                }
                state.sessions.removeValue(forKey: victim.key)
                removed.append(victim)
            }
        }
        if skippedReplaced > 0 {
            traceLogger.trace(
                "[MLX] evictSkipReplaced n=\(skippedReplaced)" +
                " (session replaced concurrently)"
            )
        }
        if skippedInFlight > 0 {
            traceLogger.trace(
                "[MLX] evictSkipInFlight n=\(skippedInFlight)" +
                " tokens=\(skippedInFlightTokens) note=claimed-after-snapshot"
            )
        }
        guard !removed.isEmpty else {
            report.warmSessions = state.withLock { $0.sessions.count }
            report.warmTokens = warmTokens + skippedInFlightTokens
            if purgeGlobalCache {
                Memory.clearCache()
                malloc_zone_pressure_relief(nil, 0)
            }
            return report
        }

        let freedTokens = removed.reduce(0) { $0 + $1.tokens }
        for (_, session, _) in removed { await session.clear() }

        // Clearing the individual victim sessions is always required. The
        // global MLX buffer cache is different: flushing it after count-only
        // eviction discards reusable allocations needed by every surviving
        // session and can turn an ordinary LRU event into a cold allocation
        // penalty. Reclaim the global cache only when swap or the residency
        // budget says the process is actually under memory pressure.
        if purgeGlobalCache {
            Memory.clearCache()
            malloc_zone_pressure_relief(nil, 0)
        } else {
            traceLogger.trace(
                "[MLX] evictionCacheRetained reason=count_only evicted=\(removed.count)"
            )
        }
        report.evicted = removed.count
        report.evictedTokens = freedTokens
        report.warmSessions = state.withLock { $0.sessions.count }
        // Token sum is a governance estimate, not a bound: sessions that fail
        // identity confirmation (already replaced) are not counted, and their
        // replacements' tokens were not in the snapshot.
        // warmTokens already subtracts every planned victim. Add back only same-object
        // victims retained because a request claimed them after the snapshot; do not
        // subtract actually freed tokens a second time.
        report.warmTokens = warmTokens + skippedInFlightTokens
        if let residency {
            // Victims that failed identity confirmation remain in the pool; their bytes must be added back to the residency total.
            let removedKeys = Set(removed.map { $0.key })
            let stillResident = victims
                .filter { !removedKeys.contains($0.key) }
                .reduce(0) { $0 + residency.estimatedBytes(processedTokens: $1.tokens) }
            report.warmBytes = warmBytes + stillResident
            report.evictedBytes = removed.reduce(0) {
                $0 + residency.estimatedBytes(processedTokens: $1.tokens)
            }
        }
        if residencyFired, let residency {
            traceLogger.trace(
                "[MLX] residencyCeiling evicted=\(removed.count)" +
                " freedBytes=\(report.evictedBytes)" +
                " warmBytesNow=\(report.warmBytes)" +
                " ceilingBytes=\(report.byteBudget)" +
                " overCeiling=\(max(0, report.warmBytes - report.byteBudget))" +
                " bytesPerToken=\(residency.bytesPerToken)" +
                " fixedPerSession=\(residency.fixedBytesPerSession)"
            )
            observation.noteResidencyEviction(removed.count)
        }
        traceLogger.trace(
            "[MEM] session LRU evicted=\(removed.count)" +
            " keys=" + removed.map { String($0.key.suffix(6)) }.joined(separator: ",") +
            " limit=\(RuntimeTuning.sessionLimit) budget=\(RuntimeTuning.warmTokenBudget)" +
            " freedTokens=\(freedTokens) warmTokensNow=\(report.warmTokens)" +
            " overBudget=\(max(0, report.warmTokens - RuntimeTuning.warmTokenBudget))" +
            " warmBytesNow=\(report.warmBytes) ceilingBytes=\(report.byteBudget)" +
            " freedBytes=\(report.evictedBytes)" +
            " swap=" + (swap.map { String(format: "%.1fGB", Double($0) / Double(RuntimeTuning.gibibyte)) } ?? "n/a")
        )
        logMemory("afterEvict")
        return report
    }

    /// Canonical session ledger token count; when there is no session or the read fails, record 0 — the budget
    /// is a governance estimate; do not abandon an entire eviction round due to a single read failure.
    private func sessionTokens(_ session: ChatSession?) async -> Int {
        guard let session else { return 0 }
        return await session.cacheProgress()?.main ?? 0
    }

    /// P1 Unified Memory telemetry: MLX counters + footprint + swap.
    private nonisolated func logMemory(_ phase: String) {
        let active = max(0, Memory.activeMemory)
        let cache = max(0, Memory.cacheMemory)
        let peak = max(0, Memory.peakMemory)
        let line = RuntimeTuning.memorySnapshotLine(
            activeBytes: active,
            cacheBytes: cache,
            peakBytes: peak
        )
        traceLogger.trace("[MEM] \(phase) " + line)
    }

    public func cancelGeneration(requestId: String) {
        state.withLock { $0.activeRequestTasks[requestId] }?.cancel()
        traceLogger.trace("[CANCEL] r=\(requestId)")
    }


    // MARK: - Inbound Transcription Tool Echo Normalization

    /// Inbound transcript tool echo normalization result: count only; content is not logged in trace.
    struct ToolEchoNormalization: Sendable {
        /// Output transcript; shares reference with the original array when unchanged.
        let messages: [JSONValue]
        /// Count of split-form (text position + consecutive call positions) absorbed into ledger canonical form.
        let mergedPairs: Int
        /// Count of same-position tool_calls replaced by ledger canonical form
        /// (parameter reserialization, string↔object differences).
        let replacedCalls: Int

        var changed: Bool {
            mergedPairs > 0 || replacedCalls > 0
        }
    }

    /// Align inbound transcript assistant tool-turn echo to the ledger canonical form.
    ///
    /// The ledger stores tool calls in merged form (text + calls in one message).
    /// Inbound echoes may arrive in split form (text position + call positions) or with
    /// reserialized parameters, causing delta boundary misalignment under dropFirst.
    /// Misaligned deltas force full re-render of the arguments region, yielding zero
    /// cache hits. Normalization rewrites echo positions to ledger messages, so the
    /// delta contains only new messages and the cached region needs no re-render.
    ///
    /// Gate: stop on any mismatch in role/content/id set; keep the normalized prefix,
    /// return the rest as-is. A content difference is a true fork, using full-render
    /// semantics. Text content never changes; only tool_calls form is aligned.
    /// The ledger mirrors the actual session content (commit invariant); rewriting
    /// introduces no external content.
    static nonisolated func normalizeToolEcho(
        _ messages: [JSONValue],
        against ledger: [JSONValue]
    ) -> ToolEchoNormalization {
        var output = messages
        var mergedPairs = 0
        var replacedCalls = 0
        var ledgerIndex = 0
        var index = 0

        while ledgerIndex < ledger.count, index < output.count {
            guard
                case .object(let ledgerMessage) = ledger[ledgerIndex],
                case .object(let incomingMessage) = output[index]
            else { break }

            guard
                (ledgerMessage["role"]?.string ?? "").lowercased()
                    == (incomingMessage["role"]?.string ?? "").lowercased()
            else { break }

            let ledgerContent = ledgerMessage["content"]?.messageText ?? ""
            let incomingContent = incomingMessage["content"]?.messageText ?? ""
            let ledgerCalls = toolCallItems(ledgerMessage["tool_calls"])
            let incomingCalls = toolCallItems(incomingMessage["tool_calls"])

            if ledgerCalls.isEmpty {
                guard
                    ledgerContent == incomingContent,
                    incomingCalls.isEmpty
                else { break }
                // Tool position also requires matching call id: parallel tools can produce
                // identical content with different ids; comparing content alone would misalign
                // the cursor to the wrong correspondence.
                if ledgerMessage["role"]?.string?.lowercased() == "tool" {
                    guard
                        ledgerMessage["tool_call_id"]?.string
                            == incomingMessage["tool_call_id"]?.string
                    else { break }
                }
                ledgerIndex += 1
                index += 1
                continue
            }

            let ledgerIDs = toolCallIDs(ledgerCalls)

            // Same-position form: same text and id set → replace the entire message with
            // ledger canonical form (covers parameter reserialization, escaping, and
            // string↔object representation differences).
            if !incomingCalls.isEmpty {
                guard
                    ledgerContent == incomingContent,
                    toolCallIDs(incomingCalls) == ledgerIDs
                else { break }
                if incomingMessage["tool_calls"] != ledgerMessage["tool_calls"] {
                    output[index] = ledger[ledgerIndex]
                    replacedCalls += 1
                }
                ledgerIndex += 1
                index += 1
                continue
            }

            // Split form: current position is text (may be empty), followed by consecutive
            // call positions. The union of absorbed position ids must exactly match the
            // ledger; missing, extra, or unknown ids cause a stop.
            guard ledgerContent == incomingContent else { break }
            var absorbed = 0
            var absorbedIDs: [String] = []
            while index + 1 + absorbed < output.count {
                guard
                    case .object(let next) = output[index + 1 + absorbed],
                    (next["role"]?.string ?? "").lowercased() == "assistant",
                    (next["content"]?.messageText ?? "").isEmpty,
                    !toolCallItems(next["tool_calls"]).isEmpty
                else { break }
                absorbedIDs.append(
                    contentsOf: toolCallIDs(toolCallItems(next["tool_calls"])))
                absorbed += 1
            }
            guard absorbed > 0, absorbedIDs.sorted() == ledgerIDs.sorted() else { break }
            output[index] = ledger[ledgerIndex]
            output.removeSubrange((index + 1)...(index + absorbed))
            mergedPairs += 1
            ledgerIndex += 1
            index += 1
        }

        return ToolEchoNormalization(
            messages: output,
            mergedPairs: mergedPairs,
            replacedCalls: replacedCalls
        )
    }

    private static nonisolated func toolCallItems(_ value: JSONValue?) -> [JSONValue] {
        guard case .array(let items) = value else { return [] }
        return items
    }

    private static nonisolated func toolCallIDs(_ calls: [JSONValue]) -> [String] {
        calls.compactMap { call in
            guard case .object(let object) = call else { return nil }
            return object["id"]?.string
        }
    }

    /// Only named-function selection narrows schemas; none retains declarations and is enforced after generation.
    static nonisolated func toolsForChoice(
        _ tools: [JSONValue]?,
        selection: ToolChoiceSelection
    ) -> [JSONValue]? {
        switch selection.mode {
        case .auto, .none, .required:
            return tools
        case .function:
            guard let requiredName = selection.functionName else { return nil }
            let selected = (tools ?? []).filter { value in
                guard case .object(let object) = value,
                      case .object(let function)? = object["function"],
                      case .string(let name)? = function["name"] else {
                    return false
                }
                return name == requiredName
            }
            return selected.isEmpty ? nil : selected
        }
    }

    private static nonisolated func makeToolSpecs(_ tools: [JSONValue]?) -> [ToolSpec]? {
        guard let tools, !tools.isEmpty else { return nil }
        return tools.compactMap { value in
            guard case .object(let object) = value else { return nil }
            var converted: [String: any Sendable] = [:]
            converted.reserveCapacity(object.count)
            for (key, value) in object {
                converted[key] = Self.toSendable(value)
            }
            return converted
        }
    }

    private static nonisolated func toSendable(_ value: JSONValue) -> any Sendable {
        switch value {
        case .string(let value): return value
        case .number(let value): return value
        case .bool(let value): return value
        case .null: return Optional<String>.none
        case .object(let object):
            var converted: [String: any Sendable] = [:]
            converted.reserveCapacity(object.count)
            for (key, value) in object {
                converted[key] = Self.toSendable(value)
            }
            return converted
        case .array(let array):
            return array.map { Self.toSendable($0) }
        }
    }

    /// Chat.Message is not Equatable (Tool storage is fileprivate to mlx-swift-lm),
    /// so prefix identity is decided by serialized message signatures.
    private static nonisolated func isPrefix(
        _ prefix: [Chat.Message],
        of full: [Chat.Message]
    ) -> Bool {
        guard prefix.count <= full.count else { return false }
        for (index, pair) in zip(prefix, full).enumerated() {
            if !messagesMatchForReuse(pair.0, pair.1) {
                if isAssistantToolEchoLoss(pair.0, pair.1) {
                    RuntimeTraceLogger.shared.trace(
                        "[MLX] assistantToolEchoLoss index=\(index)" +
                        " storedTool=1 echoedTool=0 tolerated"
                    )
                    continue
                }
                return false
            }
        }
        return true
    }

    /// Assistant messages echoed by the client may lack tool_calls even though the
    /// runtime stored them. The internal session being resumed holds the authoritative
    /// tool call record – the client's historical echo is never used for rendering.
    /// Aligning to the session's record preserves correct semantics.
    /// Content differences remain true forks; no tolerance.
    private static nonisolated func isAssistantToolEchoLoss(
        _ stored: Chat.Message,
        _ incoming: Chat.Message
    ) -> Bool {
        stored.role == .assistant
            && incoming.role == .assistant
            && stored.tool != nil
            && incoming.tool == nil
            && stored.content == incoming.content
    }

    /// Returns the first index where the histories diverge, or nil when
    /// `prefix` is a true prefix of `full`. An out-of-range index means
    /// `prefix` itself is longer than `full`.
    ///
    /// This is diagnostics only, so it must apply exactly the tolerance the gate
    /// applies: a tool-echo loss is skipped here too. Reporting it as the
    /// mismatch made `prefixDiff` blame a shape that never caused a miss
    /// Echo losses are tolerated within this bound.
    private static nonisolated func firstPrefixMismatch(
        _ prefix: [Chat.Message],
        of full: [Chat.Message]
    ) -> Int? {
        guard prefix.count <= full.count else { return prefix.count }
        for (index, pair) in zip(prefix, full).enumerated()
        where !messagesMatchForReuse(pair.0, pair.1)
            && !isAssistantToolEchoLoss(pair.0, pair.1) {
            return index
        }
        return nil
    }

    /// Maps `KVCacheSettings` onto the official `KVCacheConfiguration`.
    ///
    /// Strategy names map 1:1 to official presets; capacity maps to
    /// `KVCacheConfiguration.Capacity`. Invalid values fail fast — a silently
    /// ignored KV setting would misrepresent what the session will actually do.
    /// Plan changes invalidate the official token ledger, so switching strategy
    /// or capacity costs one full prefill on the next request.
    static nonisolated func makeKVCacheConfiguration(
        _ settings: KVCacheSettings?
    ) throws -> KVCacheConfiguration? {
        guard let settings else { return nil }

        var capacity: KVCacheConfiguration.Capacity?
        if let maxTokens = settings.maxTokens {
            capacity = try KVCacheConfiguration.Capacity(
                maxTokens: maxTokens,
                preservedPrefixTokens: settings.preservedPrefixTokens ?? 4)
        } else if settings.preservedPrefixTokens != nil {
            throw RuntError.generationFailed(
                "kvCache.preservedPrefixTokens requires kvCache.maxTokens"
            )
        }

        let strategy: KVCacheConfiguration.Strategy
        switch settings.strategy ?? "fullPrecision" {
        case "fullPrecision":
            strategy = .fullPrecision
        case "affine4":
            strategy = .affine(.fourBit)
        case "affine8":
            strategy = .affine(.eightBit)
        case "turboQuality":
            strategy = .turboQuant(.qualityFirst)
        case "turboBalanced":
            strategy = .turboQuant(.balanced)
        case "turboMemory":
            strategy = .turboQuant(.memoryFirst)
        default:
            throw RuntError.generationFailed(
                "unknown kvCache.strategy: \(settings.strategy ?? "")" +
                " (supported: fullPrecision, affine4, affine8, turboQuality, turboBalanced, turboMemory)"
            )
        }

        return KVCacheConfiguration(
            capacity: capacity,
            strategy: strategy,
            // Mixed-attention models (e.g., qwen3_5_moe Mamba layers) do not support
            // quantization strategies; allowPartial lets supported attention layers apply
            // the strategy while others stay unchanged, keeping the model usable.
            compatibility: .allowPartial)
    }

    /// Convert an assistant reply to the client echo form JSON message (inverse of
    /// makeChatMessages), for transcript sidecar persistence and restoration.
    static nonisolated func assistantToJSON(
        content: String,
        toolCalls: [ToolCall]
    ) -> JSONValue {
        // Empty content is written as .null, not .string(""), to match the client echo
        // form. Rendering comparison requires identical forms; otherwise conditional
        // recovery will always trigger checkpoint staleness on every tool turn.
        // The rendering path (makeChatMessages) reads .null as empty string, zero impact.
        var object: [String: JSONValue] = [
            "role": .string("assistant"),
            "content": content.isEmpty ? .null : .string(content)
        ]
        if !toolCalls.isEmpty {
            let encoder = JSONEncoder()
            let calls: [JSONValue] = toolCalls.map { call in
                let arguments: JSONValue = (try? encoder.encode(call.function.arguments))
                    .flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
                    ?? .object([:])
                var callObject: [String: JSONValue] = [
                    "type": .string("function"),
                    "function": .object([
                        "name": .string(call.function.name),
                        "arguments": arguments
                    ])
                ]
                if let id = call.id {
                    callObject["id"] = .string(id)
                }
                return .object(callObject)
            }
            object["tool_calls"] = .array(calls)
        }
        return .object(object)
    }

    /// storageKey may contain `/`; flatten before using as a filename.
    static nonisolated func cacheFileName(for storageKey: String) -> String {
        storageKey.replacingOccurrences(of: "/", with: "_")
    }

    /// Semantic continuity signature: role + content + tool presence.
    ///
    /// Chat.Message.Tool keeps its payload fileprivate to mlx-swift-lm, so a
    /// deeper comparison is impossible from here — and unnecessary: the client
    /// echoes back what this runtime streamed, and the official token ledger
    /// inside the session reconciles rendered-vs-generated drift. This
    /// signature only decides which session a request continues; any real
    /// divergence surfaces at the first differing text content and is logged
    /// by the prefixMismatch diagnostic. Compare the same fields directly so a
    /// hot-session prefix scan does not allocate one interpolated String per
    /// message pair.
    static nonisolated func messagesMatchForReuse(
        _ lhs: Chat.Message,
        _ rhs: Chat.Message
    ) -> Bool {
        lhs.role == rhs.role
            && lhs.content == rhs.content
            && ((lhs.tool != nil) == (rhs.tool != nil))
    }

    /// prefixMismatch content-level diff (diagnostic only): answers "same semantic,
    /// different representation vs. true fork" by comparing role/toolFlag, content
    /// length, common prefix length, first divergence excerpts, and content fingerprint.
    /// Writes trace only; does not affect any behavior decision.
    /// Token-level LCP is a future tier after tokenizer integration.
    private static nonisolated func prefixDiffLine(
        index: Int,
        stored: Chat.Message,
        incoming: Chat.Message
    ) -> String {
        let a = stored.content
        let b = incoming.content
        var common = 0
        for (x, y) in zip(a, b) {
            if x != y { break }
            common += 1
        }
        return "[MLX] prefixDiff index=\(index)" +
            " stored(role=\(stored.role.rawValue),tool=\(stored.tool != nil ? 1 : 0),len=\(a.count),fp=\(ExecutionPolicy.fingerprint(a)))" +
            " incoming(role=\(incoming.role.rawValue),tool=\(incoming.tool != nil ? 1 : 0),len=\(b.count),fp=\(ExecutionPolicy.fingerprint(b)))" +
            " commonPrefix=\(common)" +
            " stored='\(ExecutionPolicy.excerpt(a, at: common))'" +
            " incoming='\(ExecutionPolicy.excerpt(b, at: common))'"
    }
}

/// Transcript sidecar metadata for a KV cache snapshot.
/// The cache file itself is defined by the official `saveCache`; this structure records
/// only the session continuity metadata (message-level transcript) required by SimiGo's
/// restore delta contract, not a token ledger.
nonisolated public struct SessionCacheMetadata: Codable, Sendable {
    public var storageKey: String
    public var modelId: String
    public var savedAt: Date
    public var history: [JSONValue]
    /// KV config fingerprint of the session at save time. Restoring a session must
    /// carry the fingerprint; without it, the reuse check sees nil ≠ current fingerprint
    /// → reuseMiss → full rebuild, wiping out roll-forward gains.
    /// Optional + decodeIfPresent: old-format files missing this key decode to nil,
    /// maintaining backward compatibility.
    public var kvFingerprint: String?
    /// Checkpoint generation identity. It is generated for each successful
    /// save and copied with the checkpoint during fork.
    public var checkpointGeneration: String?
    /// SHA-256 of the official .safetensors bytes for this generation.
    /// Restore is fail-closed when the sidecar and cache do not match.
    public var cacheSHA256: String?
    /// FORK-2 (STEP-10): the branch point this copy was created from, when
    /// the copy was registered by forkSessionBranch. Optional + decodeIfPresent:
    /// files saved outside a fork (and pre-STEP-10 files) decode without it.
    public var forkPoint: BranchForkPoint?

    public init(
        storageKey: String,
        modelId: String,
        savedAt: Date,
        history: [JSONValue],
        kvFingerprint: String? = nil,
        checkpointGeneration: String? = nil,
        cacheSHA256: String? = nil,
        forkPoint: BranchForkPoint? = nil
    ) {
        self.storageKey = storageKey
        self.modelId = modelId
        self.savedAt = savedAt
        self.history = history
        self.kvFingerprint = kvFingerprint
        self.checkpointGeneration = checkpointGeneration
        self.cacheSHA256 = cacheSHA256
        self.forkPoint = forkPoint
    }
}

/// FORK-2: the persisted fork point of a branch checkpoint — WHERE the copy
/// branched from, in both message and token units of the SOURCE at fork time.
nonisolated public struct BranchForkPoint: Codable, Sendable, Equatable {
    public var sourceStorageKey: String
    public var atMessage: Int
    public var atToken: Int

    public init(sourceStorageKey: String, atMessage: Int, atToken: Int) {
        self.sourceStorageKey = sourceStorageKey
        self.atMessage = atMessage
        self.atToken = atToken
    }
}

/// MLX reports errors through a process-wide handler whose default body is
/// `fatalError`. Every path that evaluates MLX work runs inside this scope, so
/// a device or kernel fault surfaces as a Swift error the turn can fail on
/// instead of terminating the app: a Metal library that
/// failed to build killed the process mid-prefill and the client saw no error
/// at all).
///
/// The scope is a task-local stack: nested work created inside it inherits the
/// handler, work already running outside it does not.
enum MLXErrorBoundary {
    static func run<T>(_ body: () async throws -> T) async throws -> T {
        try await MLX.withError { (_: MLX.ErrorBox) async throws -> T in
            try await body()
        }
    }
}
