import Foundation
import XCTest
import SimiGoRuntimeContract

@testable import SimiGo

/// A request that carries no assistant/tool element observes nothing about the
/// conversation; side calls (titles, suggestions) arrive exactly like that. It must
/// neither replace the session fingerprint nor prune the digest table.
final class ElementlessRequestTests: XCTestCase {
    override func setUp() {
        super.setUp()
        VolatileElementSessions.reset()
    }

    /// The fingerprint belongs to the conversation, not to whatever request came last.
    func testElementlessRequestDoesNotReplaceSessionFingerprint() {
        _ = VolatileElementSessions.note(
            session: "s", firstUserSHA: "问1", liveKeys: ["a"])
        let side = VolatileElementSessions.note(
            session: "s", firstUserSHA: "起个标题", liveKeys: [])
        XCTAssertFalse(side.firstUserChanged, "旁路请求不算对话换了")
        XCTAssertEqual(side.previousKeys, ["a"])
        let real = VolatileElementSessions.note(
            session: "s", firstUserSHA: "问1", liveKeys: ["a", "b"])
        XCTAssertFalse(real.firstUserChanged, "真轮的首问没变，就不该整表作废")
    }

    /// A leg whose text restates its own tool arguments is the call, not an answer.
    func testToolArgumentEchoIsRecognisedAsJSONNotBytes() {
        let args = #"{"title":"更新 SimiGo 代码图谱"}"#
        XCTAssertTrue(HTTPServer.echoesToolCall(args, [args]))
        XCTAssertTrue(HTTPServer.echoesToolCall(
            "{ \"title\" : \"更新 SimiGo 代码图谱\" }", [args]))
        XCTAssertFalse(HTTPServer.echoesToolCall(
            #"{"title":"别的标题"}"#, [args]))
        XCTAssertFalse(HTTPServer.echoesToolCall("已刷新代码图谱", [args]))
    }
}

/// 元素置换的判据（owner 2026-12-03 拆门）。
///
/// 判据只剩两条结构性条件：渲染数组与客户端数组同字节、摘要非空且与原文有
/// 差异。摘要算出来多长不归替换循环判——机械摘要是确定性函数、毫秒级、零模型
/// 调用，trim 也是一种摘要，照样换。上一版加的「必须真缩短」是一道自设的门
/// （为了让出工具位），已拆；本文件钉住拆掉之后的形状。
final class ElementDigestSubstitutionTests: XCTestCase {
    private var previousHome: String?
    private var homeURL: URL!

    override func setUpWithError() throws {
        previousHome = ProcessInfo.processInfo.environment["SIMIGO_HOME"]
        homeURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(
                "simigo-element-sub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: homeURL, withIntermediateDirectories: true)
        setenv("SIMIGO_HOME", homeURL.path, 1)
        VolatileElementSessions.reset()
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

    /// 只有 trim 可做的元素也换：摘要与原文不同就是一次真置换，不判「值不值」。
    func testTrimOnlyElementIsSubstituted() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-sub-trim"
        // 140 字上下的工具读数（codex 实测那条的量级），首尾各一个换行：
        // 远低于 tool 折叠下限，`elementDigest` 只会把它 trim 一遍。
        let short = "\n" + String(repeating: "读数一行", count: 34) + "\n"
        XCTAssertLessThan(short.count, 1260, "用例本身要落在折叠下限之内")
        let original: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "问1"),
            message(role: "tool", text: short),
            message(role: "user", text: "问2"),
        ]

        let substituted = try XCTUnwrap(try server.elementSubstitutedMessages(
            db: db, sessionID: session,
            original: original, messages: original,
            needIndex: 3, from: 0))

        XCTAssertEqual(substituted.count, original.count, "元素数不变")
        XCTAssertEqual(
            substituted[2].object?["content"]?.string,
            short.trimmingCharacters(in: .whitespacesAndNewlines),
            "trim 与原文有差异就换：这正是拆掉的那道门之前会跳过的元素")
        // 问句与 system 是锚点，永不改写。
        XCTAssertEqual(substituted[0].object?["content"]?.string, "sys")
        XCTAssertEqual(substituted[1].object?["content"]?.string, "问1")
        XCTAssertEqual(substituted[3].object?["content"]?.string, "问2")
    }

    /// The element-less request must not prune. Pruning with an empty keep set wiped
    /// the session (qoder 0e124ca9: 139 rows at 07:30, 0 rows after a messages=2
    /// suggestion call), so the next real turn resent every leg raw.
    func testElementlessRequestKeepsDigestTable() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-less-side-call"
        let readout = "\n" + String(repeating: "读数一行", count: 34) + "\n"
        let real: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "问1"),
            message(role: "tool", text: readout),
            message(role: "user", text: "问2"),
        ]
        _ = try server.elementSubstitutedMessages(
            db: db, sessionID: session,
            original: real, messages: real, needIndex: 3, from: 0)
        XCTAssertEqual(
            try db.elementDigests(sessionID: session).count, 1, "先登记一条")

        let side: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "给这段对话起个标题"),
        ]
        _ = try server.elementSubstitutedMessages(
            db: db, sessionID: session,
            original: side, messages: side, needIndex: 1, from: 0)
        XCTAssertEqual(
            try db.elementDigests(sessionID: session).count, 1,
            "旁路请求没有元素可保，不能整表删除")
    }

    /// 同轮的大工具读数与小读数都换；元素数、顺序、role 都不变。
    func testMixedElementsAreBothSubstituted() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-sub-mixed"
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
        let folded = try XCTUnwrap(substituted[2].object?["content"]?.string)
        XCTAssertLessThan(folded.count, long.count, "大读数照旧真缩短")
        // v2 起工具腿由 MechanicalDigest 渲染，自报家门的前缀是 `[leg v2 …]`
        // 或兜底的 `[leg 原文 …]`，不再是 v1 的 `[元素摘要·tool`。
        XCTAssertTrue(
            folded.hasPrefix("[leg "),
            "折过的要自报家门：\(folded.prefix(40))")
        XCTAssertEqual(
            substituted[3].object?["content"]?.string, "ok",
            "小读数 trim 也换（拆门后不再让出工具位）")
    }

    /// 元素本来就是规范形态（trim 前后同字节）：一个都不换，也不落空摘要。
    func testCanonicalElementIsLeftByteIdentical() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-sub-canonical"
        let original: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "问1"),
            message(role: "tool", text: "ok"),
            message(role: "user", text: "问2"),
        ]

        let substituted = try server.elementSubstitutedMessages(
            db: db, sessionID: session,
            original: original, messages: original,
            needIndex: 3, from: 0)

        XCTAssertNil(substituted, "摘要与原文同字节时没有可换的东西")
    }

    /// 客户端不再重发某个元素时，它的摘要行清掉（owner 2026-12-03）。
    ///
    /// 元素摘要是易失过程的摘要：agent 给出结论时常常把中间工具轮从数组里
    /// 拿掉，那些行再没有渲染会引用。留着不是"多一分保险"，是白占空间——
    /// 真需要时按内容重算即可，机械摘要字节相同。
    func testDigestsOfDroppedElementsArePruned() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-prune"
        let first = String(repeating: "长读数一行", count: 300)
        let second = String(repeating: "另一段读数", count: 300)
        let withTools: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "问1"),
            message(role: "tool", text: first),
            message(role: "tool", text: second),
            message(role: "user", text: "问2"),
        ]
        _ = try server.elementSubstitutedMessages(
            db: db, sessionID: session,
            original: withTools, messages: withTools,
            needIndex: 4, from: 0)
        XCTAssertEqual(try db.elementDigests(sessionID: session).count, 2)

        // 突变：两个工具轮消失，只留最终答复。
        let mutated: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "问1"),
            message(role: "assistant", text: "最终结论"),
            message(role: "user", text: "问2"),
        ]
        _ = try server.elementSubstitutedMessages(
            db: db, sessionID: session,
            original: mutated, messages: mutated,
            needIndex: 3, from: 0)

        let remaining = try db.elementDigests(sessionID: session)
        XCTAssertEqual(remaining.count, 1, "被丢弃的工具轮摘要应清掉")
        XCTAssertEqual(
            remaining.values.first, "最终结论",
            "留下的应当是最后那个答复自己的摘要")
    }

    /// 探针只落形状：消失的元素数由两轮键集差算出来，正文一个字都不进库。
    func testProbeCountsVanishedElementsAndNeverWritesContent() throws {
        let db = try openDatabase()
        defer { db.close() }
        let session = "probe-\(UUID().uuidString)"
        func key(_ text: String) -> String {
            HTTPServer.elementKey(
                role: "tool", textSHA256: TurnDigestText.sourceSHA256(text))
        }
        let secret = "SECRET-BODY-\(UUID().uuidString)"
        let messages: [Any] = [
            ["role": "tool", "content": secret],
            ["role": "assistant", "content": "中间结论"],
        ]
        PromptShapeProbe.record(
            db: db, session: session, messages: messages,
            roles: ["tool": 1, "assistant": 1],
            liveKeys: [key(secret), key("中间结论")], known: 2,
            dropped: 0, replaced: 0, window: (2, 3),
            firstUser: "aaaa", previousKeys: nil, reset: false)
        // 突变：工具轮消失，只剩一条答复。上一轮的两个键没了一个。
        PromptShapeProbe.record(
            db: db, session: session,
            messages: [["role": "assistant", "content": "中间结论"]],
            roles: ["assistant": 1],
            liveKeys: [key("中间结论")], known: 2,
            dropped: 1, replaced: 1, window: (1, 2),
            firstUser: "aaaa",
            previousKeys: [key(secret), key("中间结论")], reset: false)

        let mine = try db.promptShapes(sessionID: session)
        XCTAssertEqual(mine.count, 2)
        XCTAssertFalse(mine[0].itemsJSON.contains(secret), "探针不落内容")
        XCTAssertNil(mine[0].prevMissing, "第一条请求没有上一轮")
        XCTAssertEqual(mine[1].prevLive, 2)
        XCTAssertEqual(mine[1].prevMissing, 1, "消失的元素数 = 上一轮键集减去本轮")
        XCTAssertEqual(mine[1].dropped, 1)
        XCTAssertTrue(mine[1].itemsJSON.contains("\"kind\":\"message\""))
        XCTAssertEqual(mine[1].windowStart, 1)
        XCTAssertEqual(mine[1].windowEnd, 2)
    }

    /// 腿进易失表，与折不折无关（owner 2026-12-03）。
    ///
    /// 这条请求的折叠区间是空的（两个 user 之间没有 assistant/tool），替换
    /// 一定是 0。但两只腿——一次 tool_call 和它的 tool_result——仍然要进
    /// `element_digests`，带 call_id 与 name。否则「这条腿带了什么、属于哪次
    /// 调用、结果正文的 sha 是哪个」在库外就没人答得上来。
    func testToolLegsAreRecordedBeforeAnyBoundary() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "legs-\(UUID().uuidString)"
        let callArgs = #"{"path":"/tmp/readme.md"}"#
        let array: [JSONValue] = [
            .object(["role": .string("user"), "content": .string("问一")]),
            .object([
                "role": .string("assistant"),
                "content": .string(""),
                "tool_calls": .array([
                    .object([
                        "id": .string("call_1"),
                        "function": .object([
                            "name": .string("read_file"),
                            "arguments": .string(callArgs),
                        ]),
                    ]),
                ]),
            ]),
            .object([
                "role": .string("tool"),
                "tool_call_id": .string("call_1"),
                "content": .string("工具结果正文"),
            ]),
            .object(["role": .string("user"), "content": .string("问二")]),
        ]
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session,
            original: array, messages: array, needIndex: 3)

        let legs = try db.elementLegRows(sessionID: session)
        XCTAssertEqual(legs.count, 2, "两只腿都要进易失表")
        XCTAssertEqual(Set(legs.map(\.kind)), ["tool_call", "tool_result"])
        XCTAssertEqual(Set(legs.compactMap(\.callID)), ["call_1"], "call 与 result 靠 call_id 对上")
        XCTAssertEqual(
            legs.first { $0.kind == "tool_call" }?.name, "read_file")
        XCTAssertEqual(
            legs.first { $0.kind == "tool_result" }?.bytesIn, "工具结果正文".count)
    }

    /// 当前问句之后的腿：第一次生字节，第二次起换摘要（owner 2026-12-03）。
    ///
    /// 这是产品里真正的生字节大头。实测一条 codex 请求 185 个元素里 87 条腿
    /// 占 86% 字符，且全在当前问句之后，折叠区间一条都盖不到。时序判据只有
    /// 一条：上一请求表里已经有这条摘要才换——模型必须先读到生字节，才知道
    /// 下一步做什么。换了以后前缀里除新生那几条腿，其余字节与上一请求相同。
    func testLegBehindTheQuestionIsReplacedOnlyOnceItsDigestIsKnown() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "leg-tail-\(UUID().uuidString)"
        let reading = String(repeating: "读数行\n", count: 400)
        let array: [JSONValue] = [
            .object(["role": .string("user"), "content": .string("问一")]),
            .object(["role": .string("user"), "content": .string("问二")]),
            .object([
                "role": .string("tool"),
                "tool_call_id": .string("call_9"),
                "content": .string(reading),
            ]),
        ]
        // 第一次：腿在问句之后、表里没有它 → 原字节进数组，摘要只算不换。
        let first = try server.digestSubstitutedMessages(
            db: db, sessionID: session,
            original: array, messages: array, needIndex: 1)
        XCTAssertNil(first, "第一次必须发原字节，否则模型永远读不到工具输出")
        XCTAssertEqual(try db.elementLegRows(sessionID: session).count, 1,
                       "算过的摘要要落在易失表里")

        // 第二次：同一只腿又随数组回来，摘要已在表里 → 换。
        let second = try server.digestSubstitutedMessages(
            db: db, sessionID: session,
            original: array, messages: array, needIndex: 1)
        let out = try XCTUnwrap(second)
        XCTAssertEqual(out.count, array.count, "替换不改数组形状")
        XCTAssertEqual(out[0], array[0], "问句一个字节都不动")
        XCTAssertEqual(out[1], array[1], "问句一个字节都不动")
        let replacedText = try XCTUnwrap(out[2].object?["content"]?.string)
        XCTAssertNotEqual(replacedText, reading)
        XCTAssertTrue(replacedText.hasPrefix("[leg "),
                      "换进去的是摘要，不是原文的另一种截断写法")
        XCTAssertLessThan(replacedText.count, reading.count)
    }

    /// 单问句会话：历史段没有可折的元素，腿照样要换（owner 2026-12-03）。
    ///
    /// 实测 qoder 2026-12-03：一问 + 一长串工具轮，trunkEnd == needIndex，早退
    /// 把尾部循环整条关掉——32 次请求 replaced 全 0，数组字符从 43k 单调爬到 49k，
    /// 25 条工具腿全以生字节进 prompt。本例把「历史段不可折」和「本请求无事可
    /// 做」分开：第一次生字节（永不改写），第二次起换摘要。
    func testLegInSingleQuestionSessionIsReplacedOnceDigestKnown() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "leg-single-\(UUID().uuidString)"
        let reading = String(repeating: "读数行\n", count: 400)
        let array: [JSONValue] = [
            .object(["role": .string("system"), "content": .string("sys")]),
            .object(["role": .string("user"), "content": .string("问一")]),
            .object([
                "role": .string("tool"),
                "tool_call_id": .string("call_1"),
                "content": .string(reading),
            ]),
        ]
        // 第一次：表里没有这只腿 → 数组一个字节都不改，摘要只算不换。
        let first = try server.digestSubstitutedMessages(
            db: db, sessionID: session, original: array, messages: array, needIndex: 1)
        XCTAssertEqual(first, array, "第一次必须原样发出")
        XCTAssertEqual(try db.elementLegRows(sessionID: session).count, 1,
                       "腿要在进数组时就登记，否则永远等不到第二次")

        // 第二次：同一只腿随数组回来 → 换成摘要。
        let second = try server.digestSubstitutedMessages(
            db: db, sessionID: session, original: array, messages: array, needIndex: 1)
        let out = try XCTUnwrap(second, "单问句会话里腿的第二次必须换")
        XCTAssertEqual(out.count, array.count, "替换不改数组形状")
        XCTAssertEqual(out[0], array[0], "system 不动")
        XCTAssertEqual(out[1], array[1], "问句一个字节都不动")
        XCTAssertTrue(
            try XCTUnwrap(out[2].object?["content"]?.string).hasPrefix("[leg "),
            "换进去的是摘要")
    }

    /// 数组里没有历史（压缩/中断后回原窗口的样子）时，摘要也按数组回收。
    ///
    /// 这条路径以前一个都不删：元素路径才 prune，而压缩后的请求根本走不到
    /// 元素路径。owner 2026-12-03：能探测出哪些工具结果真进了数组，其余就是
    /// 无用行——那是恢复事实，不是丢证据。
    ///
    /// 回收发生在**下一次带元素的请求**上，不在这次空数组请求上：空数组既可能是
    /// 压缩后的会话，也可能是一条旁路调用（起标题/建议），两者结构上没有区别。
    /// 空 keep 集 prune 会整表抹掉，而抹掉的代价是下一轮把腿全量重发、前缀位移；
    /// 留一行过期摘要的代价只是占地方。所以空数组请求只观察、不动表。
    func testDigestsOfDroppedElementsArePrunedWithoutAnchorableHistory() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-prune-noanchor"
        let toolText = String(repeating: "中间读数", count: 400)
        let toolKey = HTTPServer.elementKey(
            role: "tool", textSHA256: TurnDigestText.sourceSHA256(toolText))
        try db.storeElementDigests(
            sessionID: session,
            rows: [(
                key: toolKey,
                role: "tool",
                textSHA256: TurnDigestText.sourceSHA256(toolText),
                digest: TurnDigestText.elementDigest(role: "tool", text: toolText),
                bytesIn: toolText.count,
                bytesOut: TurnDigestText.elementDigest(role: "tool", text: toolText).count
            )])
        XCTAssertEqual(try db.elementDigests(sessionID: session).count, 1)

        // 只有当前问句：数组里一条历史都不剩。
        let collapsed: [JSONValue] = [message(role: "user", text: "问1")]
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session,
            original: collapsed, messages: collapsed, needIndex: 0)
        XCTAssertEqual(
            try db.elementDigests(sessionID: session).count, 1,
            "空数组请求只观察、不动表：它和旁路调用结构相同")

        // 下一次带元素的请求按自己的数组回收：不在数组里的行这时才删。
        let resumed: [JSONValue] = [
            message(role: "user", text: "问1"),
            message(role: "assistant", text: "答1"),
        ]
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session,
            original: resumed, messages: resumed, needIndex: 2)
        XCTAssertNil(
            try db.elementDigests(sessionID: session)[toolKey],
            "数组里没有的元素，摘要行不再留着")
    }

    /// 首个 user 问句换了，就是另一段对话：易失记录整表作废（owner 2026-12-03）。
    ///
    /// 这条不靠窗口 ID，也不靠元素重合度——问句对不上，旧工具结果跟当前
    /// prompt 就没有关系，留着只是占地方。
    func testNewFirstQuestionVoidsVolatileRows() throws {
        let server = makeServer()
        let db = try openDatabase()
        defer { db.close() }
        let session = "element-reset"
        let toolText = String(repeating: "旧对话的读数", count: 300)
        let digest = TurnDigestText.elementDigest(role: "tool", text: toolText)
        try db.storeElementDigests(
            sessionID: session,
            rows: [(key: HTTPServer.elementKey(
                role: "tool",
                textSHA256: TurnDigestText.sourceSHA256(toolText)),
                role: "tool",
                textSHA256: TurnDigestText.sourceSHA256(toolText),
                digest: digest, bytesIn: toolText.count,
                bytesOut: digest.count)])
        XCTAssertEqual(try db.elementDigests(sessionID: session).count, 1)

        // 第一段对话：问句 A。
        let conversationA: [JSONValue] = [
            message(role: "user", text: "问句A"),
            message(role: "assistant", text: "答复A"),
            message(role: "user", text: "追问A"),
        ]
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session,
            original: conversationA, messages: conversationA, needIndex: 2)

        // 同一会话 id，但开头换成了问句 B：另一段对话。
        let conversationB: [JSONValue] = [
            message(role: "user", text: "问句B"),
            message(role: "assistant", text: "答复B"),
            message(role: "user", text: "追问B"),
        ]
        _ = try server.digestSubstitutedMessages(
            db: db, sessionID: session,
            original: conversationB, messages: conversationB, needIndex: 2)

        let remaining = try db.elementDigests(sessionID: session)
        XCTAssertFalse(
            remaining.values.contains(digest),
            "换了一段对话，上一段对话的易失摘要不该留着")
    }
}
