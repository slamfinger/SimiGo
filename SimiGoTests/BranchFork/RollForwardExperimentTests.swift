import XCTest
import Foundation
import MLXLMCommon
import MLXLLM
import MLXHuggingFace
@testable import SimiGo

/// Roll-forward Phase A measurement experiment (exploration doc
/// `ES-IS-research:docs/research/experiments/BRANCH_FORK_ROLLFORWARD_EXPLORATION_20260918.md` §5 Phase A,
/// 2026-09-18).
///
/// Goal: check whether checkpoint-recovery can serve as a **divergence-isolated
/// execution mode** — consecutive roll-forward (each successful turn saveSessionCache
/// → next turn loadSessionCache overwrites → fragment-continuation) over long, tool-dense sessions:
///   1. fork-no-rewind / rebuild stays 0 (immunity falsifier: if any turn's promptTokens
///      far exceeds delta ⇒ the engine re-renders the whole template ⇒ immunity fails);
///   2. fragment tokens stay ≈ delta (~1.7k);
///   3. TTFT is stable;
///   4. saveCache/loadCache degradation curve as context grows (10k→80k+), hidden cost.
///
/// Arms:
///   - rollforward (50 turns, context climbs to ~85k): each turn save→load→generate;
///   - control (30 turns, same content growth): live session extends, no save/load.
///
/// Known limits (recorded honestly): synthetic-history assistant messages are rendered
/// deterministically, so this **cannot reproduce real-traffic instability of "model token
/// order vs re-rendered key order"**. The control arm should extend throughout
/// (mechanism reasoning); the divergence-tax before-curve comes from the
/// BENCH_442FBF_FORK_REWIND_20260918 fixture (real traffic). Only rollforward can falsify.
///
/// Env gating: `SIMIGO_ROLLFWD_EXP=1`; `SIMIGO_FORK_MODEL` overrides the model;
/// `SIMIGO_ROLLFWD_OUT` sets the results JSON output path.
final class RollForwardExperimentTests: XCTestCase {

    private static let systemContent =
        "You are a precise assistant. Follow instructions exactly. " +
        "Answer in English without extra words."

    /// Per-turn context growth target ≈1.45k tokens (~1.6KB of deterministic archive text);
    /// 40 turns ≈58k. (First turn calibrated: the 100-line version measured ~5.7k tok/turn.)
    private static func chunk(_ round: Int) -> String {
        var lines: [String] = []
        for i in 0..<25 {
            let n = round * 100 + i
            lines.append(
                "Ledger \(n): alpha bravo charlie delta echo foxtrot golf hotel india juliet " +
                "\(n * 7 % 97) kilo lima november oscar papa quebec romeo sierra tango " +
                "\(n * 13 % 89) uniform victor whiskey xray yankee zulu.")
        }
        return "Batch \(round) archive:\n" + lines.joined(separator: "\n")
    }

    /// TodoWrite shape: multi-key nested tool_calls (client echo shape).
    private static func assistantToolCall(_ round: Int) -> SimiGo.JSONValue {
        .object([
            "role": .string("assistant"),
            "content": .string(""),
            "tool_calls": .array([
                .object([
                    "type": .string("function"),
                    "id": .string("call_\(round)"),
                    "function": .object([
                        "name": .string("note_write"),
                        "arguments": .object([
                            "notes": .array([
                                .string("batch \(round) item a"),
                                .string("batch \(round) item b"),
                                .string("batch \(round) item c"),
                            ]),
                            "batch": .number(Double(round)),
                            "tag": .string("batch-\(round)"),
                            "priority": .number(Double(round % 5)),
                            "meta": .object([
                                "source": .string("rollfwd-exp"),
                                "round": .number(Double(round)),
                                "ok": .bool(true),
                            ]),
                        ]),
                    ]),
                ]),
            ]),
        ])
    }

    private static func toolResult(_ round: Int) -> SimiGo.JSONValue {
        .object([
            "role": .string("tool"),
            "tool_call_id": .string("call_\(round)"),
            "content": .string("Recorded batch \(round)."),
        ])
    }

    private static func requireEnabled() throws -> String {
        guard ProcessInfo.processInfo.environment["SIMIGO_ROLLFWD_EXP"] == "1" else {
            throw XCTSkip("roll-forward Phase A：需 SIMIGO_ROLLFWD_EXP=1 且本机存在权重")
        }
        guard let path = ProcessInfo.processInfo.environment["SIMIGO_FORK_MODEL"],
              !path.isEmpty else {
            throw XCTSkip("roll-forward Phase A：需 SIMIGO_FORK_MODEL 指定本机测试权重")
        }
        guard FileManager.default.fileExists(atPath: path + "/config.json") else {
            throw XCTSkip("模型不存在：\(path)")
        }
        return path
    }

    private static func greedyConfig() -> ModelConfig {
        var cfg = ModelConfig()
        cfg.temperature = 0
        cfg.maxTokens = 24
        cfg.disableThinking = true
        cfg.useMTP = false
        return cfg
    }

    private struct RoundRecord: Codable {
        var round: Int
        var promptTokens: Int
        var ttftS: Double
        var genTokens: Int
        var tps: Double
        var cachedPromptTokens: Int
        var cacheEfficiency: Double
        var saveS: Double?
        var loadS: Double?
        var footprintMB: Double
        var swapMB: Double?
        var wallS: Double
    }

    private struct ArmResult: Codable {
        var name: String
        var rounds: [RoundRecord] = []
        var saveFailures: [String] = []
        var loadFailures: [String] = []
        var immunityViolations: [String] = []
    }

    private static func mean(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }

    private static func mean(_ values: [Int]) -> Double {
        guard !values.isEmpty else { return 0 }
        return Double(values.reduce(0, +)) / Double(values.count)
    }

    private static func p95(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        let pos = 0.95 * Double(s.count - 1)
        let lo = Int(pos), hi = min(lo + 1, s.count - 1)
        let frac = pos - Double(lo)
        return s[lo] * (1 - frac) + s[hi] * frac
    }

    func testRollForwardPhaseA() async throws {
        let modelPath = try Self.requireEnabled()
        let outPath = ProcessInfo.processInfo.environment["SIMIGO_ROLLFWD_OUT"]
            ?? (FileManager.default.temporaryDirectory
                .appendingPathComponent("rollfwd_results.json").path)

        let info = ModelInfo(path: modelPath, kind: .mlx)
        let runtime = NativeMLX(info: info, config: Self.greedyConfig())
        try await runtime.start(info, port: 18787)

        var results: [String: ArmResult] = [:]

        // ── Arm R: roll-forward 50 turns ────────────────────────────────
        var armR = ArmResult(name: "rollforward")
        var contextTokensR = 0
        var messagesR: [SimiGo.JSONValue] = [
            .object(["role": .string("system"), "content": .string(Self.systemContent)])
        ]
        let rfDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rollfwd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rfDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rfDir) }

        for round in 1...40 {
            messagesR.append(.object(["role": .string("user"), "content": .string(Self.chunk(round))]))
            messagesR.append(Self.assistantToolCall(round))
            messagesR.append(Self.toolResult(round))

            var saveS: Double?
            var loadS: Double?
            // roll-forward: save after round 1, then restore the last checkpoint each round.
            if round > 1 {
                var t0 = Date()
                do {
                    _ = try await runtime.saveSessionCache(
                        sessionId: "rollfwd", logicalBranchId: "main", to: rfDir)
                    saveS = Date().timeIntervalSince(t0)
                } catch {
                    armR.saveFailures.append("round \(round): \(error.localizedDescription)")
                }
                t0 = Date()
                do {
                    _ = try await runtime.loadSessionCache(
                        sessionId: "rollfwd", logicalBranchId: "main",
                        config: Self.greedyConfig(), from: rfDir)
                    loadS = Date().timeIntervalSince(t0)
                } catch {
                    armR.loadFailures.append("round \(round): \(error.localizedDescription)")
                }
            }

            let requestId = "rollfwd-r\(round)-\(UUID().uuidString.prefix(8).lowercased())"
            await RuntimeLifecycleCoordinator.shared.register(
                requestID: requestId, sessionID: "rollfwd")
            let w0 = Date()
            let result = try await runtime.generate(
                requestId: requestId, agentId: nil, sessionId: "rollfwd",
                logicalBranchId: "main", messages: messagesR, tools: nil,
                config: Self.greedyConfig()
            ) { _ in }
            let wall = Date().timeIntervalSince(w0)
            let usage = try XCTUnwrap(result.usage, "round \(round) 缺 usage")
            let rec = RoundRecord(
                round: round, promptTokens: usage.promptTokens, ttftS: usage.ttftSeconds ?? -1,
                genTokens: usage.generationTokens, tps: usage.tokensPerSecond ?? -1,
                cachedPromptTokens: usage.cachedPromptTokens ?? -1,
                cacheEfficiency: usage.cacheEfficiency ?? -1,
                saveS: saveS, loadS: loadS,
                footprintMB: Double(RuntimeTuning.footprintBytes()) / 1048576,
                swapMB: RuntimeTuning.swapUsedBytes().map { Double($0) / 1048576 },
                wallS: wall)
            armR.rounds.append(rec)
            // Immunity probe (relative threshold): if this turn's fragment exceeds half the
            // accumulated context, the engine rendered the full template (round 1 excepted).
            if round > 1, usage.promptTokens * 2 > contextTokensR {
                armR.immunityViolations.append(
                    "round \(round): promptTokens=\(usage.promptTokens)"
                    + " contextBefore=\(contextTokensR)")
            }
            contextTokensR += usage.promptTokens + usage.generationTokens
            messagesR.append(.object([
                "role": .string("assistant"), "content": .string(result.text)
            ]))
            if round == 10 || round == 20 || round == 30 || round == 40 {
                let tail = armR.rounds.suffix(round)
                print("[ROLLFWD][\(round)] fragMean="
                      + String(format: "%.0f", Self.mean(tail.map(\.promptTokens)))
                      + " saveMean=" + String(format: "%.2fs", Self.mean(tail.compactMap(\.saveS)))
                      + " saveMax=" + String(format: "%.2fs", tail.compactMap(\.saveS).max() ?? 0)
                      + " loadMean=" + String(format: "%.2fs", Self.mean(tail.compactMap(\.loadS)))
                      + " loadMax=" + String(format: "%.2fs", tail.compactMap(\.loadS).max() ?? 0)
                      + " ttftMean=" + String(format: "%.2fs", Self.mean(tail.map(\.ttftS)))
                      + " swap=" + String(format: "%.0fMB", tail.last?.swapMB ?? 0))
            }
        }
        results["rollforward"] = armR

        // ── Arm C: control live session, 30 turns ──────────────────────
        var armC = ArmResult(name: "control")
        var messagesC: [SimiGo.JSONValue] = [
            .object(["role": .string("system"), "content": .string(Self.systemContent)])
        ]
        for round in 1...15 {
            messagesC.append(.object(["role": .string("user"), "content": .string(Self.chunk(round))]))
            messagesC.append(Self.assistantToolCall(round))
            messagesC.append(Self.toolResult(round))
            let requestId = "ctrl-r\(round)-\(UUID().uuidString.prefix(8).lowercased())"
            await RuntimeLifecycleCoordinator.shared.register(
                requestID: requestId, sessionID: "ctrl")
            let w0 = Date()
            let result = try await runtime.generate(
                requestId: requestId, agentId: nil, sessionId: "ctrl",
                logicalBranchId: "main", messages: messagesC, tools: nil,
                config: Self.greedyConfig()
            ) { _ in }
            let wall = Date().timeIntervalSince(w0)
            let usage = try XCTUnwrap(result.usage, "round \(round) 缺 usage")
            armC.rounds.append(RoundRecord(
                round: round, promptTokens: usage.promptTokens, ttftS: usage.ttftSeconds ?? -1,
                genTokens: usage.generationTokens, tps: usage.tokensPerSecond ?? -1,
                cachedPromptTokens: usage.cachedPromptTokens ?? -1,
                cacheEfficiency: usage.cacheEfficiency ?? -1,
                saveS: nil, loadS: nil,
                footprintMB: Double(RuntimeTuning.footprintBytes()) / 1048576,
                swapMB: RuntimeTuning.swapUsedBytes().map { Double($0) / 1048576 },
                wallS: wall))
            messagesC.append(.object([
                "role": .string("assistant"), "content": .string(result.text)
            ]))
            if round == 10 || round == 15 {
                let tail = armC.rounds.suffix(round)
                print("[CONTROL][\(round)] promptMean="
                      + String(format: "%.0f", Self.mean(tail.map(\.promptTokens)))
                      + " promptMax=\(tail.map(\.promptTokens).max() ?? 0)"
                      + " ttftMean=" + String(format: "%.2fs", Self.mean(tail.map(\.ttftS))))
            }
        }
        results["control"] = armC

        await runtime.stop()

        // ── Summary output ─────────────────────────────────────────────
        let payload: [String: Any] = [
            "model": modelPath,
            "rollforward": try JSONSerialization.jsonObject(
                with: JSONEncoder().encode(armR)),
            "control": try JSONSerialization.jsonObject(
                with: JSONEncoder().encode(armC)),
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try data.write(to: URL(fileURLWithPath: outPath), options: .atomic)

        let rRounds = armR.rounds
        print("[ROLLFWD][summary] rounds=\(rRounds.count)"
              + " fragMean=" + String(format: "%.0f", Self.mean(rRounds.map(\.promptTokens)))
              + " fragMax=\(rRounds.map(\.promptTokens).max() ?? 0)"
              + " saveMean=" + String(format: "%.2fs", Self.mean(rRounds.compactMap(\.saveS)))
              + " saveMax=" + String(format: "%.2fs", rRounds.compactMap(\.saveS).max() ?? 0)
              + " loadMean=" + String(format: "%.2fs", Self.mean(rRounds.compactMap(\.loadS)))
              + " loadMax=" + String(format: "%.2fs", rRounds.compactMap(\.loadS).max() ?? 0)
              + " ttftMean=" + String(format: "%.2fs", Self.mean(rRounds.map(\.ttftS)))
              + " violations=\(armR.immunityViolations.count)"
              + " saveFailures=\(armR.saveFailures.count)"
              + " loadFailures=\(armR.loadFailures.count)")
        print("[ROLLFWD][results] \(outPath)")

        // Immunity assertion (runs after all data is collected; a violation falsifies the theory).
        XCTAssertTrue(armR.immunityViolations.isEmpty,
                      "分歧免疫性被证伪：\(armR.immunityViolations)")
        XCTAssertTrue(armR.loadFailures.isEmpty, "loadSessionCache 失败：\(armR.loadFailures)")
    }

    // MARK: - Pure-function unit tests (no model needed; these run in the regular suite)

    func testRollforwardRiskDetector() {
        func assistant(_ toolCalls: [SimiGo.JSONValue]?) -> SimiGo.JSONValue {
            var o: [String: SimiGo.JSONValue] = [
                "role": .string("assistant"), "content": .string("")
            ]
            if let toolCalls { o["tool_calls"] = .array(toolCalls) }
            return .object(o)
        }
        func call(_ args: SimiGo.JSONValue) -> SimiGo.JSONValue {
            .object(["type": .string("function"),
                     "function": .object(["name": .string("t"), "arguments": args])])
        }
        // Any tool_calls shape → risky (divergence source = rendering itself, not arg complexity;
        // 2026-09-18 82bfa0 prod: old single-key criterion missed it, 22k rebuild escaped)
        XCTAssertTrue(SimiGo.ExecutionPolicy.rollforwardRisk(lastJSON: assistant([
            call(.object(["b": .number(1), "a": .number(2)])),
        ])))
        // Single-key scalar → risky (the shape the old multi-key criterion missed, 82bfa0).
        XCTAssertTrue(SimiGo.ExecutionPolicy.rollforwardRisk(lastJSON: assistant([
            call(.object(["command": .string("ls")])),
        ])))
        // Single key but a nested multi-key object → risky
        XCTAssertTrue(SimiGo.ExecutionPolicy.rollforwardRisk(lastJSON: assistant([
            call(.object(["cmd": .object(["x": .number(1), "y": .number(2)])])),
        ])))
        // Multi-key object array with multi-key elements → risky
        XCTAssertTrue(SimiGo.ExecutionPolicy.rollforwardRisk(lastJSON: assistant([
            call(.object(["notes": .array([
                .object(["k": .number(1), "j": .number(2)]),
            ])])),
        ])))
        // No tool_calls / no trailing message → safe
        XCTAssertFalse(SimiGo.ExecutionPolicy.rollforwardRisk(lastJSON: assistant(nil)))
        XCTAssertFalse(SimiGo.ExecutionPolicy.rollforwardRisk(lastJSON: nil))
    }

    func testRollforwardCompatible() {
        func user(_ text: String) -> SimiGo.JSONValue {
            .object(["role": .string("user"), "content": .string(text)])
        }
        // checkpoint history = a true prefix of incoming → compatible
        XCTAssertTrue(SimiGo.ExecutionPolicy.rollforwardCompatible(
            incoming: [user("a"), user("b"), user("c")],
            restoredHistory: [user("a"), user("b")]))
        // history longer (stale/ahead) → incompatible
        XCTAssertFalse(SimiGo.ExecutionPolicy.rollforwardCompatible(
            incoming: [user("a")],
            restoredHistory: [user("a"), user("b")]))
        // same length (no delta) → incompatible
        XCTAssertFalse(SimiGo.ExecutionPolicy.rollforwardCompatible(
            incoming: [user("a")],
            restoredHistory: [user("a")]))
        // prefix content drifted → incompatible
        XCTAssertFalse(SimiGo.ExecutionPolicy.rollforwardCompatible(
            incoming: [user("a"), user("changed")],
            restoredHistory: [user("a"), user("b")]))
        // role changed (same content) → incompatible (review P0-2: render-path field check)
        XCTAssertFalse(SimiGo.ExecutionPolicy.rollforwardCompatible(
            incoming: [.object(["role": .string("user"), "content": .string("a")]),
                       user("b")],
            restoredHistory: [.object(["role": .string("assistant"), "content": .string("a")]),
                              user("b")]))
        // tool_call_id changed → incompatible
        func tool(_ id: String) -> SimiGo.JSONValue {
            .object(["role": .string("tool"), "tool_call_id": .string(id),
                     "content": .string("ok")])
        }
        XCTAssertFalse(SimiGo.ExecutionPolicy.rollforwardCompatible(
            incoming: [user("a"), tool("call_2")],
            restoredHistory: [user("a"), tool("call_X")]))
        // tool_calls structure changed (different arguments key set) → incompatible
        func asst(_ args: SimiGo.JSONValue) -> SimiGo.JSONValue {
            .object(["role": .string("assistant"), "content": .string(""),
                     "tool_calls": .array([.object([
                        "type": .string("function"),
                        "id": .string("call_1"),
                        "function": .object(["name": .string("t"), "arguments": args]),
                     ])])])
        }
        XCTAssertFalse(SimiGo.ExecutionPolicy.rollforwardCompatible(
            incoming: [user("a"), asst(.object(["b": .number(1), "a": .number(2)])), user("c")],
            restoredHistory: [user("a"), asst(.object(["a": .number(2), "b": .number(9)]))]))
        // arguments keys/values same (only insertion order differs) → compatible (dict order-blind)
        XCTAssertTrue(SimiGo.ExecutionPolicy.rollforwardCompatible(
            incoming: [user("a"), asst(.object(["a": .number(1), "b": .number(2)])), user("c")],
            restoredHistory: [user("a"), asst(.object(["b": .number(2), "a": .number(1)]))]))
    }

    func testCheckpointMetadataFingerprintRoundTrip() throws {
        // New format: kvFingerprint encode/decode round-trip
        let meta = SimiGo.SessionCacheMetadata(
            storageKey: "s", modelId: "m", savedAt: Date(),
            history: [.object(["role": .string("user"), "content": .string("x")])],
            kvFingerprint: "fullPrecision-fp")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(meta)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let back = try decoder.decode(SimiGo.SessionCacheMetadata.self, from: data)
        XCTAssertEqual(back.kvFingerprint, "fullPrecision-fp")
        // Old format: no kvFingerprint key → decodes to nil (backward compatible)
        let legacy = """
        {"history":[],"modelId":"m","savedAt":"2026-01-01T00:00:00Z","storageKey":"s"}
        """
        let old = try decoder.decode(SimiGo.SessionCacheMetadata.self,
                                     from: Data(legacy.utf8))
        XCTAssertNil(old.kvFingerprint)
    }

    func testMessageRenderCompatibleDistinguishesNullFromStringNull() {
        // P1-1 regression (2026-09-18): comparing .description treats .string("null") and
        // .null as equal (type collapse → allow → render fork); structural equality must differ.
        XCTAssertFalse(SimiGo.ExecutionPolicy.messageRenderCompatible(
            .object(["role": .string("user"), "content": .null]),
            .object(["role": .string("user"), "content": .string("null")])))
    }

    func testMessageRenderCompatibleNormalizesArgumentsStringVsObject() {
        // Root-cause fix regression (2026-09-18 real machine, 74 checkpointStale in a row): the
        // engine records arguments=dict, OpenAI echoes arguments=string — equal values must pass.
        func asst(_ args: SimiGo.JSONValue) -> SimiGo.JSONValue {
            .object(["role": .string("assistant"), "content": .string(""),
                     "tool_calls": .array([.object([
                        "type": .string("function"),
                        "id": .string("call_1"),
                        "function": .object(["name": .string("t"), "arguments": args]),
                     ])])])
        }
        XCTAssertTrue(SimiGo.ExecutionPolicy.messageRenderCompatible(
            asst(.object(["title": .string("diag"), "priority": .number(3)])),
            asst(.string("{\"title\": \"diag\", \"priority\": 3}"))))
        // values differ (3 vs 9) → still incompatible
        XCTAssertFalse(SimiGo.ExecutionPolicy.messageRenderCompatible(
            asst(.object(["priority": .number(3)])),
            asst(.string("{\"priority\": 9}"))))
        // invalid JSON string compared as-is → incompatible with dict
        XCTAssertFalse(SimiGo.ExecutionPolicy.messageRenderCompatible(
            asst(.object(["priority": .number(3)])),
            asst(.string("not-json"))))
        // scalar strings are not collapsed ("3" ≠ 3)
        XCTAssertFalse(SimiGo.ExecutionPolicy.messageRenderCompatible(
            asst(.object(["v": .number(3)])),
            asst(.object(["v": .string("3")]))))
    }

    func testRollforwardDiffLinePointsAtDivergentField() {
        func user(_ text: String) -> SimiGo.JSONValue {
            .object(["role": .string("user"), "content": .string(text)])
        }
        func tool(_ id: String) -> SimiGo.JSONValue {
            .object(["role": .string("tool"), "tool_call_id": .string(id),
                     "content": .string("ok")])
        }
        let line = SimiGo.ExecutionPolicy.rollforwardDiffLine(
            incoming: [user("a"), tool("call_2"), user("c")],
            restoredHistory: [user("a"), tool("call_X")])
        XCTAssertTrue(line.contains("index=1"), line)
        XCTAssertTrue(line.contains("field=tool_call_id"), line)
        XCTAssertTrue(line.contains("call_X") && line.contains("call_2"), line)
    }

    func testRollforwardDiffLineReportsMissingField() {
        func user(_ text: String) -> SimiGo.JSONValue {
            .object(["role": .string("user"), "content": .string(text)])
        }
        // incoming missing content (isPrefix tolerance direction) → diff marks field=content,
        // value on the ckpt side, null on the incoming side — the shape behind 74 stale in a row.
        let line = SimiGo.ExecutionPolicy.rollforwardDiffLine(
            incoming: [.object(["role": .string("user")]), user("b"), user("c")],
            restoredHistory: [user("a"), user("b")])
        XCTAssertTrue(line.contains("index=0 field=content"), line)
    }

    func testRollforwardDiffLineHistoryCount() {
        func user(_ text: String) -> SimiGo.JSONValue {
            .object(["role": .string("user"), "content": .string(text)])
        }
        let line = SimiGo.ExecutionPolicy.rollforwardDiffLine(
            incoming: [user("a")],
            restoredHistory: [user("a"), user("b")])
        XCTAssertTrue(line.contains("reason=historyCount"), line)
    }

    func testRollforwardDiffLineAgreesWithCompatibilityVerdict() {
        func user(_ text: String) -> SimiGo.JSONValue {
            .object(["role": .string("user"), "content": .string(text)])
        }
        // Behaviour false (not count branch): diff must name the divergence, not none
        func asst(_ args: SimiGo.JSONValue) -> SimiGo.JSONValue {
            .object(["role": .string("assistant"), "content": .string(""),
                     "tool_calls": .array([.object([
                        "type": .string("function"),
                        "id": .string("call_1"),
                        "function": .object(["name": .string("t"), "arguments": args]),
                     ])])])
        }
        let incoming = [user("a"), asst(.object(["a": .number(1)])), user("c")]
        let restored = [user("a"), asst(.object(["a": .number(2)]))]
        XCTAssertFalse(SimiGo.ExecutionPolicy.rollforwardCompatible(
            incoming: incoming, restoredHistory: restored))
        let line = SimiGo.ExecutionPolicy.rollforwardDiffLine(
            incoming: incoming, restoredHistory: restored)
        XCTAssertTrue(line.contains("field="), line)
        XCTAssertFalse(line.contains("reason=none"), line)
    }

    func testRollforwardDiffLineUnifiesNormalizationWithVerdict() {
        // Review P1 regression (2026-09-18): diff diagnostics must use the same rules as
        // the verdict — benign rounds with arguments string≡object in the prefix must not
        // block, else a real divergence (later content change) gets misreported as the first.
        func user(_ text: String) -> SimiGo.JSONValue {
            .object(["role": .string("user"), "content": .string(text)])
        }
        func asst(_ args: SimiGo.JSONValue) -> SimiGo.JSONValue {
            .object(["role": .string("assistant"), "content": .string(""),
                     "tool_calls": .array([.object([
                        "type": .string("function"),
                        "id": .string("call_1"),
                        "function": .object(["name": .string("t"), "arguments": args]),
                     ])])])
        }
        // restored must be a true prefix of incoming and shorter (diff's historyCount guard).
        let incoming = [user("a"), asst(.string("{\"a\": 1}")), user("b-new"), user("c")]
        let restored = [user("a"), asst(.object(["a": .number(1)])), user("b-old")]
        XCTAssertFalse(SimiGo.ExecutionPolicy.rollforwardCompatible(
            incoming: incoming, restoredHistory: restored))
        let line = SimiGo.ExecutionPolicy.rollforwardDiffLine(
            incoming: incoming, restoredHistory: restored)
        XCTAssertTrue(line.contains("index=2 field=content"), line)
        XCTAssertFalse(line.contains("tool_calls"), line)
    }

    func testConditionalRestoreGate() {
        // old rf on → always allow (no delta gate, keeps pre-a210155 semantics A/B-able)
        XCTAssertEqual(
            SimiGo.ExecutionPolicy.conditionalRestoreGate(
                configuration: .init(legacyRollforwardEnabled: true,
                                     conditionalRestoreEnabled: false,
                                     restoreDeltaLimitTokens: 8192),
                incoming: [], ledgerCount: 0),
            .allowed)
        // both off → disabled (pure extend)
        XCTAssertEqual(
            SimiGo.ExecutionPolicy.conditionalRestoreGate(
                configuration: .init(legacyRollforwardEnabled: false,
                                     conditionalRestoreEnabled: false,
                                     restoreDeltaLimitTokens: 8192),
                incoming: [], ledgerCount: 0),
            .skipDisabled)
        // conditional on + small delta (400 chars ≈ 107 tok rough) → allow
        let small = SimiGo.JSONValue.object([
            "role": .string("tool"),
            "content": .string(String(repeating: "x", count: 400))])
        XCTAssertEqual(
            SimiGo.ExecutionPolicy.conditionalRestoreGate(
                configuration: .init(legacyRollforwardEnabled: false,
                                     conditionalRestoreEnabled: true,
                                     restoreDeltaLimitTokens: 8192),
                incoming: [small], ledgerCount: 0),
            .allowed)
        // conditional on + large delta (40k chars ≈ 10k tok rough > 8192 gate) → reject,
        // and return the estimate for the trace
        let big = SimiGo.JSONValue.object([
            "role": .string("tool"),
            "content": .string(String(repeating: "x", count: 40_000))])
        let decision = SimiGo.ExecutionPolicy.conditionalRestoreGate(
            configuration: .init(legacyRollforwardEnabled: false,
                                 conditionalRestoreEnabled: true,
                                 restoreDeltaLimitTokens: 8192),
            incoming: [big], ledgerCount: 0)
        guard case .skipDeltaTooLarge(let estimate) = decision else {
            return XCTFail("expected skipDeltaTooLarge, got \(decision)")
        }
        XCTAssertGreaterThan(estimate, 8192)
    }

    func testEstimateDeltaTokens() {
        func user(_ text: String) -> SimiGo.JSONValue {
            .object(["role": .string("user"), "content": .string(text)])
        }
        // full ledger coverage → 0
        XCTAssertEqual(
            SimiGo.ExecutionPolicy.estimateDeltaTokens(
                incoming: [user("a")], ledgerCount: 1), 0)
        // new messages = compact-JSON char count ÷ 4 ({"role":"user","content":"bbbb"}
        // is 32 chars under either key order → 32/4 = 8; length is key-order independent)
        XCTAssertEqual(
            SimiGo.ExecutionPolicy.estimateDeltaTokens(
                incoming: [user("a"), user("bbbb")], ledgerCount: 1), 8)
    }

    func testEstimateDeltaTokensCJK() {
        // CJK-aware measure (log-only calibration control): CJK char ≈1 token, others ÷4.
        // 400 CJK chars ≈ 400 tok — chars÷4 gives only ~100 (≈4× under),
        // which is how 2026-09-18 production 12k-level backfills all passed the 8192 gate.
        let cjk = String(repeating: "小说", count: 200)
        let message: SimiGo.JSONValue = .object([
            "role": .string("tool"), "content": .string(cjk)])
        let est = SimiGo.ExecutionPolicy.estimateDeltaTokensCJK(
            incoming: [message], ledgerCount: 0)
        XCTAssertGreaterThanOrEqual(est, 400)
        XCTAssertLessThan(est, 430)  // 包装层 ASCII ÷4
        // Control: chars÷4 gives only ~1/4 on the same input — the gate's distortion scale
        let asciiEst = SimiGo.ExecutionPolicy.estimateDeltaTokens(
            incoming: [message], ledgerCount: 0)
        XCTAssertGreaterThan(asciiEst, 0)
        XCTAssertLessThan(asciiEst * 3, est)
    }
}
