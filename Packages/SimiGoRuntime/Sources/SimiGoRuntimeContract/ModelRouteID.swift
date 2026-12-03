import Foundation

/// 模型 id 的路由判据（owner 2026-12-02）。全仓只此一份：app 侧的协议解析、
/// 设置面板、引擎选择，和包内的 IS 路由归属都读它。
///
/// 云端就用大模型名本身（`deepseek-v4.1-flash-1017`），本地模型是 HuggingFace
/// 的 `org/name` 形、中间必带 `/`（`mlx-community/Qwen3-Coder-30B-A3B-4bit`，
/// 由缓存目录 `models--<org>--<repo>` 按 `--` 拆开后用 `/` 连回来）。所以判路由
/// 看有没有 `/` 就够，既不需要 `cloud:` 前缀，也不需要查目录。
///
/// 为什么去掉前缀：`cloud:` 里的冒号会让 codex 的 OTEL 拒收整个 tag——实测
/// `metrics histogram [codex.turn.token_usage] failed: tag value contains
/// invalid characters: cloud:deepseek-v4.1-flash-1017`，token 用量、轮数、hook
/// 耗时等指标全部丢弃，而 owner 要的正是「只算节省多少 token」。冒号在 URL 路径
/// 里还得转义成 `%3A`，去掉后这个隐患一并消失。
///
/// 旧 id 带 `cloud:` 的照收：`normalize` 剥掉前缀再查目录并留痕，老配置不因一次
/// 改名就整轮打回。IS 侧历史不受影响——5 条复用契约要求的 model 摘要与任何现有
/// 云端 id 都不匹配（2026-12-02 全表比对），改名不作废既有可复用成果；
/// `chat_messages.model` / `turn_digests.model` 里的旧值只追加不改写。
public enum ModelRouteID {
    /// 信息空间宿主的伪模型 id：它不是模型，不能推理，也不属于任何一侧。
    public static let informationSpace = "simigo-information-space"
    /// 本机的「当前模型」代称（owner 2026-12-03）。硬件的限制是同一时刻只有
    /// 一个本地引擎在服务，所以 Agent 配置里不需要出现许多本地 org/name：
    /// 写这一个名字，SimiGo 把它解析成此刻在服务的那个模型。换模型是设置面板
    /// 的事，不是每个客户端配置的事。
    public static let localAlias = "local"
    /// 已废弃的云端前缀。只用于把老 id 收敛到新判据，不再对外发布。
    public static let legacyCloudPrefix = "cloud:"

    public static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(legacyCloudPrefix) else { return trimmed }
        return String(trimmed.dropFirst(legacyCloudPrefix.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func isCloud(_ id: String) -> Bool {
        let normalized = normalize(id)
        return !normalized.isEmpty
            && normalized != informationSpace
            && normalized != localAlias
            && !normalized.contains("/")
    }
}
