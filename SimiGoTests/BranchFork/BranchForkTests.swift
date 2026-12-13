import XCTest
import Foundation
import MLXLMCommon
import MLXLLM
import MLXHuggingFace
import Tokenizers
import SimiGo2Experimental
import SimiGoRuntimeContract
@testable import SimiGo

/// Branch-Fork capability regression.
///
/// In-memory `KVCache.copy()` two-way greedy output is byte-identical to cold
/// and keeps long-range memory; the branch protocol is fork/delete/list over
/// live process state. No disk checkpoint participates.
///
/// Cases: in-memory ownership, and the production branch protocol
/// (forkSessionBranch/delete/list + HTTP e2e).
/// Env gating: `SIMIGO_FORK_EXP=1` enables; `SIMIGO_FORK_MODEL` overrides the model
/// (default real-machine qwen3_5_moe; a standard-attention model runs the all-attention control).
final class BranchForkTests: XCTestCase {

    private static let recallNumber = "4711"
    private static let systemContent =
        "You are a precise assistant. Follow instructions exactly. " +
        "Answer in English without extra words."

    private static let systemMsg = SimiGo.JSONValue.object([
        "role": .string("system"),
        "content": .string(systemContent),
    ])

    private static func user(_ text: String) -> SimiGo.JSONValue {
        .object(["role": .string("user"), "content": .string(text)])
    }

    private static func assistant(_ text: String) -> SimiGo.JSONValue {
        .object(["role": .string("assistant"), "content": .string(text)])
    }

    /// ~100 lines of deterministic archive text, ≈3k tokens rendered: makes the cold/fork
    /// prefill delta measurable; embeds recallNumber for the long-range memory probe.
    private static func baseCorpus() -> String {
        var lines: [String] = []
        for i in 0 ..< 100 {
            lines.append(
                "Record \(i): alpha bravo charlie delta echo foxtrot golf hotel india juliet " +
                "\(i * 7 % 97) kilo lima november oscar papa quebec romeo sierra tango " +
                "\(i * 13 % 89) uniform victor whiskey xray yankee zulu.")
        }
        return """
        Below is an archive of shipping records. Read them carefully.
        \(lines.joined(separator: "\n"))
        End of archive. Remember the number \(recallNumber) for later.
        Reply with exactly: OK
        """
    }

    /// Env gating + model path (missing ⇒ skip, leaves regular test runs unpolluted).
    private static func requireModel() throws -> String {
        guard ProcessInfo.processInfo.environment["SIMIGO_FORK_EXP"] == "1" else {
            throw XCTSkip("Branch-Fork 回归：需 SIMIGO_FORK_EXP=1 且本机存在权重")
        }
        guard let path = ProcessInfo.processInfo.environment["SIMIGO_FORK_MODEL"],
              !path.isEmpty else {
            throw XCTSkip("Branch-Fork 回归：需 SIMIGO_FORK_MODEL 指定本机测试权重")
        }
        guard FileManager.default.fileExists(atPath: path + "/config.json") else {
            throw XCTSkip("模型不存在：\(path)")
        }
        return path
    }

    private static func greedyConfig() -> ModelConfig {
        var cfg = ModelConfig()
        cfg.temperature = 0 // greedy：跨会话输出逐字可比
        cfg.maxTokens = 24
        cfg.disableThinking = true
        cfg.useMTP = false
        return cfg
    }

    func testLogicalBranchListingHidesSystemPromptShardSuffix() {
        XCTAssertEqual(
            NativeMLX.logicalBranchID(fromSessionMapSuffix: "feature#sp-1a2b3c4d"),
            "feature")
        XCTAssertEqual(
            NativeMLX.logicalBranchID(fromSessionMapSuffix: "feature"),
            "feature")
        XCTAssertEqual(
            NativeMLX.logicalBranchID(fromSessionMapSuffix: "feature#1a2b3c4d"),
            "feature#1a2b3c4d")
        XCTAssertEqual(
            NativeMLX.logicalBranchID(fromSessionMapSuffix: "feature#prompt"),
            "feature#prompt")

        let branchStorageKey = "agent/session/feature"
        let userBranchStorageKey = branchStorageKey + "#sp-1a2b3c4d"
        let userBranchMapKey = NativeMLX.sessionMapKey(
            storageKey: userBranchStorageKey, firstMessage: nil)
        let systemShardMapKey = NativeMLX.sessionMapKey(
            storageKey: branchStorageKey,
            firstMessage: (role: "system", content: "private system prompt"))
        XCTAssertNotEqual(
            userBranchMapKey, systemShardMapKey,
            "a user branch ID must never alias another branch's physical shard")
        XCTAssertTrue(systemShardMapKey.hasPrefix(
            NativeMLX.baseSessionMapKey(storageKey: branchStorageKey) + "#sp-"))
    }

    func testDeletingMissingBranchReturnsTypedUnknown() async throws {
        let store = FileManager.default.temporaryDirectory
            .appendingPathComponent("branch-delete-missing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: store) }
        let runtime = NativeMLX(
            info: ModelInfo(path: store.path, kind: .mlx),
            config: Self.greedyConfig())

        do {
            _ = try await runtime.deleteSessionBranch(
                sessionId: "missing-delete", logicalBranchId: "missing")
            XCTFail("deleting an unknown logical branch must fail")
        } catch let error as BranchLifecycleError {
            XCTAssertEqual(
                error,
                .branchUnknown(sessionId: "missing-delete", branchId: "missing"))
        }
    }

    // MARK: - In-memory ownership (`KVCache.copy()` two-way isolation)

    /// Hits the official layer (own ModelContainer; one container on a 32GB box): one
    /// in-memory snapshot → each cache copy() (official red line; state is a struct shared
    /// by value) → two ChatSessions. A1→A2→B→A3 probes pollution; promptTokenCount proves it.
    func testInMemoryForkCopyOwnership() async throws {
        let modelPath = try Self.requireModel()
        let container = try await LLMModelFactory.shared.loadContainer(
            from: URL(fileURLWithPath: modelPath),
            using: #huggingFaceTokenizerLoader())

        let params = GenerateParameters(maxTokens: 24, temperature: 0)
        let extra: [String: any Sendable] = ["enable_thinking": false]

        func drain(
            _ session: ChatSession, _ messages: [Chat.Message]
        ) async throws -> (text: String, promptTokens: Int) {
            var text = ""
            var promptTokens = -1
            for try await g in session.streamDetails(to: messages) {
                switch g {
                case .chunk(let t): text += t
                case .info(let i): promptTokens = i.promptTokenCount
                default: break
                }
            }
            return (text, promptTokens)
        }

        let base = ChatSession(
            container, history: [], generateParameters: params, additionalContext: extra)
        let (a0, basePrompt) = try await drain(base, [
            .system(Self.systemContent),
            .user(Self.baseCorpus()),
        ])
        XCTAssertFalse(a0.isEmpty, "base 生成不应为空")
        XCTAssertGreaterThan(basePrompt, 2000, "base 语料应 ≥2k tokens，实际 \(basePrompt)")

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kvfork-mem-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let snapshotURL = dir.appendingPathComponent("base.safetensors")
        try await base.saveCache(to: snapshotURL)
        let shared = try loadPromptCacheSnapshot(url: snapshotURL)

        // Same snapshot: caches copy() separately, state shared by value
        let forkA = ChatSession(
            container, instructions: nil,
            promptCache: PromptCacheSnapshot(
                cache: shared.cache.map { $0.copy() }, state: shared.state),
            generateParameters: params, additionalContext: extra)
        let forkB = ChatSession(
            container, instructions: nil,
            promptCache: PromptCacheSnapshot(
                cache: shared.cache.map { $0.copy() }, state: shared.state),
            generateParameters: params, additionalContext: extra)

        let questionA =
            "Rewrite exactly this sentence and nothing else: The fork carries the prefix state."
        let questionB = "What number did I ask you to remember? Reply with only that number."

        // Interleaved: A1 → A2 (A mutates its own copy) → B → A3 (A resumes after B).
        let (a1, pA1) = try await drain(forkA, [.user(questionA)])
        let (a2, pA2) = try await drain(forkA, [.user("Append the word DONE to your previous answer.")])
        let (b1, pB1) = try await drain(forkB, [.user(questionB)])
        let (a3, pA3) = try await drain(forkA, [.user(questionB)])

        // Cold reference: the history initialiser renders everything
        let logicalHistory: [Chat.Message] = [
            .system(Self.systemContent),
            .user(Self.baseCorpus()),
            .assistant(a0),
        ]
        let coldA = ChatSession(
            container, history: logicalHistory, generateParameters: params,
            additionalContext: extra)
        let (ca, pCA) = try await drain(coldA, [.user(questionA)])
        let coldB = ChatSession(
            container, history: logicalHistory, generateParameters: params,
            additionalContext: extra)
        let (cb, pCB) = try await drain(coldB, [.user(questionB)])

        // Acceptance: byte-identical, two-way isolation, incremental, long-range memory
        XCTAssertEqual(a1, ca, "内存 forkA 与冷参照应逐字一致\nforkA: \(a1)\ncoldA: \(ca)")
        XCTAssertEqual(b1, cb, "内存 forkB 与冷参照应逐字一致\nforkB: \(b1)\ncoldB: \(cb)")
        XCTAssertTrue(a2.contains("DONE"), "A2 应延续 A 的回答，实际：\(a2)")
        XCTAssertTrue(a3.contains(Self.recallNumber), "A3（B 运行后）应仍召回，实际：\(a3)")
        for (label, tokens) in [("forkA1", pA1), ("forkA2", pA2), ("forkB1", pB1), ("forkA3", pA3)] {
            XCTAssertLessThan(tokens, 400, "\(label) 只应预填增量（<400 tok），实际 \(tokens)")
        }
        XCTAssertGreaterThan(pCA, 2000, "冷参照应为全量预填，实际 \(pCA)")
        XCTAssertGreaterThan(pCB, 2000, "冷参照应为全量预填，实际 \(pCB)")
        print("[fork-cap][mem] promptTokens: forkA1=\(pA1) forkA2=\(pA2) forkB1=\(pB1) forkA3=\(pA3) coldA=\(pCA) coldB=\(pCB)")
    }

    // MARK: - Production branch protocol (Runtime API + HTTP endpoint e2e)

    /// forkSessionBranch / deleteSessionBranch / listSessionBranches +
    /// End to end for /v1/branches/fork, /v1/branches/list, /v1/branches/delete and the
    /// chat `fork_from_branch` inline trigger.
    func testForkSessionBranchProductionAPI() async throws {
        let modelPath = try Self.requireModel()
        let cfg = Self.greedyConfig()
        let info = ModelInfo(path: modelPath, kind: .mlx)
        let runtime = NativeMLX(info: info, config: cfg)
        let port = 18775
        try await runtime.start(info, port: port)
        defer { Task { await runtime.stop() } }

        func gen(_ branch: String, _ messages: [SimiGo.JSONValue]) async throws -> GenerationResult {
            let requestId = "prod-\(branch)-\(UUID().uuidString.prefix(8).lowercased())"
            await RuntimeLifecycleCoordinator.shared.register(requestID: requestId, sessionID: "s")
            return try await runtime.generate(
                requestId: requestId,
                agentId: nil,
                sessionId: "s",
                logicalBranchId: branch,
                messages: messages,
                tools: nil,
                config: cfg
            ) { _ in }
        }

        // Source branch main generates normally (logical history = [system, corpus, a0])
        let baseMessages: [SimiGo.JSONValue] = [Self.systemMsg, Self.user(Self.baseCorpus())]
        let base = try await gen("main", baseMessages)
        XCTAssertFalse(base.text.isEmpty, "base 生成不应为空")
        let withReply = baseMessages + [Self.assistant(base.text)]

        // Runtime API: main → alt fork (v2.1.1 official in-memory fork: zero disk
        // round-trip; the fork product lives only in memory).
        let forkMeta = try await runtime.forkSessionBranch(
            sessionId: "s", sourceBranch: "main", targetBranch: "alt")
        XCTAssertEqual(forkMeta.history.count, 3, "fork 元数据应携带源分支 history")

        // STEP-10 R3: the child binds the fork point's .residentKV RepresentationRef in
        // ExecutionBindingRegistry; the parent's pool binding is not superseded.
        let altKey = try AgentExecutionKey(
            agentId: nil, sessionId: "s", logicalBranchId: "alt")
        let childBinding = try XCTUnwrap(
            NativeMLXPrefixPool.shared.bindings.currentBinding(
                executionID: altKey.storageKey),
            "child fork binding 必须已登记")
        XCTAssertEqual(childBinding.ref.kind, .residentKV)
        XCTAssertGreaterThan(childBinding.ref.boundLength, 0)

        // alt branch follow-up: increment only + memory recall
        let questionB = "What number did I ask you to remember? Reply with only that number."
        let alt = try await gen("alt", withReply + [Self.user(questionB)])
        XCTAssertTrue(
            alt.text.contains(Self.recallNumber),
            "alt 分支应召回 \(Self.recallNumber)，实际：\(alt.text)")
        XCTAssertLessThan(
            alt.usage?.promptTokens ?? .max, 400,
            "alt 只应预填增量，实际 \(alt.usage?.promptTokens ?? -1)")

        // list: live holds both main and alt
        let listing = runtime.listSessionBranches(sessionId: "s")
        XCTAssertTrue(listing.contains("main"), "live 应含 main：\(listing)")
        XCTAssertTrue(listing.contains("alt"), "live 应含 alt：\(listing)")

        // delete: reclaim alt (KV freed)
        try await runtime.deleteSessionBranch(sessionId: "s", logicalBranchId: "alt")
        // STEP-10 lifecycle: delete detaches the child binding (Gate C:
        // detach is an operation; the row history remains, active clears).
        XCTAssertNil(
            NativeMLXPrefixPool.shared.bindings.currentBinding(
                executionID: altKey.storageKey),
            "delete 后 child binding 必须已 detach")
        XCTAssertFalse(
            runtime.listSessionBranches(sessionId: "s").contains("alt"),
            "delete 后 live 不应含 alt")

        // HTTP e2e: fork endpoint → chat on the new branch → list → delete endpoint
        let baseURL = "http://127.0.0.1:\(port)"
        func post(_ path: String, _ body: [String: Any]) async throws -> (Int, Data) {
            var request = URLRequest(url: URL(string: baseURL + path)!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? -1, data)
        }

        let (forkStatus, _) = try await post("/v1/branches/fork", [
            "session_id": "s", "fork_from_branch": "main", "branch_id": "e2e",
        ])
        XCTAssertEqual(forkStatus, 200, "HTTP fork 应成功")

        let (chatStatus, chatBody) = try await post("/v1/chat/completions", [
            "session_id": "s",
            "branch_id": "e2e",
            "messages": [
                ["role": "system", "content": Self.systemContent],
                ["role": "user", "content": Self.baseCorpus()],
                ["role": "assistant", "content": base.text],
                ["role": "user", "content": questionB],
            ],
        ])
        XCTAssertEqual(chatStatus, 200, "chat on fork 分支应成功")
        XCTAssertTrue(
            String(decoding: chatBody, as: UTF8.self).contains(Self.recallNumber),
            "e2e chat 应召回 \(Self.recallNumber)")

        let (listStatus, listBody) = try await post("/v1/branches/list", ["session_id": "s"])
        XCTAssertEqual(listStatus, 200)
        XCTAssertTrue(
            String(decoding: listBody, as: UTF8.self).contains("e2e"),
            "list 应含 e2e 分支")

        let (deleteStatus, _) = try await post("/v1/branches/delete", [
            "session_id": "s", "branch_id": "e2e",
        ])
        XCTAssertEqual(deleteStatus, 200, "HTTP delete 应成功")

        await runtime.stop()
    }

    func testForkBlocksDuringSourceGeneration() async throws {
        let modelPath = try Self.requireModel()
        var longCfg = Self.greedyConfig()
        longCfg.maxTokens = 128
        let info = ModelInfo(path: modelPath, kind: .mlx)
        let runtime = NativeMLX(info: info, config: longCfg)
        let port = 18781
        try await runtime.start(info, port: port)
        defer { Task { await runtime.stop() } }

        func gen(_ branch: String, _ messages: [SimiGo.JSONValue]) async throws -> GenerationResult {
            let requestId = "race-\(branch)-\(UUID().uuidString.prefix(8).lowercased())"
            await RuntimeLifecycleCoordinator.shared.register(requestID: requestId, sessionID: "s")
            return try await runtime.generate(
                requestId: requestId, agentId: nil, sessionId: "s",
                logicalBranchId: branch, messages: messages, tools: nil,
                config: longCfg) { _ in }
        }

        let baseMessages: [SimiGo.JSONValue] = [Self.systemMsg, Self.user(Self.baseCorpus())]
        _ = try await gen("main", baseMessages)

        // A long generation holds the source generation gate (128 token cap)
        let longMessages = baseMessages + [
            Self.user("Count from 1 to 30, one number per line."),
        ]
        let genTask = Task { try await gen("main", longMessages) }
        try await Task.sleep(nanoseconds: 1_500_000_000)

        // Concurrent fork: the transaction must block on the source generation gate
        let forkFinished = TestFlag()
        let forkTask = Task {
            defer { Task { await forkFinished.set(true) } }
            return try await runtime.forkSessionBranch(
                sessionId: "s", sourceBranch: "main", targetBranch: "alt")
        }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let forkStillBlocked = await forkFinished.get()
        XCTAssertFalse(
            forkStillBlocked,
            "fork 不能在 source generation 持 gate 期间完成（skew window 复发）")

        // fork runs only after generation releases.
        let genResult = try await genTask.value
        XCTAssertFalse(genResult.text.isEmpty)
        let forkMeta = try await forkTask.value
        XCTAssertEqual(forkMeta.history.count, 2, "fork 元数据应携带源分支 history")
    }

}
