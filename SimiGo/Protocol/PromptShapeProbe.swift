import Foundation
import SimiGoRuntimeContract
import Synchronization

/// Prompt 形状探针（owner 2026-12-03，对应云端建议的「实验 A」）。
///
/// 记的是**这次请求送进模型的形状**，不是内容：每条输入项的类型、角色、
/// 字符数、sha 前 8 位，加上元素折叠窗口与元素摘要的增减。一条请求一行
/// JSONL，落在 `<managed>/logs/prompt_shape.jsonl`。
///
/// 要回答的问题只有一个：多轮工具调用结束时，客户端数组会不会塌成
/// 「原始问题 + 最终答复」——`prev_missing`（上一请求里有、本请求没有的
/// 元素数）就是这次突变的实测读数。假设不写死，读数说话。
///
/// 只记形状不记内容：工具读数可能含密钥，形状足够回答形状问题。
///
/// 记录点是「本请求确实走到了摘要折叠」的渲染路径（元素路径与无可锚历史
/// 路径各一处）。关闭摘要折叠时它一行都不写——那时没有摘要生命周期可测，
/// 记下来的形状也解释不了任何替换。
enum PromptShapeProbe {
    struct Item: Codable {
        let index: Int
        /// message / tool_call / tool_result / function_call / …_output / other
        let kind: String
        let role: String?
        /// 工具名。一次调用「查了什么」首先就是这个；结果一侧它随结果一起来。
        let name: String?
        /// 只有 tool_call：参数前 120 字（文件路径、命令），这是依赖边的可读一半。
        let argsHead: String?
        let argsSha: String?
        let chars: Int
        let sha: String
        let callID: String?
    }

    struct Record: Codable {
        let ts: String
        let session: String
        /// 这次请求所选模型。上下文窗口是模型的事实，不是我们设的门：
        /// 读数按模型折算（owner 2026-12-03），不在代码里写死 128K/256K。
        let model: String?
        /// 所选模型的上下文窗口（token）。云端按声明 1M，本地未声明为 nil。
        let windowTokens: Int?
        let messages: Int
        let roles: [String: Int]
        let items: [Item]
        let chars: Int
        let liveElements: Int
        let knownElements: Int
        let dropped: Int
        let replaced: Int
        let windowStart: Int?
        let windowEnd: Int?
        /// 上一请求里有、本请求没有的元素数（元素键口径）。第一个请求为 nil。
        let prevMissing: Int?
        let prevLive: Int?
        /// 首个 user 问句的指纹（sha8）。它变了就是另一段对话
        /// （owner 2026-12-03）——那一次 `reset` 为真，易失记录整表作废。
        let firstUser: String
        let reset: Bool
    }

    /// 一项的类型判定按 wire 上真有的字段来，不按角色猜：`function_call_output`
    /// 与普通 assistant 消息在客户端数组里长得不一样，但都可能很大。
    ///
    /// 工具那两项是**依赖证据**（owner 2026-12-03）：`tool_call` 记名字、参数
    /// 前 120 字与参数 sha，`tool_result` 记 call_id 与结果 sha 和字数。于是
    /// 「哪个调用、查了什么、回了多大」在形状里就闭合了，而结果正文一个字都
    /// 不落盘——正文才是可能带密钥的那一半。
    static func items(in messages: [Any]) -> [Item] {
        var out: [Item] = []
        for (index, raw) in messages.enumerated() {
            let object = raw as? [String: Any]
            let type = object?["type"] as? String
            let role = object?["role"] as? String
            if let calls = object?["tool_calls"] as? [[String: Any]], !calls.isEmpty {
                for call in calls {
                    let function = call["function"] as? [String: Any]
                    let arguments = function?["arguments"] as? String ?? ""
                    out.append(Item(
                        index: index,
                        kind: "tool_call",
                        role: role,
                        name: function?["name"] as? String,
                        argsHead: String(
                            arguments.prefix(120)
                        ).replacingOccurrences(of: "\n", with: "⏎"),
                        argsSha: String(
                            TurnDigestText.sourceSHA256(arguments).prefix(8)),
                        chars: arguments.count,
                        sha: String(TurnDigestText.sourceSHA256(arguments).prefix(8)),
                        callID: call["id"] as? String))
                }
                continue
            }
            let kind: String
            if let type, type != "message" {
                kind = type
            } else if type == "message" || role != nil {
                kind = role == "tool" ? "tool_result" : "message"
            } else {
                kind = "other"
            }
            let text = (object?["content"] as? String)
                ?? ((object?["output"] as? String))
                ?? ((object?["arguments"] as? String))
                ?? ""
            // chat wire 用 `tool_call_id`，Responses wire 用 `call_id`；两个都认，
            // 否则依赖边在 chat 这条线上根本连不起来（qoder/zcode 走这条）。
            let callID = (object?["call_id"] as? String)
                ?? (object?["tool_call_id"] as? String)
                ?? (object?["id"] as? String)
            out.append(Item(
                index: index,
                kind: kind,
                role: role,
                name: object?["name"] as? String,
                argsHead: nil,
                argsSha: nil,
                chars: text.count,
                sha: String(TurnDigestText.sourceSHA256(text).prefix(8)),
                callID: callID))
        }
        return out
    }

    /// 追加一行。默认开：这是研究证据，不是调试开关；文件大小有上限，翻转即换代。
    static func record(
        session: String,
        model: String? = nil,
        messages: [Any],
        roles: [String: Int],
        liveKeys: Set<String>,
        known: Int,
        dropped: Int,
        replaced: Int,
        window: (start: Int, end: Int)?,
        firstUser: String,
        previousKeys: Set<String>?,
        reset: Bool,
        windowTokens: Int? = nil
    ) {
        let recordedItems = items(in: messages)
        let record = Record(
            ts: ISO8601DateFormatter().string(from: Date()),
            session: session,
            model: model,
            windowTokens: windowTokens,
            messages: messages.count,
            roles: roles,
            items: recordedItems,
            chars: recordedItems.reduce(0) { $0 + $1.chars },
            liveElements: liveKeys.count,
            knownElements: known,
            dropped: dropped,
            replaced: replaced,
            windowStart: window?.start,
            windowEnd: window?.end,
            prevMissing: previousKeys.map { $0.subtracting(liveKeys).count },
            prevLive: previousKeys?.count,
            firstUser: String(firstUser.prefix(8)),
            reset: reset)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(record) else { return }
        append(line: data + Data([0x0A]))
    }

    private static let maxBytes = 8 * 1024 * 1024

    private static func append(line: Data) {
        let dir = ManagedPaths.logs
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("prompt_shape.jsonl")
        // 上限 8 MB 就换代：这是一份读数，不是一个数据库。翻掉的旧文件留一个
        // `.1`，够人回看上一代，再多就该由人决定删不删。
        if let size = try? FileManager.default
            .attributesOfItem(atPath: url.path)[.size] as? Int,
            size > maxBytes {
            let old = dir.appendingPathComponent("prompt_shape.jsonl.1")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: url, to: old)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: url, options: .atomic)
        }
    }
}
