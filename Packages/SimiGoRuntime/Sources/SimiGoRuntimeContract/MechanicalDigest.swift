import Foundation

/// 工具腿的机械摘要（v2）：分段、分类、选段、带引用坐标渲染。
///
/// 目标不是「用更少的字表达同样的意思」，而是「用更少的字保住同样的决定」。
/// 一条工具腿能承载的事实是封闭的五类：状态、错误、规模、位置、结论。
/// 闭集可以枚举，所以这里不需要通用文本压缩器，也不需要任何模型调用。
///
/// 三条不变式由测试守着：
/// 1. 纯函数——同一输入恒得同一输出（排序不依赖哈希遍历序）；
/// 2. 幂等——对摘要再摘要得自身；
/// 3. 引用可对账——每行坐标都落在原文行号内，且正文是原文该行的片段。
///
/// 认不出的形状退回「头 900 / 尾 240」：那是兜底，不是默认。
public enum MechanicalDigest {
    public static let version = 2
    static let totalBudget = 1200
    static let lineCap = 160
    static let minLines = 12
    static let headChars = 900
    static let tailChars = 240

    enum Kind: String {
        case conclusion = "结论"
        case evidence = "证据"
        case citation = "引用"
        case process = "过程"
        case noise = "噪音"
    }

    struct Run {
        var template: String
        var sample: String
        var firstLine: Int
        var lastLine: Int
        var count: Int
        var kind: Kind
        var merged = false
    }

    // MARK: - 入口

    public static func toolDigest(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // 幂等：已经是摘要就原样返回，不再折第二遍。
        guard !trimmed.hasPrefix("[leg ") else { return trimmed }

        let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let fallback = headTailDigest(trimmed)
        // 短腿恒等：省下的字节抵不过一次改写。
        guard lines.count >= minLines, trimmed.count > fallback.count else {
            return trimmed.count > fallback.count ? fallback : trimmed
        }

        var runs: [Run] = []
        var index = 0
        while index < lines.count {
            let shape = template(lines[index])
            var end = index
            while end + 1 < lines.count, template(lines[end + 1]) == shape { end += 1 }
            runs.append(Run(template: shape, sample: lines[index],
                            firstLine: index + 1, lastLine: end + 1,
                            count: end - index + 1, kind: classify(lines[index])))
            index = end + 1
        }
        // 非连续的同模板合并进第一次出现的位置：后出现的只计数，不再占行。
        var firstByTemplate: [String: Int] = [:]
        for i in runs.indices {
            if let first = firstByTemplate[runs[i].template] {
                runs[first].count += runs[i].count
                runs[i].merged = true
            } else {
                firstByTemplate[runs[i].template] = i
            }
        }

        let meaningful = runs.indices.filter { !runs[$0].merged && runs[$0].kind != .noise }
        // 允许为空：只有进度输出的腿，不该占掉前缀里的一千字。
        guard !meaningful.isEmpty else {
            return "[leg v\(version) lines=\(lines.count) bytes=\(trimmed.utf8.count)] 无结论（仅进度输出）"
        }
        // 分段抽取只对「日志形状」成立：重复、括号前缀、行首 path:line 是三条
        // 可测的形状证据。散文（文档、ADR、说明）没有这三样，走头尾兜底——
        // 把一篇文档压成几行「完成/通过」是误导，不是压缩。
        guard logShaped(runs: runs, lines: lines) else { return fallback }

        var picked = Set<Int>()
        func take(_ kind: Kind, _ limit: Int) {
            var taken = 0
            for i in runs.indices where !runs[i].merged && runs[i].kind == kind {
                if taken == limit { break }
                picked.insert(i)
                taken += 1
            }
        }
        take(.conclusion, 3)
        take(.evidence, 6)
        take(.citation, 3)
        // 这条腿干的是什么：先给一行上下文。
        if let first = meaningful.first { picked.insert(first) }
        // 纯重复输出（目录列表、构建流水）没有结论也没有证据：
        // 取出现次数最多的几类行，替模型说清「这条腿吐了什么」。
        if picked.count < 3 {
            let byCount = meaningful.sorted { lhs, rhs in
                if runs[lhs].count != runs[rhs].count { return runs[lhs].count > runs[rhs].count }
                return lhs < rhs
            }
            for i in byCount.prefix(4) where picked.count < 6 { picked.insert(i) }
        }

        var order = picked.sorted()
        func dropOne() -> Bool {
            if let i = order.last(where: { runs[$0].kind == .citation }) {
                order.removeAll { $0 == i }
                return true
            }
            let processes = order.filter { runs[$0].kind == .process }
            if processes.count > 1, let i = processes.last {
                order.removeAll { $0 == i }
                return true
            }
            let evidence = order.filter { runs[$0].kind == .evidence }
            if evidence.count > 3, let i = evidence.last {
                order.removeAll { $0 == i }
                return true
            }
            if order.count > 1 {
                order.removeLast()
                return true
            }
            return false
        }

        var rendered = render(order: order, runs: runs,
                              lineCount: lines.count, bytes: trimmed.utf8.count)
        while rendered.count > totalBudget, dropOne() {
            rendered = render(order: order, runs: runs,
                              lineCount: lines.count, bytes: trimmed.utf8.count)
        }
        if rendered.count > totalBudget {
            rendered = String(rendered.prefix(totalBudget)) + "…"
        }
        // 折不动就不折。
        return rendered.count < trimmed.count ? rendered : trimmed
    }

    // MARK: - 渲染

    static func render(order: [Int], runs: [Run], lineCount: Int, bytes: Int) -> String {
        var out = "[leg v\(version) lines=\(lineCount) bytes=\(bytes)]"
        for i in order {
            let run = runs[i]
            let span = run.lastLine > run.firstLine
                ? "L\(run.firstLine)-\(run.lastLine)" : "L\(run.firstLine)"
            let body = cap(run.sample.trimmingCharacters(in: .whitespaces))
            let suffix = run.count > 1 ? " ×\(run.count)" : ""
            out += "\n[\(run.kind.rawValue) \(span)] \(body)\(suffix)"
        }
        return out
    }

    /// 行内超长按词边界裁，不切在标识符中间。
    static func cap(_ text: String) -> String {
        guard text.count > lineCap else { return text }
        let cut = text.index(text.startIndex, offsetBy: lineCap)
        let head = text[..<cut]
        if let space = head.lastIndex(of: " "),
           head.distance(from: head.startIndex, to: space) > lineCap / 2 {
            return String(head[..<space]) + " …"
        }
        return String(head) + "…"
    }

    static func headTailDigest(_ text: String) -> String {
        guard text.count > headChars + tailChars + 120 else { return text }
        return "[leg 原文 \(text.count) 字，头 \(headChars) 尾 \(tailChars)]\n"
            + String(text.prefix(headChars)) + "\n…\n" + String(text.suffix(tailChars))
    }

    // MARK: - 分类

    static func logShaped(runs: [Run], lines: [String]) -> Bool {
        let active = runs.filter { !$0.merged }
        // 用连续跨度而不是累计次数：合并只让 count 变大，跨过 6 不代表有重复。
        if (active.map { $0.lastLine - $0.firstLine + 1 }.max() ?? 0) >= 6 { return true }
        let brackets = lines.filter {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("[")
        }.count
        if brackets >= 5 { return true }
        return lines.contains(where: strictFileLine)
    }

    /// 行首就是 `path:line`（路径里不含空格）。日志每条错误都长这样；
    /// 散文里提到 `Foo.swift:41` 时前面还有句子，不会命中。
    static func strictFileLine(_ line: String) -> Bool {
        let s = line.trimmingCharacters(in: .whitespaces)
        guard !s.hasPrefix("[") else { return false }
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        var index = parts.count - 1
        var numeric = 0
        while index > 0, !parts[index].isEmpty, parts[index].allSatisfy({ $0.isNumber }) {
            numeric += 1
            if numeric == 2 { break }
            index -= 1
        }
        guard numeric > 0, index > 0 else { return false }
        let head = parts[0..<index].joined(separator: ":")
        guard head.contains("/") || head.contains(".") else { return false }
        guard head.contains(where: { $0.isLetter }) else { return false }
        return !head.contains(" ")
    }

    static func template(_ line: String) -> String {
        var out = ""
        out.reserveCapacity(line.count)
        var lastWasSpace = false
        var inDigits = false
        for ch in line {
            if ch.isNumber {
                if !inDigits { out.append("#") }
                inDigits = true
                lastWasSpace = false
                continue
            }
            inDigits = false
            if ch == " " || ch == "\t" {
                if !lastWasSpace { out.append(" ") }
                lastWasSpace = true
                continue
            }
            lastWasSpace = false
            out.append(ch)
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    static func classify(_ line: String) -> Kind {
        let s = line.trimmingCharacters(in: .whitespaces)
        if s.isEmpty || s.count < 3 { return .noise }
        if isNoise(s) { return .noise }
        if isStrongConclusion(s) { return .conclusion }
        if isEvidence(s) { return .evidence }
        if isWeakConclusion(s) { return .conclusion }
        if isCitation(s) { return .citation }
        return .process
    }

    static func isNoise(_ s: String) -> Bool {
        let markers = ["Downloading", "Resolving", "Fetching", "Installing",
                       "npm WARN", "Compiling ", "Building for ", "▸", "⠋", "⠙", "⠹"]
        if markers.contains(where: s.contains) { return true }
        if s.hasSuffix("%"), s.contains(where: { $0.isNumber }) { return true }
        if s.allSatisfy({ $0 == "-" || $0 == "=" || $0 == "." || $0 == " " }) { return true }
        return false
    }

    static func isStrongConclusion(_ s: String) -> Bool {
        let markers = ["BUILD SUCCEEDED", "BUILD FAILED", "Test Suite",
                       "passed", "failed", " tests", "成功", "失败", "完成", "通过", "总计", "合计"]
        return markers.contains(where: s.contains)
    }

    static func isWeakConclusion(_ s: String) -> Bool {
        let markers = ["PASS", "OK", "Done", "ERROR", "exit code", "exit status"]
        return markers.contains(where: s.contains)
    }

    static func isEvidence(_ s: String) -> Bool {
        if fileLine(s) { return true }
        let markers = ["Traceback", "AssertionError", "Exception", "panic:",
                       "fatal error", "error:", "Error:", "error TS", "❌", "✗"]
        return markers.contains(where: s.contains)
    }

    /// 尾部形如 `:123` 或 `:123:45`，且冒号前有路径形状（含 `/` 或 `.` 与字母）。
    /// 时间戳 `05:07:16` 没有路径形状，被挡掉。
    static func fileLine(_ s: String) -> Bool {
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        var numeric = 0
        var index = parts.count - 1
        while index > 0, !parts[index].isEmpty, parts[index].allSatisfy({ $0.isNumber }) {
            numeric += 1
            if numeric == 2 { break }
            index -= 1
        }
        guard numeric > 0, index > 0 else { return false }
        let head = parts[0..<index].joined(separator: ":")
        guard head.contains("/") || head.contains(".") else { return false }
        return head.contains { $0.isLetter }
    }

    static func isCitation(_ s: String) -> Bool {
        if s.hasPrefix("/") || s.hasPrefix("~/") { return true }
        if s.contains("http://") || s.contains("https://") { return true }
        if s.contains("note_id") || s.contains("sha256") { return true }
        if s.range(of: "[0-9A-Fa-f]{40,}", options: .regularExpression) != nil { return true }
        return false
    }
}
