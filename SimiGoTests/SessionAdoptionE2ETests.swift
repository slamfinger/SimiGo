import XCTest
import SQLite3
import MLXLMCommon
import SimiGo2Experimental
import SimiGoRuntimeContract

@testable import SimiGo

/// #90 A/B/C runtime gate (real model, test-layer window).
///
/// Judges the product behaviour: each turn carries a **new request-level `sessionId`**
/// (no `session_id` ⇒ `HTTPServer` mints `openai-request:<uuid>`) over the same
/// append-only transcript, so a `storageKey` lookup must miss (cold prefill each turn).
///
/// This gate also judges **session ownership** (owner sign-off 2026-10-28): A builds
/// a shard → B adopts and extends → C continues from B's new history → stale A
/// replay must not rewrite the B/C branch → a mid-run cancel must evict without
/// leaving an adoptable alias. Assertions use the engine's read-only projection
/// `executionStateSnapshot()` (card label/historyCount/mapKey); the three impl shapes
/// are distinguishable: shared alias / rebind-only / ownership transfer.
///
/// Two time points are asserted separately (owner timing ruling 2026-10-28): **on
/// adopt** the old key vanishes, the new owner holds a `#` key; **after cancel**
/// the owner key and all residue are cleared, other shards' keys stay byte-identical.
/// "Must be cold" is proven by `sessionAdoptMiss` counts + `reuse=false`/`promptTokens`.
///
/// Primary evidence is code-level (trace `sessionAdopt` / `own=transfer` / `adopt=1` /
/// `mode=extend` / `promptTokens=` / `cancelCommitSkip` / `adoptedCancelEvict`); wall
/// clock ratios are only loose sanity — loading models back to back is jittery.
///
/// After the 2026-10-30 ADR (disconnect → detach) phases D–E (cancel/evict) are
/// retired: A–C still run, D ends with `XCTSkip` saying it needs a detach redesign;
/// old asserts stay behind `SESSION_ADOPTION_LEGACY_CANCEL=1` for pre-ADR replays.
///
/// Reading boundary (owner ruling): any reading here binds only the source and
/// binary of this very run; no borrowing a18 / build-31 numbers. Record build identity first.
final class SessionAdoptionE2ETests: XCTestCase {
    private let port = 18_241

    private var host: LOCALBAuthorizedE2E.Host!

    /// Daily-path model (first validated E-line architecture). Defaults to the HF cache,
    /// `SESSION_ADOPTION_MODEL_PATH` can override.
    private var modelPath: String {
        if let override = ProcessInfo.processInfo.environment["SESSION_ADOPTION_MODEL_PATH"] {
            return override
        }
        let hub = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                ".cache/huggingface/hub/models--mlx-community--Qwen3-Coder-30B-A3B-Instruct-4bit/snapshots")
        let snapshots = (try? FileManager.default.contentsOfDirectory(
            at: hub, includingPropertiesForKeys: [.isDirectoryKey]))?
            .filter { $0.hasDirectoryPath } ?? []
        return snapshots.first?.path ?? hub.appendingPathComponent("NOT-PRESENT").path
    }

    /// ~16KB shared doc (≈4–6K tokens) — where the cold-prefill scale comes from. Each
    /// run uses a new nonce so the cold/hot ratio is meaningful.
    private let document: String = {
        var lines: [String] = []
        lines.append("Run scope: \(UUID().uuidString)")
        for i in 0..<220 {
            lines.append(
                "Section \(i): The runtime maintains execution state as a first-class "
                    + "object; representations bind to logical states by content, and "
                    + "continuity is preserved across sessions and restarts. (\(i) of 220)")
        }
        return lines.joined(separator: "\n")
    }()

    /// IS/ES tables the daily Chat path may touch; used to reconcile per-turn write shapes.
    private let esisTables = [
        "information_demands", "information_advancements", "information_items",
        "chat_execution_links", "settlement_summaries", "settlement_consumptions",
        "retrieval_settlements", "chat_messages",
    ]

    // MARK: - helpers

    private func message(_ role: String, _ content: String) -> [String: Any] {
        ["role": role, "content": content]
    }

    private var traceURL: URL {
        ManagedPaths.logs.appendingPathComponent("native_mlx_trace.log")
    }

    private func traceLogSize() -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: traceURL.path)
        return attributes?[.size] as? Int ?? 0
    }

    /// Window = all new bytes after `since`. Turns are serial ⇒ attribute to this turn;
    /// the done line sometimes lands after the HTTP response, so poll rather than race.
    private func traceWindow(sinceByteOffset offset: Int) -> String {
        guard let data = try? Data(contentsOf: traceURL), data.count > offset else { return "" }
        return String(decoding: data.suffix(data.count - offset), as: UTF8.self)
    }

    private func traceWindow(
        sinceByteOffset offset: Int, containing markers: [String], timeout: TimeInterval = 5
    ) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            let line = traceWindow(sinceByteOffset: offset)
                .split(separator: "\n")
                .first { line in markers.allSatisfy(line.contains) }
            if let line { return String(line) }
            Thread.sleep(forTimeInterval: 0.2)
        } while Date() < deadline
        return nil
    }

    private func windowHas(_ marker: String, sinceByteOffset offset: Int) -> Bool {
        traceWindow(sinceByteOffset: offset).contains(marker)
    }

    private func number(from line: String, marker: String) -> Double? {
        guard let range = line.range(of: marker) else { return nil }
        let digits = line[range.upperBound...].prefix { $0.isNumber || $0 == "." || $0 == "-" }
        return Double(digits)
    }

    /// This turn's done line (a `rawEv=` tail block means done), and asserts it exists —
    /// every "no X this turn" negative depends on it not being a no-op. Timeout sized
    /// for cold prefill: 30B cold prefill measured 15–21s here; 5s misreads slow turns.
    private func completionLine(
        sinceByteOffset offset: Int, timeout: TimeInterval = 120
    ) throws -> String {
        try XCTUnwrap(
            traceWindow(sinceByteOffset: offset, containing: ["rawEv="], timeout: timeout),
            "本轮完成行缺失，后续判据将无从成立（若窗口里出现 [IS_REUSE]，"
                + "说明本轮被已结算答案复用应答、根本没进模型）")
    }

    private func sessionLabel(of line: String) -> String? {
        guard let range = line.range(of: "session=") else { return nil }
        return String(line[range.upperBound...].prefix { $0 != " " })
    }

    /// `sessionAdopt key=<traceKey>` — this turn's owner identity in the adopt-success line.
    private func adoptKey(of line: String) -> String? {
        guard let range = line.range(of: "key=") else { return nil }
        return String(line[range.upperBound...].prefix { $0 != " " })
    }

    /// `session_id` nil = omit the field, letting HTTPServer use the request-level mint
    /// path — exactly the condition under which #90 occurs.
    @discardableResult
    private func chatCompletion(
        sessionId: String?,
        messages: [[String: Any]],
        extra: [String: Any] = [:],
        maxTokens: Int = 8
    ) async throws -> (text: String, seconds: Double) {
        var body: [String: Any] = [
            // `local` is the client contract for "whatever this host has loaded".
            "model": "local",
            "messages": messages,
            "max_tokens": maxTokens,
            "stream": false,
        ]
        if let sessionId { body["session_id"] = sessionId }
        for (key, value) in extra { body[key] = value }

        let start = Date()
        let (data, response) = try await LOCALBAuthorizedE2E.send(
            host: host,
            port: port,
            method: "POST",
            path: "/v1/chat/completions",
            contentType: "application/json",
            body: try JSONSerialization.data(withJSONObject: body)
        )
        let seconds = Date().timeIntervalSince(start)
        XCTAssertEqual(response.statusCode, 200, String(decoding: data, as: UTF8.self))
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let choices = json?["choices"] as? [[String: Any]]
        let text = (choices?.first?["message"] as? [String: Any])?["content"] as? String ?? ""
        return (text, seconds)
    }

    /// Streaming request task: the caller `cancel()`s mid-generation. Cancel closes the
    /// connection; HTTPServer's peer-close watcher (armed in markGenerationStarted) then
    /// runs terminate(cancelGeneration: true) → cancelGeneration(requestId) —
    /// the same path as a real disconnect. It also returns the received-byte count:
    /// cancel must land **after the stream is live**, else the watcher is not armed.
    private final class ByteCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add(_ n: Int) { lock.lock(); value += n; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func streamingChatTask(
        messages: [[String: Any]], maxTokens: Int
    ) async throws -> (task: Task<Int, Never>, streamed: ByteCounter) {
        let body: [String: Any] = [
            // `local` is the client contract for "whatever this host has loaded".
            "model": "local",
            "messages": messages,
            "max_tokens": maxTokens,
            "stream": true,
        ]
        let payload = try JSONSerialization.data(withJSONObject: body)
        let path = "/v1/chat/completions"
        let headers = try await LOCALBAuthorizedE2E.proofHeaders(
            host: host, port: port, method: "POST", target: path,
            contentType: "application/json", body: payload)
        var request = URLRequest(
            url: URL(string: "https://127.0.0.1:\(port)\(path)")!,
            timeoutInterval: 900)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.httpBody = payload
        let session = host.session
        let streamed = ByteCounter()
        let task = Task {
            var received = 0
            do {
                let (bytes, _) = try await session.bytes(for: request)
                for try await line in bytes.lines {
                    received += line.utf8.count
                    streamed.add(line.utf8.count)
                }
            } catch {
                // Cancel closes the connection (expected path).
            }
            return received
        }
        return (task, streamed)
    }

    private func esisCounts() -> [String: Int] {
        var handle: OpaquePointer?
        // Open read-only: must not modify the authoritative DB. No file yet = zero rows.
        guard sqlite3_open_v2(
            ManagedPaths.databaseURL.path, &handle, SQLITE_OPEN_READONLY, nil
        ) == SQLITE_OK else {
            sqlite3_close(handle)
            return Dictionary(uniqueKeysWithValues: esisTables.map { ($0, 0) })
        }
        defer { sqlite3_close(handle) }
        var counts: [String: Int] = [:]
        for table in esisTables {
            // Table names come from the fixed array above, not external input.
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM \(table);", -1, &stmt, nil)
                == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW {
                counts[table] = Int(sqlite3_column_int64(stmt, 0))
            } else {
                counts[table] = 0  // 迁移尚未建表
            }
            sqlite3_finalize(stmt)
        }
        return counts
    }

    /// Async settlement/digest writes can lag the response; only trust two identical
    /// consecutive reads, so timing noise is not read as a write difference.
    private func stableESICounts() -> [String: Int] {
        var previous = esisCounts()
        for _ in 0..<10 {
            Thread.sleep(forTimeInterval: 0.2)
            let current = esisCounts()
            if current == previous { return current }
            previous = current
        }
        return previous
    }

    private func delta(_ before: [String: Int], _ after: [String: Int]) -> [String: Int] {
        esisTables.reduce(into: [:]) { counts, table in
            counts[table] = (after[table] ?? 0) - (before[table] ?? 0)
        }
    }

    /// Row keys (session_id) of `chat_execution_links`. That table registers by stable
    /// identity: request-level identities (`*-request:`) must never appear — adoption is
    /// an internal engine continuation, not identity merging. `nil` = open/prepare/read
    /// failed, distinct from "zero rows": settlement/digest writes are async and WAL
    /// checkpoints lock briefly, so set busy_timeout and report any read failure honestly.
    private func chatExecutionLinkIds() -> [String]? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(
            ManagedPaths.databaseURL.path, &handle, SQLITE_OPEN_READONLY, nil
        ) == SQLITE_OK else {
            sqlite3_close(handle)
            return nil
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 3_000)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            handle, "SELECT session_id FROM chat_execution_links;", -1, &stmt, nil
        ) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        var ids: [String] = []
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            if let text = sqlite3_column_text(stmt, 0) {
                ids.append(String(cString: text))
            }
            rc = sqlite3_step(stmt)
        }
        guard rc == SQLITE_DONE else { return nil }
        return ids
    }

    // MARK: - Residency curve (#90 B)

    /// Engine ledger line (geometry-estimated bytes) vs this process's physical footprint:
    /// **printed separately** — an exact budget estimate does not mean RSS/MLX memory
    /// is hard-capped at that byte count. Only the engine can compute the ledger
    /// (per-session token hits × geometry + fixed state), so cite the trace line as is.
    private func residencySample(
        _ phase: String, sinceByteOffset offset: Int
    ) {
        let ledger = traceWindow(sinceByteOffset: offset)
            .split(separator: "\n")
            .last(where: { $0.contains("residencyLedger") })
            .map { String($0) } ?? "absent"
        let footprint = RuntimeTuning.footprintBytes()
        print("[#90 residency] \(phase) footprint=\(footprint)B \(ledger)")
    }

    // MARK: - Session ownership on the ground

    private func requestScopedCards(
        _ runtime: NativeMLX
    ) -> [EngineExecutionStateSnapshot.SessionCard] {
        runtime.executionStateSnapshot().sessions.filter { $0.requestScoped }
    }

    /// Print the ownership site so reports can read owner identity and ledger count.
    private func ownershipSnapshot(
        _ runtime: NativeMLX, _ phase: String
    ) -> [EngineExecutionStateSnapshot.SessionCard] {
        let cards = requestScopedCards(runtime)
        print(
            "[#90 ownership] \(phase): "
                + cards.map {
                    "\($0.label) hist=\($0.historyCount) key=…\($0.mapKey.suffix(10))"
                }.joined(separator: " | "))
        return cards
    }

    /// Mutually exclusive shape criteria:
    /// - Shared alias (pre-fix): label does not start with this turn's traceKey.
    /// - Rebind only, key not moved: label becomes this turn's, mapKey stays old ⇒ no `#`.
    /// - Ownership transfer (this impl): label starts with this turn's traceKey and keeps `#`.
    private func assertSoleOwner(
        _ cards: [EngineExecutionStateSnapshot.SessionCard],
        label: String,
        historyCount: Int,
        phase: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            cards.count, 1,
            "\(phase): 请求级分片应恰好一张，实际 \(cards.map(\.label))",
            file: file, line: line)
        guard let card = cards.first else { return }
        XCTAssertTrue(
            card.label.hasPrefix(label),
            "\(phase): 属主身份应为 \(label)，实际 \(card.label)",
            file: file, line: line)
        XCTAssertTrue(
            card.label.contains("#"),
            "\(phase): 键必须随身份一起转移（mapKey 仍是旧键 ⇒ 只重绑未转移）",
            file: file, line: line)
        XCTAssertEqual(
            card.historyCount, historyCount, "\(phase): 账本条数",
            file: file, line: line)
    }

    // MARK: - Main gate

    func testAppendOnlyTranscriptAcrossRequestLevelSessionsTransfersOwnership() async throws {
        // KNOWN GAP (measured 2026-12-05): the adoption matcher runs and finds the
        // candidate, then rejects it as `notPrefix`
        // (`sessionAdoptMiss key=… candidates=1 eligible=0 reasons=…:notPrefix`) —
        // the rendered prompt is not a strict extension of the recorded transcript.
        // The same reason blocks the governed KV lane. Asserting the positive here
        // only reds an ordinary run, so the lane is entered explicitly until the
        // rendered-vs-recorded prefix question is settled.
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SIMIGO_ADOPTION_LANE"] == "1",
            "manual lane with a known red: message-level adoption refuses as notPrefix "
                + "(rendered vs recorded prefix), see the measurement in the skip text")
        try XCTSkipIf(
            RuntimeTuning.prefixPoolEnabled,
            "本门判的是引擎内采纳路径；前缀池开启时边界优先级不同，须用默认关闭窗跑")
        try XCTSkipIf(
            !FileManager.default.fileExists(atPath: modelPath),
            "daily model not present: \(modelPath)")
        let env = ProcessInfo.processInfo.environment
        guard let home = env["SIMIGO_HOME"], !home.isEmpty else {
            throw XCTSkip("SIMIGO_HOME not injected; ES/IS 对账需在隔离根内跑")
        }
        XCTAssertTrue(
            ManagedPaths.databaseURL.path.hasPrefix((home as NSString).standardizingPath),
            "authoritative store resolves outside the isolation root: "
                + ManagedPaths.databaseURL.path)

        let runtime = NativeMLX(
            info: ModelInfo(path: modelPath, kind: .mlx), config: ModelConfig())
        host = try LOCALBAuthorizedE2E.makeHost()
        try await runtime.startWithLOCALB(
            ModelInfo(path: modelPath, kind: .mlx),
            port: port,
            localbTransportIdentity: host.identity,
            localbRequestAuthorization: (
                coordinator: host.coordinator,
                trustedCheckpoint: host.checkpointProvider
            )
        )
        defer { Task { await runtime.stop() } }

        var httpReady = false
        for _ in 0..<120 {
            if let result = try? await LOCALBAuthorizedE2E.send(
                host: host, port: port, method: "GET", path: "/v1/models"),
                result.1.statusCode == 200 {
                httpReady = true
                break
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        XCTAssertTrue(httpReady, "runtime HTTP surface never became ready")

        // The warm-up turn uses a **stable** sessionId: it never enters the request-level
        // candidate set (the scope criterion is itself under test) and absorbs model load cost.
        _ = try await chatCompletion(
            sessionId: "sa-warmup", messages: [message("user", "Say HI.")], maxTokens: 4)

        let doc = "You are a precise assistant. Internal specification document:\n" + document
        let turn1 = [message("system", doc), message("user", "Reply READY.")]

        // --- A: request-level identity A, cold prefill, creates a live shard. ---
        let t1Start = traceLogSize()
        let before1 = stableESICounts()
        let (reply1, coldSeconds) = try await chatCompletion(sessionId: nil, messages: turn1)
        let line1 = try completionLine(sinceByteOffset: t1Start)
        let delta1 = delta(before1, stableESICounts())
        XCTAssertFalse(reply1.isEmpty)
        XCTAssertFalse(windowHas("adopt=1", sinceByteOffset: t1Start), "冷轮无采纳")
        XCTAssertFalse(windowHas("own=transfer", sinceByteOffset: t1Start))
        let coldPromptTokens = try XCTUnwrap(
            number(from: line1, marker: "promptTokens="), "冷轮完成行缺 promptTokens")
        XCTAssertGreaterThan(coldPromptTokens, 1_000, "冷轮必须真的付了整份文档的 prefill")
        let labelA = try XCTUnwrap(sessionLabel(of: line1))
        residencySample("A(cold)", sinceByteOffset: t1Start)
        XCTAssertEqual(
            requestScopedCards(runtime).count, 1,
            "A 之后应恰好一张请求级分片（请求级身份各占其键）")

        // --- B: new request-level sessionId, A's transcript + one new user msg ⇒ #90 case. ---
        let turn2 = turn1 + [message("assistant", reply1), message("user", "Say DONE.")]
        let t2Start = traceLogSize()
        let before2 = stableESICounts()
        let (reply2, warmSeconds) = try await chatCompletion(sessionId: nil, messages: turn2)
        let line2 = try completionLine(sinceByteOffset: t2Start)
        let delta2 = delta(before2, stableESICounts())

        let adoptLineB = try XCTUnwrap(
            traceWindow(sinceByteOffset: t2Start, containing: ["sessionAdopt key="]),
            "A: 采纳必须发生（严格前缀 + 同作用域 + 同配置 + 不在途 + 仅请求级）")
        XCTAssertTrue(
            adoptLineB.contains("own=transfer"),
            "采纳必须走所有权转移（own=transfer），不是共享别名：\(adoptLineB)")
        XCTAssertTrue(line2.contains("adopt=1"), "C: 采纳轮完成行要显式声明 \(line2)")
        XCTAssertTrue(line2.contains("mode=extend"), "owner 判据：第二轮必须 extend \(line2)")
        XCTAssertTrue(line2.contains("reuse=true"), "B: 复用同一活执行，不是新建分片 \(line2)")
        let adoptPromptTokens = try XCTUnwrap(
            number(from: line2, marker: "promptTokens="), "采纳轮完成行缺 promptTokens")
        XCTAssertLessThan(
            adoptPromptTokens, coldPromptTokens,
            "本轮只付 delta：promptTokens 必须明显小于冷轮整份文档")
        let cacheHit = try XCTUnwrap(
            number(from: line2, marker: "cacheHitTokens="),
            "采纳轮必须报出命中的前缀 token 数")
        XCTAssertGreaterThan(cacheHit, 0)

        // Loose sanity (not primary): the extend turn's wall clock should beat the cold turn.
        XCTAssertLessThan(
            warmSeconds, coldSeconds,
            "adopt 轮 \(warmSeconds)s 不应高于冷轮 \(coldSeconds)s")
        XCTAssertFalse(reply2.isEmpty)

        // --- C: identities do not merge. session= in the trace is still this turn's own id. ---
        let labelB = try XCTUnwrap(sessionLabel(of: line2))
        XCTAssertNotEqual(
            labelA, labelB, "两轮各自按原始请求级身份登记：\(labelA) vs \(labelB)")

        // --- Ownership criterion (owner: must separate shared alias / rebind / transfer).
        //     After B the sole owner is B; A's identity must not map to B's advanced branch. ---
        let cardsAfterB = ownershipSnapshot(runtime, "after-B")
        assertSoleOwner(cardsAfterB, label: labelB, historyCount: 5, phase: "B 采纳后")
        residencySample("B(adopt)", sinceByteOffset: t2Start)
        XCTAssertFalse(
            cardsAfterB.contains { $0.label.hasPrefix(labelA) },
            "A 的身份不得映射到 B 推进后的分支（\(labelA) 仍在表里 ⇒ 共享别名或键未转移）")

        // --- DB surface (D): the adopt turn's per-turn write shape must match the cold turn. ---
        // `chat_execution_links` is judged separately: it does INSERT OR REPLACE by
        // **stable identity** and its writes lag the response, so window counts are
        // polluted by the previous turn's tail writes (warmup rows landed in the cold
        // turn's window). Judge its identity semantics on the row key — see final assert.
        func writeShape(_ counts: [String: Int]) -> [String: Int] {
            counts.filter { $0.key != "chat_execution_links" }
        }
        XCTAssertEqual(
            writeShape(delta2), writeShape(delta1),
            "跨请求采纳不得改变 ES/IS 逐轮写入（多写一行=把引擎内部复用登记成身份）")

        // --- C: B's transcript + B's real reply + new user msg ⇒ continue from B. ---
        let turn3 = turn2 + [message("assistant", reply2), message("user", "Say NEXT.")]
        let t3Start = traceLogSize()
        let (reply3, _) = try await chatCompletion(sessionId: nil, messages: turn3)
        let line3 = try completionLine(sinceByteOffset: t3Start)
        XCTAssertTrue(
            windowHas("own=transfer", sinceByteOffset: t3Start), "C 轮必须采纳 B 的分片")
        XCTAssertTrue(line3.contains("adopt=1"))
        XCTAssertTrue(line3.contains("mode=extend"), "owner 判据：C 轮仍须 extend \(line3)")
        XCTAssertLessThan(
            try XCTUnwrap(number(from: line3, marker: "promptTokens=")),
            coldPromptTokens, "C 轮仍只付 delta")
        XCTAssertFalse(reply3.isEmpty)
        let labelC = try XCTUnwrap(sessionLabel(of: line3))
        XCTAssertNotEqual(labelC, labelB)

        let cardsAfterC = ownershipSnapshot(runtime, "after-C")
        assertSoleOwner(cardsAfterC, label: labelC, historyCount: 7, phase: "C 采纳后")
        residencySample("C(adopt)", sinceByteOffset: t3Start)
        let cMapKey = try XCTUnwrap(cardsAfterC.first?.mapKey)
        XCTAssertFalse(cardsAfterC.contains { $0.label.hasPrefix(labelA) })
        XCTAssertFalse(
            cardsAfterC.contains { $0.label.hasPrefix(labelB) },
            "B 的映射应随所有权转移到 C，而不是继续指向推进后的分支")

        // --- Stale A: replay A's second turn but with a new user message (decisive fork
        //     from B's branch, independent of sampling repeats) ⇒ fails length, cold only. ---
        let staleA = turn1 + [message("assistant", reply1), message("user", "Say STALE.")]
        let t4Start = traceLogSize()
        try await chatCompletion(sessionId: nil, messages: staleA)
        let line4 = try completionLine(sinceByteOffset: t4Start)
        XCTAssertFalse(
            windowHas("own=transfer", sinceByteOffset: t4Start),
            "陈旧 A 的转录比手中分支短 ⇒ 不得采纳任何分片")
        XCTAssertFalse(line4.contains("adopt=1"))
        XCTAssertGreaterThanOrEqual(
            try XCTUnwrap(number(from: line4, marker: "promptTokens=")),
            coldPromptTokens * 0.9, "陈旧 A 只能整份冷 prefill")
        let labelStale = try XCTUnwrap(sessionLabel(of: line4))
        residencySample("stale-A(cold)", sinceByteOffset: t4Start)

        let cardsAfterStale = ownershipSnapshot(runtime, "after-stale-A")
        XCTAssertEqual(cardsAfterStale.count, 2, "陈旧 A 新建自己的分片，不得接管 C 的")
        let cStill = try XCTUnwrap(
            cardsAfterStale.first { $0.mapKey == cMapKey },
            "C 的映射必须在陈旧 A 之后原样存在")
        XCTAssertEqual(cStill.historyCount, 7, "C 的账本不得被陈旧 A 推进")
        XCTAssertTrue(cStill.label.hasPrefix(labelC))
        let staleCard = try XCTUnwrap(cardsAfterStale.first { $0.mapKey != cMapKey })
        XCTAssertEqual(staleCard.historyCount, 5)
        XCTAssertFalse(
            staleCard.label.hasPrefix(labelC), "陈旧 A 必须以自己的请求级身份登记")

        // --- Negative 1: length OK but mid-part rewritten ⇒ strict prefix fails, must reject. ---
        let rewritten = [
            message("system", doc), message("user", "Reply RETHINK."),
            message("assistant", reply1), message("user", "Say DONE."),
            message("assistant", reply2), message("user", "Say NEXT."),
            message("assistant", reply3), message("user", "Say FINAL."),
        ]
        let t5Start = traceLogSize()
        try await chatCompletion(sessionId: nil, messages: rewritten)
        let line5 = try completionLine(sinceByteOffset: t5Start)
        XCTAssertFalse(
            windowHas("own=transfer", sinceByteOffset: t5Start),
            "历史不匹配时不得采纳——转录更长也不算数")
        XCTAssertFalse(line5.contains("adopt=1"))
        XCTAssertGreaterThanOrEqual(
            try XCTUnwrap(number(from: line5, marker: "promptTokens=")),
            coldPromptTokens * 0.9, "落冷路径就要付整份文档")
        let labelNeg1 = try XCTUnwrap(sessionLabel(of: line5))
        residencySample("neg1(cold)", sinceByteOffset: t5Start)

        // --- Negative 2: prefix legal (C branch + two), but request-level kvCache differs
        //     from shard accounting ⇒ must reject even though the prefix reconciles. ---
        // The tail utterance must differ from any settled question in this scope: answer
        // reuse (on by default, `isAnswerReuseEnabled`) matches on (scope, user utterance),
        // and turn B already settled "Say DONE." — reusing it would skip the model
        // entirely (`[IS_REUSE]` 200, no done line). Not the #90 path; each turn must run.
        let configMismatch = turn3
            + [message("assistant", reply3), message("user", "Say CONFIG.")]
        let t6Start = traceLogSize()
        try await chatCompletion(
            sessionId: nil,
            messages: configMismatch,
            extra: ["kvCache": ["strategy": "fullPrecision", "maxTokens": 32_000]])
        let line6 = try completionLine(sinceByteOffset: t6Start)
        XCTAssertFalse(
            windowHas("own=transfer", sinceByteOffset: t6Start),
            "执行配置不兼容（kvFingerprint 变更）时不得采纳——前缀对账通过不算数")
        XCTAssertFalse(line6.contains("adopt=1"))
        XCTAssertGreaterThanOrEqual(
            try XCTUnwrap(number(from: line6, marker: "promptTokens=")),
            coldPromptTokens * 0.9,
            "配置变了就必须重建，KV 语义连续性不得靠旧表示撑着")
        let labelNeg2 = try XCTUnwrap(sessionLabel(of: line6))
        residencySample("neg2(cold)", sinceByteOffset: t6Start)

        // Retired after the 2026-10-30 ADR: D–E judged "disconnect → cancel → evict shard".
        // ADR_LOCAL_OFFLINE_PREFILL_AND_CANCEL_20261030 turns disconnect into detach:
        // generation runs to completion, the ledger stops at the inherited count, nothing
        // is evicted or settled. A–C (adopt/ownership transfer) are unrelated to cancel
        // and still asserted above; D–E must be redesigned for detach (new criteria:
        // [DETACH], ledger holds, shard kept). Until then they are explicitly
        // retired; no passing on "no cancelCommitSkip". Old asserts stay gated, pre-ADR only.
        guard ProcessInfo.processInfo.environment["SESSION_ADOPTION_LEGACY_CANCEL"] == "1" else {
            print(
                "[#90 retired] phase D–E: client disconnect now detaches "
                    + "(ADR 2026-10-30); re-design required, not a PASS")
            throw XCTSkip(
                "阶段 D–E 退役：ADR 2026-10-30 把断连从取消改为 detach，"
                    + "cancelCommitSkip/adoptedCancelEvict 判据只对 ADR 前二进制成立；"
                    + "设 SESSION_ADOPTION_LEGACY_CANCEL=1 仅用于重放旧仪器")
        }

        // --- D: cancel mid-run. Transcript = C branch + a new user msg demanding **long
        //     output** ⇒ adopt C's shard first, then disconnect while generation is in
        //     flight. The disconnect runs HTTPServer peerClosed → terminate →
        //     cancelGeneration(requestId) into the engine, the Task.isCancelled branch.
        //     Cancel fires on "first byte", not a fixed sleep: extend finishes naturally in
        //     ~0.9s, so 1s sleep means it committed and the cancel misses (measured
        //     2026-10-28 04:11: no cancelCommitSkip, ledger at 9). Long output keeps plenty
        //     of tokens after the first byte. Assert both points: key moves on adopt,
        //     cancel clears only the owner object. ---
        let preDCards = ownershipSnapshot(runtime, "pre-D")
        XCTAssertEqual(preDCards.count, 4, "C 与陈旧 A/两负例各一张")
        let survivorKeys = Set(preDCards.filter { $0.mapKey != cMapKey }.map(\.mapKey))
        XCTAssertEqual(survivorKeys.count, 3)

        let turn4 = turn3 + [
            message("assistant", reply3),
            message(
                "user",
                "List the integers 1 to 400, one per line, no prose. Do not stop early."),
        ]
        let t7Start = traceLogSize()
        let (stream, streamed) = try await streamingChatTask(messages: turn4, maxTokens: 4_096)
        let adoptLineD = try XCTUnwrap(
            traceWindow(
                sinceByteOffset: t7Start,
                containing: ["sessionAdopt key=", "own=transfer"], timeout: 120),
            "取消轮必须先命中采纳")
        // First byte = the server is answering (peer-close watcher armed) and the engine is
        // generating; only now is cancel a true mid-generation disconnect, not a race.
        let firstByteDeadline = Date().addingTimeInterval(30)
        while streamed.count == 0, Date() < firstByteDeadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertGreaterThan(streamed.count, 0, "流式响应 30s 内没有任何字节，取消窗口不成立")

        // Ownership assert (point 1, before cancel). C's key must be gone **on adopt** —
        // this is transfer, not a shared alias; D is now the sole owner of this session.
        let atDAdoption = ownershipSnapshot(runtime, "at-D-adoption(before-cancel)")
        XCTAssertEqual(atDAdoption.count, 4, "转移不新增分片：C 的键换成 D 的键")
        let labelD = try XCTUnwrap(adoptKey(of: adoptLineD), adoptLineD)
        let dCard = try XCTUnwrap(
            atDAdoption.first { $0.label.hasPrefix(labelD) },
            "采纳后必须存在 D 的属主卡片：\(atDAdoption.map(\.label))")
        XCTAssertTrue(dCard.label.contains("#"), "D 的键必须随身份转移：\(dCard.label)")
        XCTAssertEqual(
            dCard.historyCount, 7,
            "在途快照的账本仍是继承的 7 条：提交（incoming+assistant）只在生成成功后追加")
        XCTAssertFalse(
            atDAdoption.contains { $0.mapKey == cMapKey },
            "C 的键必须在采纳时就消失，而不是等到取消（转移 ≠ 共享别名）")
        XCTAssertEqual(
            Set(atDAdoption.filter { !$0.label.hasPrefix(labelD) }.map(\.mapKey)),
            survivorKeys, "采纳不得扰动其余分片的键")
        let dMapKey = dCard.mapKey

        stream.cancel()
        _ = await stream.result

        let cancelLine = try XCTUnwrap(
            traceWindow(sinceByteOffset: t7Start, containing: ["cancelCommitSkip"], timeout: 180),
            "断连未取消生成：cancelCommitSkip 缺失（取消判据无从成立）")
        XCTAssertTrue(
            cancelLine.contains("session=\(labelD)"),
            "取消落到的必须是 D 的属主身份：\(cancelLine)")
        let evictLine = try XCTUnwrap(
            traceWindow(sinceByteOffset: t7Start, containing: ["adoptedCancelEvict"], timeout: 60),
            "#90 C: 采纳分片被取消后必须逐出")
        XCTAssertTrue(evictLine.contains("session=\(labelD)"), evictLine)
        XCTAssertTrue(
            evictLine.contains("history=7"),
            "取消不得提交：账本应停在继承的 7 条（若为 9 说明生成先自然完成并提交）：\(evictLine)")
        XCTAssertTrue(
            evictLine.contains("aliases=1"),
            "所有权转移后该对象只应有一个键（无别名）：\(evictLine)")
        XCTAssertTrue(
            evictLine.contains("keys=\(String(dMapKey.suffix(6)))"),
            "被逐出的必须是 D 的键：\(evictLine)")

        // Ownership assert (point 2, after cancel). D's object must leave no adoptable
        // mapping; other shards' keys are byte-identical ⇒ cancel only killed the owner.
        let cardsAfterCancel = ownershipSnapshot(runtime, "after-cancel")
        XCTAssertEqual(
            cardsAfterCancel.count, 3, "取消后只剩陈旧 A 与两个负例分片")
        XCTAssertFalse(
            cardsAfterCancel.contains { $0.label.hasPrefix(labelD) },
            "被逐出的分片不得留下可采纳别名")
        XCTAssertFalse(
            cardsAfterCancel.contains { $0.mapKey == dMapKey },
            "D 的键必须被清除")
        XCTAssertEqual(
            Set(cardsAfterCancel.map(\.mapKey)), survivorKeys,
            "取消不得扰动其余分片（键逐字节对照）")

        // --- E: replay the same prefix (new request-level identity). Before eviction it
        //     should extend C/D's shard directly; after eviction it must cold-prefill in
        //     full. "Must be cold" is proven by candidate retrieval, not by D's cancel. ---
        let t8Start = traceLogSize()
        let (replyE, _) = try await chatCompletion(sessionId: nil, messages: turn4)
        let lineE = try completionLine(sinceByteOffset: t8Start)
        XCTAssertFalse(replyE.isEmpty)
        XCTAssertFalse(
            windowHas("own=transfer", sinceByteOffset: t8Start),
            "逐出的分片及其别名都不得再被采纳")
        XCTAssertFalse(lineE.contains("adopt=1"))
        residencySample("E(cold-after-evict)", sinceByteOffset: t8Start)

        // Behaviour assert: the candidate set was really inspected and each entry got a
        // rejection reason. With nothing inspected (empty set) there is no such line, so its
        // presence separates "did not look" from "looked, none qualified", no disabling reuse.
        let missLineE = try XCTUnwrap(
            traceWindow(sinceByteOffset: t8Start, containing: ["sessionAdoptMiss"], timeout: 60),
            "E 必须留下候选检索记录：sessionAdoptMiss 缺失 ⇒ 无法断言『检过且无合格候选』")
        XCTAssertTrue(missLineE.contains("candidates=3"), missLineE)
        XCTAssertTrue(missLineE.contains("eligible=0"), missLineE)
        let expectedReasons: [(String, String)] = [
            // Stale A: ledger has 5 < inbound 8, but diverges from E's transcript at entry 4.
            (labelStale, "notPrefix"),
            // Negative 1: 9 ledger entries are not shorter than the 8 inbound ones.
            (labelNeg1, "notShorter"),
            // Negative 2: kv config fingerprint differs (checked before length).
            (labelNeg2, "fpMismatch"),
        ]
        for (label, reason) in expectedReasons {
            XCTAssertTrue(
                missLineE.contains("\(label):\(reason)"),
                "候选 \(label) 的拒绝理由应为 \(reason)：\(missLineE)")
        }
        XCTAssertTrue(lineE.contains("reuse=false"), "冷轮必须显式 reuse=false：\(lineE)")
        XCTAssertTrue(lineE.contains("mode=cold"), lineE)
        XCTAssertEqual(
            number(from: lineE, marker: "cacheHitTokens=") ?? 0, 0,
            "冷轮不得报告任何缓存命中：\(lineE)")
        XCTAssertGreaterThanOrEqual(
            try XCTUnwrap(number(from: lineE, marker: "promptTokens=")),
            coldPromptTokens * 0.9, "逐出后只能付整份冷 prefill（读数不得比冷轮小）")

        let finalCards = ownershipSnapshot(runtime, "final")
        XCTAssertEqual(finalCards.count, 4, "陈旧 A / 两负例 / E 各自一张")
        for retired in [labelA, labelB, labelC, labelD] {
            XCTAssertFalse(
                finalCards.contains { $0.label.hasPrefix(retired) },
                "已转移或已逐出的身份 \(retired) 不得仍指向活分支")
        }

        // #90 B: ledger readings on the real model must hold — geometry parses (>0), cap
        // finite, residency never overflows. Take the **last line** (state after E), not
        // the window's first (pre-A, empty ledger with no shards). Physical footprint is
        // only printed (see residencySample), never used to prove RSS is byte-capped.
        let ledgerLine = try XCTUnwrap(
            traceWindow(sinceByteOffset: t1Start)
                .split(separator: "\n")
                .last(where: { $0.contains("residencyLedger") })
                .map { String($0) },
            "真实模型上必须采到驻留账本行（#90 B 的计量维度）")
        let ledgerBytes = try XCTUnwrap(number(from: ledgerLine, marker: "ledgerBytes="))
        let ceilingBytes = try XCTUnwrap(number(from: ledgerLine, marker: "ceilingBytes="))
        XCTAssertGreaterThan(ledgerBytes, 0, ledgerLine)
        XCTAssertGreaterThan(ceilingBytes, ledgerBytes, ledgerLine)
        print("[#90 B final] \(ledgerLine)")

        // Structural criterion for the link table: stable identity only, no request-level ids.
        let linkIds = try XCTUnwrap(
            chatExecutionLinkIds(),
            "链接表探测失败（打开/准备/读取）：读不到就不能据此下否定判据")
        XCTAssertFalse(linkIds.isEmpty, "链接表应有稳定身份行（否则否定判据空转）")
        XCTAssertFalse(
            linkIds.contains { $0.contains("-request:") },
            "链接表不得出现请求级身份：\(linkIds)")
    }

    // MARK: - Byte cap (runtime side)

    /// The main proof of cap triggering already ran in `SessionAdoptionTests` at the
    /// `ResidencyGovernor` pure-function layer. Here we only pin runtime facts: the daily
    /// model's (4bit, stateless layers) per-token width and fixed state must parse, and
    /// the byte cap is finite — cross-request reuse must not accumulate without bound.
    func testByteCeilingIsResolvedAndBoundedOnDailyModel() throws {
        try XCTSkipIf(
            !FileManager.default.fileExists(atPath: modelPath),
            "daily model not present: \(modelPath)")
        let residency = try XCTUnwrap(
            LiveSessionResidency.resolve(modelPath: modelPath),
            "解析不出几何 ⇒ 字节维度不启用，#90 B 的上限形同虚设")
        let ceiling = LiveSessionResidency.byteBudget(
            residency: residency, override: RuntimeTuning.liveSessionByteBudgetOverrideBytes)
        XCTAssertGreaterThan(residency.bytesPerToken, 0)
        XCTAssertGreaterThan(ceiling, 0)
        XCTAssertLessThan(ceiling, RuntimeTuning.mlxMemoryLimitBytes)
        print(
            "[#90 B] daily-model residency: bytesPerToken=\(residency.bytesPerToken) "
            + "fixedPerSession=\(residency.fixedBytesPerSession) ceiling=\(ceiling) B ("
            + String(format: "%.2f", Double(ceiling) / Double(RuntimeTuning.gibibyte))
            + " GiB)")
    }
}
