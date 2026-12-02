import Foundation
import XCTest
import SimiGoRuntimeContract

@testable import SimiGo

/// 让出工具位（owner 2026-12-02）。元素摘要低于折叠下限时 `elementDigest`
/// 返回的是「去掉首尾空白的原文」——那不是摘要，是 trim。旧判据只写
/// `digest != text`，于是一次 trim 也算「置换成功」：codex 真流量实测
/// （session 01a236c7，20:46:59）一轮里唯一被换掉的是 140 字的
/// function_call_output，140→139 省 1 个字节，代价是改写了工具槽的客户端
/// 字节，而同一轮真正的答复反倒没动。
///
/// 这里钉住新判据：**必须真缩短才换**。没有真收益就不碰它，工具位让给客户端
/// 原文；真该折的（远超下限）照旧折。
final class ElementDigestYieldTests: XCTestCase {
    private var previousHome: String?
    private var homeURL: URL!

    override func setUpWithError() throws {
        previousHome = ProcessInfo.processInfo.environment["SIMIGO_HOME"]
        homeURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(
                "simigo-element-yield-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: homeURL, withIntermediateDirectories: true)
        setenv("SIMIGO_HOME", homeURL.path, 1)
    }

    override func tearDownWithError() throws {
        if let previousHome {
            setenv("SIMIGO_HOME", previousHome, 1)
        } else {
            unsetenv("SIMIGO_HOME")
        }
    }

    private func openDatabase() throws -> ESISDatabase {
        let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
        try db.runMigrations()
        return db
    }

    private func makeServer() -> HTTPServer {
        HTTPServer(
            port: 0,
            modelId: "test-model",
            generateHandler: { _, _, _, _, _, _, _, _, _, _ in
                GenerationResult(text: "", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                SessionCacheMetadata(
                    storageKey: "test/main", modelId: "test-model",
                    savedAt: Date(), history: [])
            },
            deleteBranchHandler: { _, _, _, _ in
                BranchDeletionOutcome(
                    deletedBranch: "", hadLiveSession: false,
                    hadCheckpointFile: false, generation: 1,
                    remainingLiveBranches: [], remainingCheckpointBranches: [])
            },
            listBranchesHandler: { _, _ in (live: [], checkpoints: []) },
            checkHealthHandler: { true }
        )
    }

    private func message(role: String, text: String) -> JSONValue {
        .object([
            "role": .string(role),
            "content": .string(text),
            "tool_call_id": .string("call-1"),
        ])
    }

    /// 只有 trim 可做时：一个都不换，数组原样交回客户端字节。
    func testTrimOnlyRoundYieldsTheToolSlotAndChangesNothing() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-yield-trim"
        // 140 字上下的工具读数（codex 实测那条的量级），首尾各一个换行：
        // 远低于 tool 折叠下限 1260，`elementDigest` 只会把它 trim 一遍。
        let short = "\n" + String(repeating: "读数一行", count: 34) + "\n"
        XCTAssertLessThan(short.count, 1260, "用例本身要落在折叠下限之内")
        let original: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "问1"),
            message(role: "tool", text: short),
            message(role: "user", text: "问2"),
        ]

        let substituted = try server.elementSubstitutedMessages(
            db: db, sessionID: session,
            original: original, messages: original,
            needIndex: 3, from: 0)

        XCTAssertNil(substituted, "只有 trim 可做时不得改写任何元素")
        // 摘要仍然落库（下一次同一元素照旧可查），只是这一轮不用它改字节。
        let known = try db.elementDigests(sessionID: session)
        XCTAssertEqual(known.count, 1)
        XCTAssertEqual(
            known.values.first,
            short.trimmingCharacters(in: .whitespacesAndNewlines),
            "低于下限的元素摘要就是 trim 后的原文——正因如此它不配当替换")
    }

    /// 同一轮里既有该折的大工具读数、又有只够 trim 的小读数：只折大的，
    /// 小的让出工具位；元素数、顺序、role 都不变。
    func testFoldableElementIsSubstitutedWhileTheShortOneKeepsClientBytes() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-yield-mixed"
        let long = String(repeating: "工具读数明细一行", count: 200)   // 1600 字
        XCTAssertGreaterThan(long.count, 1260, "用例本身要超过 tool 折叠下限")
        let short = "\n  ok  \n"
        let original: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "问1"),
            message(role: "tool", text: long),
            message(role: "tool", text: short),
            message(role: "user", text: "问2"),
        ]

        let substituted = try XCTUnwrap(try server.elementSubstitutedMessages(
            db: db, sessionID: session,
            original: original, messages: original,
            needIndex: 4, from: 0))

        XCTAssertEqual(substituted.count, original.count, "元素数不变")
        XCTAssertEqual(substituted[2].object?["role"]?.string, "tool", "role 不变")
        let folded = try XCTUnwrap(substituted[2].object?["content"]?.string)
        XCTAssertLessThan(folded.count, long.count, "大读数必须真缩短")
        XCTAssertTrue(
            folded.hasPrefix("[元素摘要·tool"),
            "折过的要自报家门：\(folded.prefix(40))")
        XCTAssertEqual(
            substituted[3].object?["content"]?.string, short,
            "只够 trim 的小读数让出工具位，客户端字节原样保留")
        // 问句与 system 是锚点，永不改写。
        XCTAssertEqual(substituted[0].object?["content"]?.string, "sys")
        XCTAssertEqual(substituted[1].object?["content"]?.string, "问1")
        XCTAssertEqual(substituted[4].object?["content"]?.string, "问2")
    }
}
