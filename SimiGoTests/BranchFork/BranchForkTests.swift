import XCTest
import Foundation
import MLXLMCommon
import MLXLLM
import MLXHuggingFace
import Tokenizers
import SimiGo2Experimental
import SimiGoRuntimeContract
@testable import SimiGo

/// Branch-Fork capability regression (promoted to stable in v1.4).
///
/// Evidence chain: GDN cannot rewind but can fork — on-disk checkpoint dual
/// architecture (GDN hybrid + all-attention), in-memory `KVCache.copy()` two-way
/// greedy output byte-identical to cold, long-range memory retained. Conclusions in
/// `docs/lessons/kv-fork-checkpoint-experiment-2026-09-17.md` and
/// `docs/decisions/BRANCH_FORK_PROTOCOL_DRAFT.md`.
///
/// Three cases: disk fork end to end (Runtime API + official telemetry), in-memory
/// ownership, and the production branch protocol (forkSessionBranch/delete/list + HTTP e2e).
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

    func testDeleteCheckpointMoveFailureLeavesBranchAndFilesUntouched() async throws {
        guard RuntimeTuning.branchCheckpointsEnabled else {
            throw XCTSkip("checkpoint lifecycle regression requires SIMIGO_BRANCH_CHECKPOINTS=1")
        }
        let store = FileManager.default.temporaryDirectory
            .appendingPathComponent("branch-delete-permission-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.path)
            try? FileManager.default.removeItem(at: store)
        }

        let storageKey = try AgentExecutionKey(
            agentId: nil, sessionId: "delete-permission", logicalBranchId: "main").storageKey
        let baseName = NativeMLX.cacheFileName(for: storageKey)
        let snapshot = store.appendingPathComponent(baseName + ".safetensors")
        let sidecar = store.appendingPathComponent(baseName + ".meta.json")
        XCTAssertTrue(FileManager.default.createFile(atPath: snapshot.path, contents: Data("kv".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: sidecar.path, contents: Data("meta".utf8)))

        let runtime = NativeMLX(
            info: ModelInfo(path: store.path, kind: .mlx),
            config: Self.greedyConfig())
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: store.path)

        do {
            _ = try await runtime.deleteSessionBranch(
                sessionId: "delete-permission", logicalBranchId: "main", in: store)
            XCTFail("read-only checkpoint store must refuse the quarantine move")
        } catch {
            XCTAssertTrue(FileManager.default.fileExists(atPath: snapshot.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
        }

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: store.path)
        let deleted = try await runtime.deleteSessionBranch(
            sessionId: "delete-permission", logicalBranchId: "main", in: store)
        XCTAssertTrue(deleted.hadCheckpointFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertTrue(deleted.remainingCheckpointBranches.isEmpty)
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
                sessionId: "missing-delete", logicalBranchId: "missing", in: store)
            XCTFail("deleting an unknown logical branch must fail")
        } catch let error as BranchLifecycleError {
            XCTAssertEqual(
                error,
                .branchUnknown(sessionId: "missing-delete", branchId: "missing"))
        }
    }

    func testConcurrentCheckpointDeleteHasSingleSuccessfulOwner() async throws {
        guard RuntimeTuning.branchCheckpointsEnabled else {
            throw XCTSkip("branch checkpoints are disabled")
        }
        let store = FileManager.default.temporaryDirectory
            .appendingPathComponent("branch-delete-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: store) }

        let key = try AgentExecutionKey(
            agentId: nil, sessionId: "delete-race", logicalBranchId: "feature")
        let cache = store.appendingPathComponent(
            NativeMLX.cacheFileName(for: key.storageKey) + ".safetensors")
        try Data([0x01, 0x02, 0x03]).write(to: cache)

        let runtime = NativeMLX(
            info: ModelInfo(path: store.path, kind: .mlx),
            config: Self.greedyConfig())
        let first = Task {
            try await runtime.deleteSessionBranch(
                sessionId: "delete-race", logicalBranchId: "feature", in: store)
        }
        let second = Task {
            try await runtime.deleteSessionBranch(
                sessionId: "delete-race", logicalBranchId: "feature", in: store)
        }

        var successCount = 0
        var unknownCount = 0
        do { _ = try await first.value; successCount += 1 }
        catch let error as BranchLifecycleError {
            if case .branchUnknown = error { unknownCount += 1 } else { throw error }
        }
        do { _ = try await second.value; successCount += 1 }
        catch let error as BranchLifecycleError {
            if case .branchUnknown = error { unknownCount += 1 } else { throw error }
        }

        XCTAssertEqual(successCount, 1, "only one concurrent DELETE may own the branch")
        XCTAssertEqual(unknownCount, 1, "the waiter must observe a typed not-found")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    }

    // MARK: - Disk fork end to end (Runtime API + official telemetry)

    /// BETA-AUDIT-1 R4-A (P1-C1 dynamic injection evidence): can today's Beta fail safely?
    ///
    /// W2 (new cache + old/alien transcript meta, both files individually valid):
    ///   → restore succeeds silently (fail-open) — a mismatch is taken as a normal checkpoint.
    /// W1 (truncated / corrupt .safetensors):
    ///   → restore throws (fail-closed).
    /// Missing meta:
    ///   → restore throws (fail-closed).
    /// C1 contract test (BETA-AUDIT-1 R5): checkpoint pairing consistency —
    /// mixed-generation pairs / truncation / absence all fail closed; semantic
    /// residue (W2b) is logged as a non-blocking witness.
    func testCheckpointPairMismatchFailsClosed() async throws {
        let modelPath = try Self.requireModel()
        let cfg = Self.greedyConfig()
        let info = ModelInfo(path: modelPath, kind: .mlx)
        let runtime = NativeMLX(info: info, config: cfg)
        let port = 18777
        try await runtime.start(info, port: port)
        defer { Task { await runtime.stop() } }

        func gen(_ branch: String, _ messages: [SimiGo.JSONValue]) async throws -> GenerationResult {
            let requestId = "mismatch-\(branch)-\(UUID().uuidString.prefix(8).lowercased())"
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

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mismatch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Real session + real checkpoint
        let baseMessages: [SimiGo.JSONValue] = [Self.systemMsg, Self.user(Self.baseCorpus())]
        _ = try await gen("main", baseMessages)
        let real = try await gen(
            "main", baseMessages + [Self.user("What number did I ask you to remember?")])
        XCTAssertFalse(real.text.isEmpty)
        _ = try await runtime.saveSessionCache(
            sessionId: "s", logicalBranchId: "main", to: dir)

        let mainKey = "default/s/main"
        let metaURL = dir.appendingPathComponent(
            NativeMLX.cacheFileName(for: mainKey) + ".meta.json")
        let cacheURL = dir.appendingPathComponent(
            NativeMLX.cacheFileName(for: mainKey) + ".safetensors")

        // ---- W2 injection: forge an alien transcript that never existed (each valid) ----
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let realMeta = try decoder.decode(
            SessionCacheMetadata.self, from: Data(contentsOf: metaURL))
        XCTAssertGreaterThanOrEqual(
            realMeta.history.count, 3, "真实 checkpoint 应含多轮 history")
        let fabricatedHistory: [SimiGo.JSONValue] = [
            Self.systemMsg,
            Self.user("fabricated question"),
            Self.assistant("fabricated reply"),
        ]
        var forgedMeta = realMeta
        forgedMeta.history = fabricatedHistory
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(forgedMeta).write(to: metaURL, options: .atomic)

        // ---- W2a unexpected window (C1 fix check): meta with a stale cacheSHA256 and the
        // new shape (= crash-between-files residue). The SHA guard must refuse mixed pairs.
        var stalePairMeta = realMeta
        stalePairMeta.cacheSHA256 = String(repeating: "0", count: 64)
        stalePairMeta.checkpointGeneration = "stale-generation"
        try encoder.encode(stalePairMeta).write(to: metaURL, options: .atomic)
        do {
            _ = try await runtime.loadSessionCache(
                sessionId: "s", logicalBranchId: "main", from: dir)
            XCTFail("W2a：陈旧 SHA/代际的配对不应 restore（fail-closed 修复必须保持）")
        } catch {
            // Expect: fail-closed (C1 fix in effect)
        }

        // ---- W2b semantic residue (logged, non-blocking): a forged transcript keeping the
        // real cacheSHA256/checkpointGeneration still restores — SHA/generation only prove
        // same-commit pairing, not transcript↔KV semantic agreement. The fix is C1's
        // tokenCount cross-check (E4 Position surface). Witness only, no assertion.
        try encoder.encode(forgedMeta).write(to: metaURL, options: .atomic)
        if let residual = try? await runtime.loadSessionCache(
            sessionId: "s", logicalBranchId: "main", from: dir) {
            XCTAssertEqual(
                residual.history.count, fabricatedHistory.count,
                "W2b 残留见证：伪造 transcript 被静默 restore（已登记非阻塞）")
        }

        // ---- W1 injection: truncate the .safetensors (corrupt data section) ----
        // Dynamic finding: header parses + arrays map lazily, so a truncated file does not
        // throw; corruption surfaces at the forward read in generation — fail-open like W2.
        let originalCache = try Data(contentsOf: cacheURL)
        try Data(originalCache.prefix(originalCache.count / 2))
            .write(to: cacheURL)
        // ---- C1 fix check: truncated safetensors fail closed (SHA/generation guard) ----
        do {
            _ = try await runtime.loadSessionCache(
                sessionId: "s", logicalBranchId: "main", from: dir)
            XCTFail("W1：截断 safetensors 不应静默 restore")
        } catch {
            // Expect: fail-closed (C1 fix in effect)
        }

        // ---- missing-meta injection ----
        try FileManager.default.removeItem(at: metaURL)
        do {
            _ = try await runtime.loadSessionCache(
                sessionId: "s", logicalBranchId: "main", from: dir)
            XCTFail("meta 缺失应 fail-closed（restore 抛出）")
        } catch {
            // Expect: fail-closed
        }
    }

    func testCheckpointForkRoundTrip() async throws {
        let modelPath = try Self.requireModel()
        let traceOffset = Self.traceLogByteLength()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kvfork-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let info = ModelInfo(path: modelPath, kind: .mlx)
        let runtime = NativeMLX(info: info, config: Self.greedyConfig())

        func gen(_ branch: String, _ messages: [SimiGo.JSONValue]) async throws -> GenerationResult {
            let requestId = "fork-\(branch)-\(UUID().uuidString.prefix(8).lowercased())"
            await RuntimeLifecycleCoordinator.shared.register(requestID: requestId, sessionID: "s")
            return try await runtime.generate(
                requestId: requestId,
                agentId: nil,
                sessionId: "s",
                logicalBranchId: branch,
                messages: messages,
                tools: nil,
                config: Self.greedyConfig()
            ) { _ in }
        }

        // base cold generation → session default/s/base (ledger = rendered prompt + a0)
        try await runtime.start(info, port: 18773)
        let baseMessages: [SimiGo.JSONValue] = [Self.systemMsg, Self.user(Self.baseCorpus())]
        let base = try await gen("base", baseMessages)
        let a0 = base.text
        XCTAssertFalse(a0.isEmpty, "base 生成不应为空")
        XCTAssertGreaterThan(
            base.usage?.promptTokens ?? 0, 2000,
            "base 语料应 ≥2k tokens，实际 \(base.usage?.promptTokens ?? 0)")

        // checkpoint: message boundary at the end of the base turn
        let snapshotURL = try await runtime.saveSessionCache(
            sessionId: "s", logicalBranchId: "base", to: dir)
        let snapSize = ((try? FileManager.default.attributesOfItem(
            atPath: snapshotURL.path))?[.size] as? NSNumber)?.intValue ?? 0
        XCTAssertGreaterThan(snapSize, 1_000_000, "checkpoint 应为 MB 级，实际 \(snapSize)B")

        // Snapshot cache matches arch: GDN hybrid has MambaCache, all-attention only KVCache.
        let configData = try? Data(contentsOf: URL(fileURLWithPath: modelPath + "/config.json"))
        let configObject = (try? JSONSerialization.jsonObject(with: configData ?? Data()))
            as? [String: Any]
        let modelType = configObject?["model_type"] as? String ?? "unknown"
        let isHybridGDN = modelType == "qwen3_5_moe" || modelType == "qwen3_next"
        let classes = try Self.snapshotCacheClasses(at: snapshotURL)
        let mambaCount = classes.filter { $0 == "MambaCache" }.count
        let attnCount = classes.filter { $0 == "KVCache" || $0 == "RotatingKVCache" }.count
        print("[fork-cap] model_type=\(modelType) MambaCache=\(mambaCount) attn=\(attnCount) total=\(classes.count)")
        if isHybridGDN {
            XCTAssertGreaterThanOrEqual(mambaCount, 8, "快照应携带 GDN(MambaCache) 状态，实际 \(mambaCount)")
            XCTAssertGreaterThanOrEqual(attnCount, 2, "快照应携带 attention KV，实际 \(attnCount)")
        } else {
            XCTAssertEqual(mambaCount, 0, "标准注意力模型不应有 MambaCache，实际 \(mambaCount)")
            XCTAssertGreaterThanOrEqual(attnCount, 8, "快照应携带全部 attention KV，实际 \(attnCount)")
        }

        // Branch: checkpoint copied under both storageKeys (disk load = separate instance).
        let baseKey = "default/s/base"
        for branch in ["forkA", "forkB"] {
            let branchKey = "default/s/\(branch)"
            for suffix in [".safetensors", ".meta.json"] {
                try FileManager.default.copyItem(
                    at: dir.appendingPathComponent(NativeMLX.cacheFileName(for: baseKey) + suffix),
                    to: dir.appendingPathComponent(NativeMLX.cacheFileName(for: branchKey) + suffix))
            }
        }

        // forkA: restore + two follow-up turns
        let metaA = try await runtime.loadSessionCache(
            sessionId: "s", logicalBranchId: "forkA", from: dir)
        XCTAssertEqual(metaA.history.count, 3, "恢复的 history 应为 [system, corpus, a0]")

        let withReply = baseMessages + [Self.assistant(a0)]
        let questionA =
            "Rewrite exactly this sentence and nothing else: The fork carries the prefix state."
        let forkA1 = try await gen("forkA", withReply + [Self.user(questionA)])
        XCTAssertFalse(forkA1.text.isEmpty, "forkA 首轮生成不应为空")
        let forkA2 = try await gen(
            "forkA", withReply + [Self.user(questionA), Self.assistant(forkA1.text),
                Self.user("Append the word DONE to your previous answer.")]
        )
        XCTAssertFalse(forkA2.text.isEmpty, "forkA 二轮生成不应为空")

        // forkB: same checkpoint + long-range memory probe
        _ = try await runtime.loadSessionCache(sessionId: "s", logicalBranchId: "forkB", from: dir)
        let questionB = "What number did I ask you to remember? Reply with only that number."
        let forkB = try await gen("forkB", withReply + [Self.user(questionB)])
        XCTAssertTrue(
            forkB.text.contains(Self.recallNumber),
            "forkB 应召回 \(Self.recallNumber)，实际：\(forkB.text)")

        // Cold reference and cold retry (same prompt, two paths)
        let coldA = try await gen("coldA", withReply + [Self.user(questionA)])
        let retr = try await gen("retr", withReply + [Self.user(questionB)])

        await runtime.stop()

        // ---- Acceptance (read official telemetry per branch within the trace window) ----
        let lines = try Self.traceLines(after: traceOffset)

        func modes(_ branch: String) -> [String] {
            lines.compactMap { line -> String? in
                guard line.contains("session=s/\(branch) "),
                    let range = line.range(of: " mode=")
                else { return nil }
                let value = line[range.upperBound...].prefix { $0.isLetter || $0 == "-" }
                return value.isEmpty ? nil : String(value)
            }
        }

        XCTAssertEqual(modes("base"), ["cold"], "base 首生成应为 cold")
        // After pooling: a same-content branch copy hits content-addressed admission (the
        // same RepresentationRef's poolBind) → restore, not cold. This is F3 economics
        // showing up on copied branches.
        XCTAssertEqual(modes("coldA"), ["restore"], "coldA 同内容 → 池 restore")
        XCTAssertEqual(modes("retr"), ["restore"], "retr 同内容 → 池 restore")
        // After the ledger fix chain (ce9e056..6d01a13): a restored branch bootstraps an
        // aligned ledger and takes a true warm extend, no longer fragment-continuation.
        XCTAssertEqual(modes("forkA"), ["extend", "extend"], "恢复分支应暖 extend")
        XCTAssertEqual(modes("forkB"), ["extend"])

        // checkpoint ledger = base prompt + generated tail; the official generationTokens
        // count may exclude the stop token (±2 tolerance; real truncation differs by 1000s).
        let baseLedger = (base.usage?.promptTokens ?? -1) + (base.usage?.generationTokens ?? -1)
        let forkALedger = Int(
            Self.field(in: lines, sessionKey: "s/forkA", "cacheTokens").first ?? "") ?? -1
        let forkBLedger = Int(
            Self.field(in: lines, sessionKey: "s/forkB", "cacheTokens").first ?? "") ?? -1
        XCTAssertTrue(
            abs(forkALedger - baseLedger) <= 2,
            "checkpoint 账本应≈base prompt+生成（±2 口径差），实际 \(forkALedger) vs \(baseLedger)")
        XCTAssertEqual(forkBLedger, forkALedger, "forkB 载入的是同一 checkpoint")
        for (branch, turns) in [("forkA", 2), ("forkB", 1)] {
            let prompts = Self.field(in: lines, sessionKey: "s/\(branch)", "promptTokens")
                .compactMap(Int.init)
            XCTAssertEqual(prompts.count, turns, "\(branch) 应有 \(turns) 轮生成")
            XCTAssertLessThan(
                prompts.max() ?? .max, 400,
                "\(branch) 每轮只应预填新增问句（<400 tok），实际 \(prompts)")
        }

        XCTAssertFalse(
            lines.contains { $0.contains("reuseMiss") },
            "不应出现 SimiGo 复用闸门 miss")
        XCTAssertFalse(
            lines.contains { $0.contains("fork@common") },
            "不应出现活会话渲染分叉（fork-no-rewind）")

        // Output: greedy branch is byte-identical to cold; same-prompt cold retry costs 3x+.
        XCTAssertEqual(
            forkA1.text, coldA.text,
            "forkA 与 coldA 输出应逐字一致\nforkA: \(forkA1.text)\ncoldA: \(coldA.text)")
        XCTAssertEqual(
            forkB.text, retr.text,
            "forkB 与 retr 输出应逐字一致\nforkB: \(forkB.text)\nretr: \(retr.text)")
        // usage.cachedPromptTokens passes through the official 0 on restore — pool economics
        // is evidenced by the trace's cacheEff (full hit = 1.00).
        let retrCacheEff = Double(
            Self.field(in: lines, sessionKey: "s/retr", "cacheEff").first ?? "") ?? 0
        XCTAssertGreaterThanOrEqual(
            retrCacheEff, 0.9,
            "池 restore 应近满命中（delta 仅为最后一条消息），实际 cacheEff=\(retrCacheEff)")
        // The old "fork TTFT < cold/3" assertion is retired: retr is already pool-restored.
        // Code-level fork economics lives in battery F3 D3 (real delta prefill < 200).
        // Here only a single sanity remains: forkB faster than base's true cold run.
        XCTAssertLessThan(
            forkB.usage?.ttftSeconds ?? .greatestFiniteMagnitude,
            base.usage?.ttftSeconds ?? .greatestFiniteMagnitude,
            "forkB 应快于 base 真冷")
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
        let store = NativeMLX.defaultBranchCheckpointStore()
        let forkMeta = try await runtime.forkSessionBranch(
            sessionId: "s", sourceBranch: "main", targetBranch: "alt")
        XCTAssertEqual(forkMeta.history.count, 3, "fork 元数据应携带源分支 history")

        // STEP-10 R2: the fork point rides on the return value (fork event descriptor);
        // on-disk persistence happens at the child's first successful turn's per-turn save.
        let returnedForkPoint = try XCTUnwrap(
            forkMeta.forkPoint, "fork 返回值必须携带 fork 点")
        XCTAssertEqual(returnedForkPoint.sourceStorageKey, "default/s/main")
        XCTAssertEqual(returnedForkPoint.atMessage, 3)
        XCTAssertGreaterThan(returnedForkPoint.atToken, 0)

        // STEP-10 R3: the child binds the fork point's .residentKV RepresentationRef in
        // ExecutionBindingRegistry; the parent's pool binding is not superseded.
        let altKey = try AgentExecutionKey(
            agentId: nil, sessionId: "s", logicalBranchId: "alt")
        let childBinding = try XCTUnwrap(
            NativeMLXPrefixPool.shared.bindings.currentBinding(
                executionID: altKey.storageKey),
            "child fork binding 必须已登记")
        XCTAssertEqual(childBinding.ref.kind, .residentKV)
        XCTAssertEqual(childBinding.ref.boundLength, returnedForkPoint.atToken)
        XCTAssertNotEqual(childBinding.executionID, returnedForkPoint.sourceStorageKey)

        // alt branch follow-up: increment only + memory recall
        let questionB = "What number did I ask you to remember? Reply with only that number."
        let alt = try await gen("alt", withReply + [Self.user(questionB)])
        XCTAssertTrue(
            alt.text.contains(Self.recallNumber),
            "alt 分支应召回 \(Self.recallNumber)，实际：\(alt.text)")
        XCTAssertLessThan(
            alt.usage?.promptTokens ?? .max, 400,
            "alt 只应预填增量，实际 \(alt.usage?.promptTokens ?? -1)")

        // v2.1.1 contract: the child's first successful turn's per-turn save yields a durable
        // pair whose meta carries forkPoint lineage (pendingForkPoint stamped in performSave).
        let altMetaURL = store.appendingPathComponent(
            NativeMLX.cacheFileName(for: altKey.storageKey) + ".meta.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let stamped = try decoder.decode(
            SessionCacheMetadata.self, from: Data(contentsOf: altMetaURL))
        let stampedForkPoint = try XCTUnwrap(
            stamped.forkPoint, "child 首轮落盘的 meta 必须携带 fork 点")
        XCTAssertEqual(stampedForkPoint.sourceStorageKey, returnedForkPoint.sourceStorageKey)
        XCTAssertEqual(stampedForkPoint.atToken, returnedForkPoint.atToken)
        XCTAssertNotNil(stamped.checkpointGeneration, "落盘 meta 必须有 generation 证明")

        // list: live holds both main and alt
        let listing = runtime.listSessionBranches(sessionId: "s")
        XCTAssertTrue(listing.liveBranches.contains("main"), "live 应含 main：\(listing.liveBranches)")
        XCTAssertTrue(listing.liveBranches.contains("alt"), "live 应含 alt：\(listing.liveBranches)")

        // delete: reclaim alt (KV freed + checkpoint cleaned)
        try await runtime.deleteSessionBranch(sessionId: "s", logicalBranchId: "alt")
        let altPrefix = NativeMLX.cacheFileName(for: "default/s/alt")
        let residue = ((try? FileManager.default.contentsOfDirectory(atPath: store.path)) ?? [])
            .filter { $0.hasPrefix(altPrefix) }
        XCTAssertTrue(residue.isEmpty, "delete 后不应有 checkpoint 残留：\(residue)")
        // STEP-10 lifecycle: delete detaches the child binding (Gate C:
        // detach is an operation; the row history remains, active clears).
        XCTAssertNil(
            NativeMLXPrefixPool.shared.bindings.currentBinding(
                executionID: altKey.storageKey),
            "delete 后 child binding 必须已 detach")
        XCTAssertFalse(
            runtime.listSessionBranches(sessionId: "s").liveBranches.contains("alt"),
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

        // e2e checkpoint is in the default store; the delete endpoint should have cleaned it
        let e2ePrefix = NativeMLX.cacheFileName(for: "default/s/e2e")
        let e2eResidue = ((try? FileManager.default.contentsOfDirectory(atPath: store.path)) ?? [])
            .filter { $0.hasPrefix(e2ePrefix) }
        XCTAssertTrue(e2eResidue.isEmpty, "e2e 分支删除后不应有残留：\(e2eResidue)")

        await runtime.stop()
    }

    // MARK: - Helpers

    private static let traceLogURL = ManagedPaths.logs
        .appendingPathComponent("native_mlx_trace.log")

    private static func field(
        in lines: [String], sessionKey: String, _ name: String
    ) -> [String] {
        lines.compactMap { line -> String? in
            guard line.contains("session=\(sessionKey) "),
                let range = line.range(of: " \(name)=")
            else { return nil }
            let value = line[range.upperBound...].prefix { !$0.isWhitespace }
            return value.isEmpty ? nil : String(value)
        }
    }

    private static func traceLogByteLength() -> Int {
        RuntimeTraceLogger.shared.flush()
        return ((try? FileManager.default.attributesOfItem(atPath: traceLogURL.path))?[.size]
            as? NSNumber)?.intValue ?? 0
    }

    private static func traceLines(after byteOffset: Int) throws -> [String] {
        RuntimeTraceLogger.shared.flush()
        let data = try Data(contentsOf: traceLogURL)
        guard data.count > byteOffset else { return [] }
        return String(decoding: data.suffix(from: byteOffset), as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)
    }

    /// Parse the safetensors header written by official savePromptCache (8B LE length + JSON),
    /// returning the ordered cache class names (keyed "2.i" in the meta).
    private static func snapshotCacheClasses(at url: URL) throws -> [String] {
        let data = try Data(contentsOf: url)
        guard data.count > 24 else {
            throw SnapshotFormatError("快照过小：\(data.count)B")
        }
        let headerLength = Int(
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self) }
                .littleEndian)
        let headerEnd = 8 + headerLength
        guard headerEnd > 8, headerEnd <= data.count else {
            throw SnapshotFormatError("快照头长度非法：\(headerLength)")
        }
        guard
            let header = try JSONSerialization.jsonObject(
                with: data.subdata(in: 8 ..< headerEnd)) as? [String: Any],
            let metadata = header["__metadata__"] as? [String: String]
        else {
            throw SnapshotFormatError("快照头缺少 __metadata__（官方 savePromptCache 约定）")
        }
        return metadata
            .filter { $0.key.hasPrefix("2.") }
            .sorted { $0.key.compare($1.key, options: .numeric) == .orderedAscending }
            .map { $0.value }
    }
    /// BETA-AUDIT-1 R5-C1 (W2 injection measured): crash-residue shape — a new-generation
    /// .safetensors overwrites the old pair (old meta kept) → restore must fail closed
    /// (the SHA guard refuses mixed-generation pairs).
    func testCheckpointGenerationMismatchFailsClosed() async throws {
        let modelPath = try Self.requireModel()
        let cfg = Self.greedyConfig()
        let info = ModelInfo(path: modelPath, kind: .mlx)
        let runtime = NativeMLX(info: info, config: cfg)
        let port = 18779
        try await runtime.start(info, port: port)
        defer { Task { await runtime.stop() } }

        func gen(_ messages: [SimiGo.JSONValue]) async throws -> GenerationResult {
            let requestId = "g1m-\(UUID().uuidString.prefix(8).lowercased())"
            await RuntimeLifecycleCoordinator.shared.register(requestID: requestId, sessionID: "s")
            return try await runtime.generate(
                requestId: requestId, agentId: nil, sessionId: "s",
                logicalBranchId: "main", messages: messages, tools: nil,
                config: cfg) { _ in }
        }

        let dirA = FileManager.default.temporaryDirectory
            .appendingPathComponent("g1m-a-\(UUID().uuidString)", isDirectory: true)
        let dirB = FileManager.default.temporaryDirectory
            .appendingPathComponent("g1m-b-\(UUID().uuidString)", isDirectory: true)
        for d in [dirA, dirB] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        defer {
            for d in [dirA, dirB] {
                try? FileManager.default.removeItem(at: d)
            }
        }

        let baseMessages: [SimiGo.JSONValue] = [Self.systemMsg, Self.user(Self.baseCorpus())]
        _ = try await gen(baseMessages)
        // G1 pair: directory A (G1 cache + G1 meta/SHA_A)
        _ = try await runtime.saveSessionCache(sessionId: "s", logicalBranchId: "main", to: dirA)
        // advance the session (G2 state)
        _ = try await gen(baseMessages + [
            Self.assistant("OK"),
            Self.user("Add one more sentence."),
        ])
        // G2 pair: directory B (G2 cache + G2 meta/SHA_B)
        _ = try await runtime.saveSessionCache(sessionId: "s", logicalBranchId: "main", to: dirB)

        // W2 injection: new cache (G2) overwrites directory A, old meta (G1/SHA_A) kept —
        // i.e. the crash-between-files disk residue shape.
        let aCache = dirA.appendingPathComponent(
            NativeMLX.cacheFileName(for: "default/s/main") + ".safetensors")
        let bCache = dirB.appendingPathComponent(
            NativeMLX.cacheFileName(for: "default/s/main") + ".safetensors")
        try FileManager.default.removeItem(at: aCache)
        try FileManager.default.copyItem(at: bCache, to: aCache)

        // restore: the SHA guard must refuse the mixed pair (fail-closed)
        do {
            _ = try await runtime.loadSessionCache(
                sessionId: "s", logicalBranchId: "main", from: dirA)
            XCTFail("混代对（G2 cache + G1 meta）不应静默 restore")
        } catch {
            // Expect: fail-closed (SHA/generation guard)
        }
    }

    /// BETA-AUDIT-1 R5-C3 (fork/source generation race seam): the fork transaction must
    /// hold the source generation gate until done — no fork may finish during a long generation.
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

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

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
                sessionId: "s", sourceBranch: "main", targetBranch: "alt", in: dir)
        }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let forkStillBlocked = await forkFinished.get()
        XCTAssertFalse(
            forkStillBlocked,
            "fork 不能在 source generation 持 gate 期间完成（skew window 复发）")

        // fork runs only after generation releases; forkPoint must record the source state
        let genResult = try await genTask.value
        XCTAssertFalse(genResult.text.isEmpty)
        let forkMeta = try await forkTask.value
        XCTAssertEqual(
            forkMeta.forkPoint?.sourceStorageKey, "default/s/main",
            "child fork point 必须记录 source execution")
        XCTAssertGreaterThan(
            forkMeta.forkPoint?.atToken ?? 0, 0, "fork 点必须持久化")
    }

}

/// Snapshot format error (thrown with context if the savePromptCache contract breaks).
private struct SnapshotFormatError: LocalizedError, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
    var description: String { message }
}
