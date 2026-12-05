import XCTest

@testable import SimiGo

/// L35：三 ingress 形状 → canonical IR 的单测与「同输入同输出」字节稳定性自测。
/// 夹具取自三客户端真实形状（00142793 采样证据；DB 只存 user/assistant、
/// tool 结构只在 wire 面，codex 线走 responses items＋developer role）。
final class IngressIRTests: XCTestCase {

    // MARK: - 夹具

    private static let chatWireJSON = """
    {
      "messages": [
        {"role": "system", "content": "你是仓库助理。"},
        {"role": "user", "content": "读 build 目录"},
        {"role": "assistant", "content": null,
         "tool_calls": [{"id": "call_a", "type": "function",
                         "function": {"name": "read_file", "arguments": "{\\"path\\":\\"build\\"}"}}]},
        {"role": "tool", "tool_call_id": "call_a", "content": "3 files"},
        {"role": "user", "content": [{"type": "text", "text": "总结一下"}]}
      ],
      "tools": [{"type": "function", "function": {"name": "read_file",
                 "description": "读一个文件",
                 "parameters": {"type": "object", "properties": {"path": {"type": "string"}}}}}]
    }
    """

    /// 与 chatWireJSON **同一会话**的 Responses 形态：instructions＋items。
    private static let responsesWireJSON = """
    {
      "instructions": "你是仓库助理。",
      "input": [
        {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "读 build 目录"}]},
        {"type": "function_call", "call_id": "call_a", "name": "read_file", "arguments": "{\\"path\\":\\"build\\"}"},
        {"type": "function_call_output", "call_id": "call_a", "output": "3 files"},
        {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "总结一下"}]}
      ],
      "tools": [{"type": "function", "name": "read_file", "description": "读一个文件",
                 "parameters": {"type": "object", "properties": {"path": {"type": "string"}}}}]
    }
    """

    private static func decode(_ json: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    }

    private static func arrayOrNil(_ value: JSONValue?) -> [JSONValue]? {
        guard case .array(let items)? = value else { return nil }
        return items
    }

    private static func array(_ value: JSONValue?) throws -> [JSONValue] {
        guard case .array(let items)? = value else {
            XCTFail("expected array in wire fixture")
            return []
        }
        return items
    }

    private static func chatConversation() throws -> IRConversation {
        let object = try XCTUnwrap(try decode(chatWireJSON).object)
        return try ChatCompletionsIngressAdapter().adapt(
            messages: try array(object["messages"]),
            tools: Self.arrayOrNil(object["tools"]))
    }

    private static func responsesConversation() throws -> IRConversation {
        let object = try XCTUnwrap(try decode(responsesWireJSON).object)
        return try ResponsesIngressAdapter().adapt(
            input: object["input"] ?? .null,
            instructions: object["instructions"]?.string,
            tools: Self.arrayOrNil(object["tools"]))
    }

    // MARK: - Chat Completions adapter

    func testChatAdapterCoversFullShape() throws {
        let conversation = try Self.chatConversation()
        XCTAssertEqual(conversation.messages.count, 5)
        XCTAssertEqual(conversation.messages[0].role, .system)
        XCTAssertEqual(conversation.messages[2].toolCalls?.count, 1)
        XCTAssertEqual(conversation.messages[2].toolCalls?.first?.name, "read_file")
        XCTAssertEqual(conversation.messages[2].toolCalls?.first?.argumentsJSON, "{\"path\":\"build\"}")
        XCTAssertNil(conversation.messages[2].content)
        XCTAssertEqual(conversation.messages[3].role, .tool)
        XCTAssertEqual(conversation.messages[3].toolCallID, "call_a")
        XCTAssertEqual(conversation.messages[4].content, [.text("总结一下")])
        XCTAssertEqual(conversation.tools.count, 1)
        XCTAssertEqual(conversation.tools[0].name, "read_file")
        XCTAssertTrue(conversation.tools[0].parametersJSON?.contains("\"path\"") == true)
    }

    // MARK: - Responses adapter

    func testResponsesAdapterCoversCodexShape() throws {
        let conversation = try Self.responsesConversation()
        XCTAssertEqual(conversation.messages.count, 5)
        XCTAssertEqual(conversation.messages[0].role, .system)
        XCTAssertEqual(conversation.messages[0].content, [.text("你是仓库助理。")])
        XCTAssertEqual(conversation.messages[2].toolCalls?.first?.callID, "call_a")
        XCTAssertEqual(conversation.messages[3].role, .tool)
        XCTAssertEqual(conversation.messages[3].content, [.text("3 files")])
        XCTAssertEqual(conversation.tools[0].name, "read_file")
    }

    /// 跨 adapter 等价：同一会话的 chat 形与 responses 形归一后**字节全同**。
    /// 这是 canonical IR「语义相同 ⇒ 字节相同」的正控制。
    func testCrossAdapterCanonicalEquivalence() throws {
        let chat = try Self.chatConversation()
        let responses = try Self.responsesConversation()
        XCTAssertEqual(chat, responses)
        XCTAssertEqual(try chat.canonicalBytes(), try responses.canonicalBytes())
    }

    // MARK: - MCP adapter

    func testMCPAdapterMapsCallAndResult() throws {
        let adapter = MCPIngressAdapter()
        let call = try adapter.adaptCall(
            name: "simigo_is_search",
            arguments: .object(["query": .string("digest fork")]),
            callID: "req-1")
        XCTAssertEqual(call.role, .assistant)
        XCTAssertEqual(call.toolCalls?.first?.name, "simigo_is_search")
        XCTAssertTrue(call.toolCalls?.first?.argumentsJSON.contains("\"query\"") == true)
        let result = adapter.adaptResult(text: "2 hits", callID: "req-1")
        XCTAssertEqual(result.role, .tool)
        XCTAssertEqual(result.toolCallID, "req-1")
        XCTAssertEqual(result.content, [.text("2 hits")])
    }

    // MARK: - 字节稳定性（同输入同输出）

    func testCanonicalBytesAreStableAcrossRuns() throws {
        let conversation = try Self.chatConversation()
        let first = try conversation.canonicalBytes()
        for _ in 0..<3 {
            XCTAssertEqual(try conversation.canonicalBytes(), first)
        }
        // 字节面是合法 UTF-8 JSON 且顶层键序确定（sortedKeys）。
        let text = String(data: first, encoding: .utf8) ?? ""
        XCTAssertTrue(text.hasPrefix("{\"messages\":["))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: first, options: [.fragmentsAllowed]) as? [String: Any] != nil, true)
    }

    /// 同一会话、wire 键插入序不同——canonical 输出必须逐字节同。
    func testCanonicalBytesIgnoreWireKeyOrder() throws {
        let reordered = """
        {
          "tools": [{"function": {"parameters": {"properties": {"path": {"type": "string"}}, "type": "object"},
                     "description": "读一个文件", "name": "read_file"}, "type": "function"}],
          "messages": [
            {"content": "你是仓库助理。", "role": "system"},
            {"content": "读 build 目录", "role": "user"},
            {"tool_calls": [{"function": {"arguments": "{\\"path\\":\\"build\\"}", "name": "read_file"},
                             "id": "call_a", "type": "function"}],
             "content": null, "role": "assistant"},
            {"content": "3 files", "tool_call_id": "call_a", "role": "tool"},
            {"content": [{"text": "总结一下", "type": "text"}], "role": "user"}
          ]
        }
        """
        let object = try XCTUnwrap(try Self.decode(reordered).object)
        let conversation = try ChatCompletionsIngressAdapter().adapt(
            messages: try Self.array(object["messages"]),
            tools: Self.arrayOrNil(object["tools"]))
        XCTAssertEqual(try conversation.canonicalBytes(), try Self.chatConversation().canonicalBytes())
    }

    // MARK: - fail-closed 拒绝面

    func testChatAdapterRejectsOutOfRangeShapes() {
        let adapter = ChatCompletionsIngressAdapter()
        XCTAssertThrowsError(try adapter.adapt(
            messages: [.object(["role": .string("engine"), "content": .string("x")])])) { error in
            XCTAssertEqual(error as? IngressAdapterError, .unsupportedRole("engine"))
        }
        XCTAssertThrowsError(try adapter.adapt(messages: [.object([
            "role": .string("user"),
            "content": .array([.object(["type": .string("image_url"), "url": .string("https://x")])]),
        ])])) { error in
            XCTAssertEqual(error as? IngressAdapterError, .unsupportedContentPart("image_url"))
        }
        XCTAssertThrowsError(try adapter.adapt(
            messages: [.object(["role": .string("tool"), "content": .string("r")])])) { error in
            XCTAssertEqual(error as? IngressAdapterError, .missingField("tool_call_id"))
        }
    }

    func testResponsesAdapterKeepsUnknownItemsAsOpaqueSlots() throws {
        let adapter = ResponsesIngressAdapter()
        let conversation = try adapter.adapt(
            input: .array([.object(["type": .string("reasoning")])]))
        XCTAssertEqual(conversation.messages.count, 1)
        XCTAssertEqual(conversation.messages[0].role, .opaque)
        XCTAssertEqual(conversation.messages[0].name, "reasoning")
    }

    /// 没见过的工具类型不再让整面 IR 失明。IR 只回答「这个请求声明了什么」，
    /// 认不出的类型按结构原样入 digest，名字取 name → function.name → 类型名。
    func testResponsesAdapterPassesThroughUnknownToolTypes() throws {
        let conversation = try ResponsesIngressAdapter().adapt(
            input: .string("q"),
            tools: [
                .object(["type": .string("local_shell")]),
                .object([
                    "type": .string("local_shell_call"),
                    "name": .string("run"),
                    "description": .string("run a command"),
                    "env": .object(["cwd": .string("/tmp")]),
                ]),
            ])
        XCTAssertEqual(conversation.tools.map(\.name), ["local_shell", "run"])
        XCTAssertNil(conversation.tools[0].parametersJSON, "只有 type 的类型没有正文可收")
        // canonicalJSON 走 JSONEncoder 默认，`/` 会被转义成 `\/`。
        XCTAssertEqual(
            conversation.tools[1].parametersJSON,
            "{\"env\":{\"cwd\":\"\\/tmp\"}}")
        XCTAssertEqual(conversation.tools[1].description, "run a command")
    }

    /// chat 面同一套：非 function 的 chat 工具也照原样收，不再 throw。
    func testChatAdapterPassesThroughUnknownToolTypes() throws {
        let conversation = try ChatCompletionsIngressAdapter().adapt(
            messages: [.object(["role": .string("user"), "content": .string("q")])],
            tools: [
                .object(["type": .string("web_search")]),
                .object([
                    "type": .string("custom"),
                    "function": .object(["name": .string("apply_patch")]),
                    "format": .object(["syntax": .string("lark")]),
                ]),
            ])
        XCTAssertEqual(conversation.tools.map(\.name), ["web_search", "apply_patch"])
        XCTAssertNil(conversation.tools[0].parametersJSON)
        // 只剥 type/name/description；`function` 壳不是这三个键之一，照原样留着。
        XCTAssertEqual(
            conversation.tools[1].parametersJSON,
            "{\"format\":{\"syntax\":\"lark\"},\"function\":{\"name\":\"apply_patch\"}}")
    }

    /// codex 实际发的两种非 function 工具：custom（apply_patch，带 format、
    /// 没有 schema）与内置 web_search。以前这两种让整面 IR 记 ok=false，
    /// 观测点等于没接上（2026-12-04 实测每个请求都是
    /// `unsupported tool type: custom`）。
    func testResponsesAdapterAcceptsCustomAndBuiltinTools() throws {
        let conversation = try ResponsesIngressAdapter().adapt(
            input: .string("q"),
            tools: [
                .object([
                    "type": .string("custom"),
                    "name": .string("apply_patch"),
                    "description": .string("Apply a patch to files"),
                    "format": .object([
                        "type": .string("grammar"),
                        "syntax": .string("lark"),
                        "definition": .string("start: begin_patch hunk+ end_patch"),
                    ]),
                ]),
                .object([
                    "type": .string("web_search"),
                ]),
            ])
        XCTAssertEqual(conversation.tools.map(\.name), ["apply_patch", "web_search"])
        XCTAssertTrue(
            conversation.tools[0].parametersJSON?.contains("\"syntax\":\"lark\"") == true,
            "custom 的 format 照实收，不当成 JSON schema")
        XCTAssertNil(conversation.tools[1].parametersJSON, "内置工具没有 schema")
    }

    /// codex 一次真实请求的工具面：1 个 custom（apply_patch）+ 10 个 namespace
    /// 组（MCP 工具按组声明）+ 1 个 web_search。组必须摊平到组内每个工具：
    /// 组本身不是可调用工具，引擎把组名当函数名调用时，客户端按默认命名空间
    /// 查找，找不到任何东西。组内成员的平铺名 = 组名 + "_" + 成员名（codex 的
    /// ToolName 就是这么拼的），并带上组名，回程 function_call 要原样带回。
    /// 全库实测：namespace 10 812 次、custom 1 130 次、web_search 1 117 次。
    func testResponsesAdapterAcceptsCodexNamespaceGroups() throws {
        var tools: [JSONValue] = [
            .object([
                "type": .string("custom"),
                "name": .string("apply_patch"),
                "description": .string("Apply a patch to files"),
                "format": .object([
                    "type": .string("grammar"),
                    "syntax": .string("lark"),
                    "definition": .string("start: begin_patch hunk+ end_patch"),
                ]),
            ])
        ]
        for group in ["mcp__simigo", "mcp__codex_app", "mcp__node_repl"] {
            tools.append(.object([
                "type": .string("namespace"),
                "name": .string(group),
                "description": .string("MCP tools for \(group)"),
                "tools": .array([.object([
                    "name": .string("search"),
                    "description": .string("search the space"),
                ])]),
            ]))
        }
        tools.append(.object(["type": .string("web_search")]))

        let conversation = try ResponsesIngressAdapter().adapt(
            input: .string("q"), tools: tools)

        XCTAssertEqual(
            conversation.tools.map(\.flatName),
            [
                "apply_patch", "mcp__simigo_search", "mcp__codex_app_search",
                "mcp__node_repl_search", "web_search",
            ])
        let member = conversation.tools[1]
        XCTAssertEqual(member.name, "search", "IR 里存客户端声明的成员名，不存拼好的名字")
        XCTAssertEqual(member.namespace, "mcp__simigo")
        XCTAssertEqual(member.description, "search the space")
        XCTAssertNil(member.parametersJSON, "成员没有 schema 就不造 schema")
        XCTAssertNil(conversation.tools[0].namespace, "顶层工具不属于任何组")
        XCTAssertEqual(
            conversation.toolAddresses,
            [
                "mcp__simigo_search": IRToolAddress(namespace: "mcp__simigo", name: "search"),
                "mcp__codex_app_search": IRToolAddress(
                    namespace: "mcp__codex_app", name: "search"),
                "mcp__node_repl_search": IRToolAddress(
                    namespace: "mcp__node_repl", name: "search"),
            ])

        // 引擎收到的表里没有组，只有成员；形状是 chat 的嵌套 function。
        let rendered = conversation.renderChatTools()
        XCTAssertEqual(rendered.count, 5)
        XCTAssertEqual(
            rendered[1].object?["function"]?.object?["name"]?.string, "mcp__simigo_search")
    }

    /// A freeform tool (codex's apply_patch) is declared to a chat engine as the one
    /// string the model can fill. Declaring its format grammar as `parameters` hands
    /// the engine a schema nothing can satisfy, so the tool goes unused.
    func testFreeformToolRendersAsOneStringToAChatEngine() throws {
        let conversation = try ResponsesIngressAdapter().adapt(
            input: .string("q"),
            tools: [.object([
                "type": .string("custom"),
                "name": .string("apply_patch"),
                "description": .string("apply a patch"),
                "format": .object([
                    "type": .string("grammar"),
                    "syntax": .string("lark"),
                    "definition": .string("start: begin_patch"),
                ]),
            ])])
        let spec = try XCTUnwrap(conversation.tools.first)
        XCTAssertTrue(spec.isFreeform, "the declared type survives the crossing")
        let rendered = conversation.renderChatTools()
        XCTAssertEqual(
            rendered.first?.object?["function"]?.object?["name"]?.string, "apply_patch")
        let parameters = rendered.first?.object?["function"]?.object?["parameters"]?.object
        XCTAssertEqual(parameters?["type"]?.string, "object")
        XCTAssertEqual(
            parameters?["properties"]?.object?["input"]?.object?["type"]?.string, "string")
        XCTAssertEqual(parameters?["required"]?.array?.compactMap(\.string), ["input"])
    }

    /// The reply to that declaration comes back chat-shaped; it is turned into the
    /// item the client declared, because a `function_call` for apply_patch is not
    /// something codex can execute.
    func testFreeformCallComesBackAsCustomToolCall() {
        let state = ResponsesStreamState(freeformNames: ["apply_patch"])
        let events = state.appendToolCall(
            ParsedToolCall(
                id: "call-1", name: "apply_patch",
                arguments: ["input": .string("*** Begin Patch")]))
        let types = events.compactMap { $0["type"] as? String }
        XCTAssertTrue(types.contains("response.custom_tool_call_input.done"))
        let done = events.first { ($0["type"] as? String) == "response.output_item.done" }
        let item = done?["item"] as? [String: Any]
        XCTAssertEqual(item?["type"] as? String, "custom_tool_call")
        XCTAssertEqual(item?["input"] as? String, "*** Begin Patch")
    }

    /// 没有 `tools` 数组的 namespace 组退回原样记录：成员在哪不知道，就不猜。
    /// 这是摊平的兜底分支，不是主路径。
    func testResponsesAdapterNamespaceWithoutBodyHasNoSchema() throws {
        let conversation = try ResponsesIngressAdapter().adapt(
            input: .string("q"),
            tools: [.object([
                "type": .string("namespace"), "name": .string("mcp__simigo"),
            ])])
        XCTAssertEqual(conversation.tools.map(\.name), ["mcp__simigo"])
        XCTAssertNil(conversation.tools[0].parametersJSON)
        XCTAssertNil(conversation.tools[0].namespace, "兜底记录没有组名可带")
    }

    /// 回放一条带 namespace 的 function_call：平铺表里它是「组_成员」，
    /// 历史里也必须同名，否则模型看到自己调过不存在的工具。
    func testFunctionCallWithNamespaceReplaysUnderItsFlatName() throws {
        let conversation = try ResponsesIngressAdapter().adapt(
            input: .array([.object([
                "type": .string("function_call"),
                "call_id": .string("call-1"),
                "namespace": .string("mcp__simigo"),
                "name": .string("search"),
                "arguments": .string("{}"),
            ])]),
            tools: nil)
        XCTAssertEqual(
            conversation.messages.last?.toolCalls?.first?.name, "mcp__simigo_search")
    }

    // MARK: - parameters schema 的 canonical 键序

    func testParametersJSONIsCanonical() {
        let a = ChatCompletionsIngressAdapter.canonicalJSON(
            .object(["type": .string("object"), "properties": .object(["path": .object(["type": .string("string")])])]))
        let b = ChatCompletionsIngressAdapter.canonicalJSON(
            .object(["properties": .object(["path": .object(["type": .string("string")])]), "type": .string("object")]))
        XCTAssertEqual(a, b)
        XCTAssertTrue(a?.hasPrefix("{\"properties\":") == true)
    }

    // MARK: - L41 三面入口的观测面（fail-open，只记账）

    /// 记账成功路径：一条 `[INGRESS_IR]` 行，带 face、ok、16 位 ir sha 与消息/工具计数。
    func testIngressIRTraceRecordsConvergedRequest() throws {
        var lines: [String] = []
        IngressIRTrace.sink = { lines.append($0) }
        defer { IngressIRTrace.sink = nil }

        IngressIRTrace.emit("chat", Result { try Self.chatConversation() })

        let line = try XCTUnwrap(lines.first)
        XCTAssertTrue(line.hasPrefix("[INGRESS_IR] "), line)
        XCTAssertTrue(line.contains("\"face\":\"chat\""), line)
        XCTAssertTrue(line.contains("\"ok\":true"), line)
        XCTAssertTrue(line.contains("\"messages\":5"), line)
        XCTAssertTrue(line.contains("\"tools\":1"), line)
        let marker = try XCTUnwrap(line.range(of: "\"ir_sha256_16\":\""))
        XCTAssertEqual(line[marker.upperBound...].prefix(16).count, 16)
    }

    /// Trace failure path: when the adapter really rejects a shape (unknown role),
    /// the trace records ok=false and the request still proceeds.
    func testIngressIRTraceIsFailOpen() {
        var lines: [String] = []
        IngressIRTrace.sink = { lines.append($0) }
        defer { IngressIRTrace.sink = nil }

        IngressIRTrace.emit("responses", Result {
            try ResponsesIngressAdapter().adapt(
                input: .array([.object(["role": .string("wizard"), "content": .string("x")])]),
                tools: [])
        })

        let line = lines.first ?? ""
        XCTAssertTrue(line.contains("\"ok\":false"), line)
        XCTAssertTrue(line.contains("\"face\":\"responses\""), line)
    }

    // MARK: - Responses wire parity

    /// A freeform tool leg is folded exactly as the wire parser folds it: the call
    /// becomes a function call whose arguments are `{"input": …}`, and its output
    /// becomes a tool message.
    func testResponsesAdapterFoldsFreeformToolLeg() throws {
        let conversation = try ResponsesIngressAdapter().adapt(
            input: .array([
                .object([
                    "type": .string("custom_tool_call"),
                    "call_id": .string("c1"),
                    "name": .string("apply_patch"),
                    "input": .string("*** Begin Patch"),
                ]),
                .object([
                    "type": .string("custom_tool_call_output"),
                    "call_id": .string("c1"),
                    "output": .string("Done"),
                ]),
            ]))

        XCTAssertEqual(conversation.messages.count, 2)
        XCTAssertEqual(conversation.messages[0].role, .assistant)
        XCTAssertEqual(conversation.messages[0].toolCalls?.first?.name, "apply_patch")
        XCTAssertEqual(
            conversation.messages[0].toolCalls?.first?.argumentsJSON,
            "{\"input\":\"*** Begin Patch\"}")
        XCTAssertEqual(conversation.messages[1].role, .tool)
        XCTAssertEqual(conversation.messages[1].content, [.text("Done")])
        XCTAssertEqual(conversation.messages[1].toolCallID, "c1")
    }

    /// The Responses wire has always read a message without `role` as user input.
    func testResponsesMessageWithoutRoleIsUser() throws {
        let conversation = try ResponsesIngressAdapter().adapt(
            input: .array([.object(["content": .string("hello")])]))
        XCTAssertEqual(conversation.messages.first?.role, .user)
        XCTAssertEqual(conversation.messages.first?.content, [.text("hello")])
    }

    /// A repeated call id is a malformed request on the wire, not a second element.
    func testResponsesAdapterRejectsDuplicateCall() {
        let item = JSONValue.object([
            "type": .string("function_call"),
            "call_id": .string("call_a"),
            "name": .string("read_file"),
            "arguments": .string("{}"),
        ])
        XCTAssertThrowsError(
            try ResponsesIngressAdapter().adapt(input: .array([item, item])))
    }

    /// An output item with no `output` key keeps its slot as empty output;
    /// failing the whole turn would drop a tool leg the client already ran.
    func testResponsesAdapterReadsMissingToolOutputAsEmpty() throws {
        let conversation = try ResponsesIngressAdapter().adapt(
            input: .array([
                .object([
                    "type": .string("function_call"),
                    "call_id": .string("call_a"),
                    "name": .string("read_file"),
                    "arguments": .string("{}"),
                ]),
                .object([
                    "type": .string("function_call_output"),
                    "call_id": .string("call_a"),
                ]),
            ]))

        XCTAssertEqual(conversation.messages.count, 2)
        XCTAssertEqual(conversation.messages[1].role, .tool)
        XCTAssertEqual(conversation.messages[1].content, [.text("")])
        XCTAssertEqual(conversation.messages[1].toolCallID, "call_a")
    }

    /// Structured MCP results arrive as content parts, not a string; the parts'
    /// text joins into one tool message so the leg stays readable downstream.
    func testResponsesAdapterReadsContentPartsOutput() throws {
        let conversation = try ResponsesIngressAdapter().adapt(
            input: .array([
                .object([
                    "type": .string("function_call"),
                    "call_id": .string("call_a"),
                    "name": .string("simigo_is_search"),
                    "arguments": .string("{}"),
                ]),
                .object([
                    "type": .string("function_call_output"),
                    "call_id": .string("call_a"),
                    "output": .array([
                        .object([
                            "type": .string("input_text"),
                            "text": .string("Wall time: 0.02 seconds\nOutput:"),
                        ]),
                        .object([
                            "type": .string("input_text"),
                            "text": .string("{\"items\":[]}"),
                        ]),
                    ]),
                ]),
            ]))

        XCTAssertEqual(conversation.messages.count, 2)
        XCTAssertEqual(conversation.messages[1].role, .tool)
        XCTAssertEqual(
            conversation.messages[1].content,
            [.text("Wall time: 0.02 seconds\nOutput:{\"items\":[]}")])
        XCTAssertEqual(conversation.messages[1].toolCallID, "call_a")
    }

    /// The rendered wire form is the chat-form array the parser used to build by
    /// hand: string content, empty content for tool-call turns, tool id preserved.
    func testResponsesRenderMatchesWireShape() throws {
        let conversation = try Self.responsesConversation()
        let rendered = conversation.renderResponsesChatMessages()

        XCTAssertEqual(rendered, [
            .object(["role": .string("system"), "content": .string("你是仓库助理。")]),
            .object(["role": .string("user"), "content": .string("读 build 目录")]),
            .object([
                "role": .string("assistant"),
                "content": .string(""),
                "tool_calls": .array([.object([
                    "id": .string("call_a"),
                    "type": .string("function"),
                    "function": .object([
                        "name": .string("read_file"),
                        "arguments": .string("{\"path\":\"build\"}"),
                    ]),
                ])]),
            ]),
            .object([
                "role": .string("tool"),
                "tool_call_id": .string("call_a"),
                "content": .string("3 files"),
            ]),
            .object(["role": .string("user"), "content": .string("总结一下")]),
        ])
    }

    // MARK: - Anthropic adapter

    /// One Anthropic turn: the tool result rides inside a user message, but IR
    /// keeps it as its own tool message so all three wires share one shape.
    func testAnthropicAdapterFoldsToolUseAndResult() throws {
        let conversation = try AnthropicMessagesIngressAdapter().adapt(
            system: .string("你是仓库助理。"),
            messages: [
                .object([
                    "role": .string("user"),
                    "content": .array([
                        .object(["type": .string("text"), "text": .string("读 build 目录")]),
                    ]),
                ]),
                .object([
                    "role": .string("assistant"),
                    "content": .array([
                        .object([
                            "type": .string("tool_use"),
                            "id": .string("toolu_1"),
                            "name": .string("read_file"),
                            "input": .object(["path": .string("build")]),
                        ]),
                    ]),
                ]),
                .object([
                    "role": .string("user"),
                    "content": .array([
                        .object([
                            "type": .string("tool_result"),
                            "tool_use_id": .string("toolu_1"),
                            "content": .string("3 files"),
                        ]),
                    ]),
                ]),
                .object([
                    "role": .string("assistant"),
                    "content": .string("完成"),
                ]),
            ],
            tools: [.object([
                "name": .string("read_file"),
                "description": .string("读一个文件"),
                "input_schema": .object(["type": .string("object")]),
            ])])

        XCTAssertEqual(conversation.messages.map(\.role), [
            .system, .user, .assistant, .tool, .assistant,
        ])
        XCTAssertEqual(conversation.messages[2].toolCalls?.first?.callID, "toolu_1")
        XCTAssertEqual(
            conversation.messages[2].toolCalls?.first?.argumentsJSON, "{\"path\":\"build\"}")
        XCTAssertEqual(conversation.messages[3].toolCallID, "toolu_1")
        XCTAssertEqual(conversation.messages[3].content, [.text("3 files")])
        XCTAssertEqual(conversation.tools.first?.name, "read_file")
        XCTAssertEqual(conversation.tools.first?.parametersJSON, "{\"type\":\"object\"}")
    }

    /// An image-only message has no text surface; it keeps its slot as opaque
    /// rather than shifting every later element index.
    func testAnthropicAdapterKeepsImageOnlyMessageAsOpaque() throws {
        let conversation = try AnthropicMessagesIngressAdapter().adapt(
            system: nil,
            messages: [.object([
                "role": .string("user"),
                "content": .array([
                    .object([
                        "type": .string("image"),
                        "source": .object(["type": .string("base64")]),
                    ]),
                ]),
            ])])
        XCTAssertEqual(conversation.messages.map(\.role), [.opaque])
    }
}
