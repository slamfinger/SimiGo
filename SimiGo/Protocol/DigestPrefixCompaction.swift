import Foundation

/// Form ② compactor producer — DECOUPLED from the rendering policy
/// (`HTTPServer.digestSubstitutedMessages`) and from the engine/KV handling.
/// Pure function: settled digests in, one bounded brief string out. Swap the
/// producer here for a model-synthesized judgment brief (quality upgrade)
/// without touching the rendering gate, the ledger, or KV handling.
/// ADR_TOKEN_PREFIX_REUSE_20261122 · model-agnostic · research arm.
enum DigestPrefixCompaction {
    enum TriggerPolicy: String, CaseIterable {
        case legacy
        case turnFirst = "turn-first"
        case charFloor3 = "char-floor-3"
    }

    /// TRIGGER policy (owner 2026-11-22): the brief is the cold-rebuild point,
    /// so compact at checkpoints — NOT every turn. Pure function of the raw
    /// turn sizes + thresholds => deterministic and cross-process reproducible
    /// (no mutable boundary state). Walks the eligible turns placing a
    /// checkpoint whenever accumulated raw chars reach `triggerChars` OR turns
    /// reach `triggerTurns` (first to hit); returns the LAST checkpoint index B
    /// (0 = none yet). Between checkpoints B is fixed and the raw tail appends
    /// => the engine message-prefix gate passes (append-only reuse); at a
    /// checkpoint B jumps and the bounded brief prefix cold-rebuilds once,
    /// amortized over the interval. The checkpoint size is the turn/token
    /// choice derived from the h100 minimum cold-fill rate (~1100 tok/s clean,
    /// turn1 2303tok/2.1s) so the inter-checkpoint prefix's predicted cold
    /// prefill stays under a deadline; failure/coverage gap stays fail-open.
    /// A threshold <= 0 disables that trigger; both <= 0 => never compact.
    /// `legacy` keeps first-to-hit behavior; opt-in policies can disable the
    /// char trigger or require a three-turn floor before it may fire.
    static func boundary(
        rawTurnChars: [Int], triggerChars: Int, triggerTurns: Int,
        policy: TriggerPolicy = .legacy
    ) -> Int {
        guard triggerChars > 0 || triggerTurns > 0 else { return 0 }
        var last = 0, chars = 0, turns = 0
        for (i, size) in rawTurnChars.enumerated() {
            chars += size
            turns += 1
            let charTrigger: Bool
            switch policy {
            case .legacy:
                charTrigger = triggerChars > 0 && chars >= triggerChars
            case .turnFirst:
                charTrigger = false
            case .charFloor3:
                charTrigger = triggerChars > 0 && chars >= triggerChars && turns >= 3
            }
            if charTrigger || (triggerTurns > 0 && turns >= triggerTurns) {
                last = i + 1
                chars = 0
                turns = 0
            }
        }
        return last
    }

    /// ponytail: deterministic extractive compactor — join old digests, hard-cap
    /// to a char budget. Bounds the prefix regardless of depth.
    ///
    /// KEY-ANCHORED (owner 2026-11-23): the old prefix-only truncation kept the
    /// first ~budget chars (≈t1–t5) and DROPPED every later digest entirely, so
    /// late-turn precise keys vanished from the rendered prefix (perf-full normal
    /// needle 7/29 ≪ 27/29 bar; the IS block channel is a line-granularity lexical
    /// echo carrying only 4/29 keys, and the model filled gaps with standard
    /// defaults). The digest chain itself carries 24/29 keys verbatim. Fix: when
    /// truncation would drop digests, first preserve the verbatim fact tokens
    /// (codes / grades / numbers+unit) from ALL digests as a key anchor, then fill
    /// the remaining budget with the narrative prefix. Precise facts ride the
    /// anchor (never truncated); only narrative prose is lossy. This restores the
    /// digest chain's own key-retention floor instead of the prefix-drop floor.
    /// A model-synthesized judgment brief remains the quality upgrade arm.
    static func brief(
        _ digests: [(turnIndex: Int, digest: String)], budgetChars: Int
    ) -> String {
        brief(digests.map { (turnIndex: $0.turnIndex, digest: $0.digest, group: nil) },
              budgetChars: budgetChars)
    }

    /// 初筛 brief 的生产口。
    ///
    /// 分组（owner 2026-12-03）：**不能每个 digest 行都建一条**。时间上连续、
    /// 且中筛落点相同（`group` 相同）的轮次合成一个子项 `t3–t9: …`；`group`
    /// 为 nil 的轮次各自成一项。整份 brief 仍是"要不要往下查"的索引，细节在
    /// digest（中筛）与 IS 原文（细筛）里，所以预算是均分的硬上限，不是摘要长度。
    ///
    /// 没有任何分组信息时（turn_semantics 还没写），逐字退回旧形状：一次
    /// 全部拼接 + 全局事实锚 + 叙事前缀。这保证"语义层未就绪"的会话渲染结果
    /// 与历史逐字节一致，前缀不因这次改动而重算。
    static func brief(
        _ digests: [(turnIndex: Int, digest: String, group: String?)], budgetChars: Int
    ) -> String {
        guard digests.contains(where: { $0.group != nil }) else {
            return legacyBrief(digests.map { (turnIndex: $0.turnIndex, digest: $0.digest) },
                               budgetChars: budgetChars)
        }
        guard budgetChars > 0 else {
            // 预算 <=0 在旧实现里就是"不封顶"，分组路径保持同一含义。
            return digests.map { "t\($0.turnIndex): \($0.digest)" }.joined(separator: "\n")
        }
        let items = subitems(digests)
        guard !items.isEmpty else { return "" }
        let anchor = factAnchor(digests.map(\.digest))
        let anchorLine = anchor.isEmpty ? "" : "事实锚点（逐字保留）：\(anchor)\n"
        let boundedAnchor = anchorLine.count > budgetChars / 2
            ? String(anchorLine.prefix(budgetChars / 2)) : anchorLine
        let perItem = max(60, (budgetChars - boundedAnchor.count) / items.count - 12)
        let body = items.map { item -> String in
            let head = item.first == item.last
                ? "t\(item.first): " : "t\(item.first)–t\(item.last): "
            return head + squeeze(item.digests.joined(separator: " "), budget: perItem)
        }.joined(separator: "\n")
        return boundedAnchor + body
    }

    private static func subitems(
        _ digests: [(turnIndex: Int, digest: String, group: String?)]
    ) -> [(first: Int, last: Int, digests: [String])] {
        var items: [(key: String?, first: Int, last: Int, digests: [String])] = []
        for entry in digests {
            if let key = entry.group, let index = items.indices.last,
               items[index].key == key {
                items[index].last = entry.turnIndex
                items[index].digests.append(entry.digest)
            } else {
                items.append((entry.group, entry.turnIndex, entry.turnIndex, [entry.digest]))
            }
        }
        return items.map { (first: $0.first, last: $0.last, digests: $0.digests) }
    }

    /// 子项内的确定性裁剪：放不下就截断并标记。精确事实已由事实锚点兜住。
    private static func squeeze(_ text: String, budget: Int) -> String {
        guard text.count > budget else { return text }
        return String(text.prefix(max(0, budget - 1))) + "…"
    }

    /// 语义层未就绪时的旧形状：确定性、可复算，且与改动前逐字节一致。
    private static func legacyBrief(
        _ digests: [(turnIndex: Int, digest: String)], budgetChars: Int
    ) -> String {
        let joined = digests
            .map { "t\($0.turnIndex): \($0.digest)" }
            .joined(separator: "\n")
        guard joined.count > budgetChars, budgetChars > 0 else { return joined }
        let anchor = factAnchor(digests.map { $0.digest })
        let anchorLine = anchor.isEmpty ? "" : "事实锚点（逐字保留）：\(anchor)\n"
        // Facts ride the anchor first (never dropped for narrative), but the
        // anchor itself stays within budget so the prefix bound holds even in
        // the degenerate many-facts case.
        let boundedAnchor = anchorLine.count > budgetChars
            ? String(anchorLine.prefix(budgetChars)) : anchorLine
        let narrativeBudget = max(0, budgetChars - boundedAnchor.count)
        let narrative = narrativeBudget == 0
            ? "" : String(joined.prefix(narrativeBudget)) + "…"
        return boundedAnchor + narrative
    }

    static func briefPreservingSources(
        _ digests: [(turnIndex: Int, digest: String, group: String?)],
        sourceBlocks: [String], budgetChars: Int
    ) -> String? {
        guard !sourceBlocks.isEmpty, budgetChars > 0 else { return nil }
        let preserved = sourceBlocks.joined(separator: "\n")
        guard preserved.count <= budgetChars else { return nil }
        let remaining = budgetChars - preserved.count
        guard remaining > 0 else { return preserved }
        let narrativeDigests = digests.map { item -> (turnIndex: Int, digest: String, group: String?) in
            guard let source = sourceBlocks.first(where: { item.digest.hasSuffix($0) }) else {
                return item
            }
            var narrative = String(item.digest.dropLast(source.count))
            if narrative.hasSuffix("\n") { narrative.removeLast() }
            return (turnIndex: item.turnIndex, digest: narrative, group: item.group)
        }
        let narrative = remaining <= 2
            ? ""
            : brief(narrativeDigests, budgetChars: remaining - 2)
        return narrative.isEmpty ? preserved : preserved + "\n" + narrative
    }

    static func briefPreservingSources(
        _ digests: [(turnIndex: Int, digest: String)],
        sourceBlocks: [String], budgetChars: Int
    ) -> String? {
        briefPreservingSources(
            digests.map { (turnIndex: $0.turnIndex, digest: $0.digest, group: nil) },
            sourceBlocks: sourceBlocks, budgetChars: budgetChars)
    }

    /// Verbatim fact tokens from all digests, deduped, first-occurrence order.
    /// Semantic relations precede their components so a range, version or
    /// quantity is not split into misleading bare numbers.
    private static let factNumber = #"\d+(?:\.\d+)?"#
    private static let factVersion = #"\d+(?:\.\d+)*"#
    private static let factIdentifier = #"[A-Za-z0-9]+(?:-[A-Za-z0-9]+)+"#
    private static let factUnit = #"(?:m³/s|m³/h|kg/m³|km/h|m/s|kWh|MPa|kPa|kN|kW|MW|kVA|mA|kV|Hz|ms|min|km|cm|mm|µm|nm|kg|mL|m²|m³|km²|°C|℃|万元|亿元|公里|千米|厘米|毫米|分钟|小时|公斤|千克|吨|米|天|年|月|日|项|卷|次|个|台|座|处|人|元|度|%|‰|h|d|m|g|t|L|V)"#
    private static let factQuantity = factNumber + #"(?:\s*"# + factUnit + #")?"#
    private static let factPattern = try! NSRegularExpression(
        pattern: factIdentifier + #"\s*版本\s*"# + factVersion
            + "|" + #"版本\s*"# + factVersion
            + "|" + factQuantity + #"\s*(?:[–—~～]|至|到)\s*"# + factQuantity
            + "|" + #"[A-Za-z]+-[A-Za-z0-9][A-Za-z0-9-]*"#
            + "|" + #"[A-Za-z]+\d+[A-Za-z0-9-]*"#
            + "|" + factQuantity
            + "|" + factNumber)

    private static func factAnchor(_ texts: [String]) -> String {
        var seen = Set<String>()
        var facts: [String] = []
        for text in texts {
            let range = NSRange(text.startIndex..., in: text)
            for match in factPattern.matches(in: text, range: range) {
                guard let r = Range(match.range, in: text) else { continue }
                let token = String(text[r])
                if seen.insert(token).inserted { facts.append(token) }
            }
        }
        return facts.joined(separator: "、")
    }
}
