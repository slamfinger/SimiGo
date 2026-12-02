import Foundation
import SimiGoRuntimeContract
import Synchronization

/// Prompt 形状探针（owner 2026-12-03，对应云端建议的「实验 A」）。
///
/// 记的是**这次请求送进模型的形状**，不是内容：每条输入项的类型、角色、
/// 字符数、sha 前 8 位，加上元素折叠窗口与元素摘要的增减。一条请求一行，
/// 落在库里的 `prompt_shapes`（v61）——和账、摘要、结算同一处。
///
/// 原来是 JSONL + 一个 py 脚本去读（owner 2026-12-03 否掉）：那是把证据放在
/// 库外面，文件滚掉就没了，还要第二个工具才看得见。探针本来就该在
/// SimiGo 的写入路径里，读它一条 SQL 就够。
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

    /// 追加一行。默认开：这是研究证据，不是调试开关。
    ///
    /// 写不进去不阻断这一轮推理：探针是读数，不是判据。失败了 trace 里留一句，
    /// 但请求照发——证据缺失不能变成服务不可用。
    static func record(
        db: ESISDatabase,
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
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let itemsData = try? encoder.encode(recordedItems),
              let rolesData = try? encoder.encode(roles),
              let itemsJSON = String(data: itemsData, encoding: .utf8),
              let rolesJSON = String(data: rolesData, encoding: .utf8)
        else { return }
        do {
            try db.recordPromptShape(
                sessionID: session, model: model, windowTokens: windowTokens,
                messages: messages.count,
                chars: recordedItems.reduce(0) { $0 + $1.chars },
                liveElements: liveKeys.count, knownElements: known,
                dropped: dropped, replaced: replaced,
                prevMissing: previousKeys.map { $0.subtracting(liveKeys).count },
                prevLive: previousKeys?.count,
                reset: reset, firstUser: String(firstUser.prefix(8)),
                window: window,
                itemsJSON: itemsJSON, rolesJSON: rolesJSON)
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[PROMPT_SHAPE] record_failed=\(error)")
        }
    }
}
