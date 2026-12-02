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

        switch shape(lines) {
        case .diff:
            return shorter(diffDigest(lines, bytes: trimmed.utf8.count),
                           than: trimmed, fallback: fallback)
        case .search:
            return shorter(searchDigest(lines, bytes: trimmed.utf8.count),
                           than: trimmed, fallback: fallback)
        case .markdown:
            let digest = markdownDigest(lines, bytes: trimmed.utf8.count)
            return digest.isEmpty ? fallback
                : shorter(digest, than: trimmed, fallback: fallback)
        case .code:
            let digest = codeDigest(lines, bytes: trimmed.utf8.count)
            // 一段没有结构行的代码片段，给结构表等于给空表：退回头尾。
            return digest.isEmpty ? fallback
                : shorter(digest, than: trimmed, fallback: fallback)
        case .log, .prose: break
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
        return shorter(rendered, than: trimmed, fallback: fallback)
    }

    /// 三条专用抽取共用的收口：比原文短才用；否则退回头尾；头尾也不划算就原样。
    static func shorter(_ candidate: String, than text: String, fallback: String) -> String {
        if candidate.count < text.count { return candidate }
        return fallback.count < text.count ? fallback : text
    }

    enum Shape { case code, search, diff, markdown, log, prose }

    /// 形状判定只数可测的特征，不看内容像什么：
    /// diff 看 `@@` 与 `+++`；search 看行首 `path:line:`；code 看行号前缀；
    /// log 看重复/括号前缀/行首 path:line；其余按散文处理。
    static func shape(_ lines: [String]) -> Shape {
        let nonEmpty = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !nonEmpty.isEmpty else { return .prose }
        var hunks = 0, fileHeaders = 0, hits = 0, numbered = 0, headings = 0
        for line in nonEmpty {
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("@@") { hunks += 1 }
            if s.hasPrefix("+++ ") || s.hasPrefix("--- ") { fileHeaders += 1 }
            if searchHit(line) != nil { hits += 1 }
            if splitLineNumber(line) != nil { numbered += 1 }
            if isHeading(body(of: line)) { headings += 1 }
        }
        if hunks >= 3 || (hunks >= 1 && fileHeaders >= 2) { return .diff }
        if hits >= 5, hits * 10 >= nonEmpty.count * 3 { return .search }
        // 文档先于代码判定：带行号的 Markdown 也满足「编号行 ≥ 8」，
        // 但它的价值在目录，不在声明行。
        if headings >= 4 { return .markdown }
        // 行号带缺口也常见（读文件工具只给命中行编号），所以只要求数量，
        // 不要求比例；没有结构行时 codeDigest 会返回空、退回兜底。
        if numbered >= 8 { return .code }
        return .log
    }

    static func body(of line: String) -> String {
        if let (_, rest) = splitLineNumber(line) { return rest }
        return line
    }

    /// `#`/`##` 标题。`#include`、`#import` 与 `#!/` 不算。
    static func isHeading(_ body: String) -> Bool {
        let s = body.trimmingCharacters(in: .whitespaces)
        guard s.hasPrefix("#") else { return false }
        let hashes = s.prefix(while: { $0 == "#" }).count
        guard hashes <= 6 else { return false }
        guard s.count > hashes else { return false }
        let next = s[s.index(s.startIndex, offsetBy: hashes)]
        if next == "!" || s.dropFirst(hashes).hasPrefix("include")
            || s.dropFirst(hashes).hasPrefix("import") { return false }
        return next == " " || next == "#"
    }

    // MARK: - 渲染

    // MARK: 形状专用抽取

    /// 读文件：只留结构行（断言/类型/函数/标题），行号取原文里那个，不是数组序号。
    static func codeDigest(_ lines: [String], bytes: Int) -> String {
        var decls: [(Int, String)] = []
        var maxNumber = 0
        var numbered = 0
        for (i, raw) in lines.enumerated() {
            if let (n, body) = splitLineNumber(raw) {
                maxNumber = max(maxNumber, n)
                numbered += 1
                if isDeclaration(body) { decls.append((n, body)) }
            } else {
                guard !raw.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                if isDeclaration(raw) { decls.append((i + 1, raw)) }
            }
        }
        guard !decls.isEmpty else { return "" }
        var out = header(lineCount: lines.count, bytes: bytes)
        let span = numbered > 0 ? "行号 1-\(maxNumber)，" : ""
        out += "\n[规模] \(span)\(decls.count) 条结构行"
        // 结构行太少说明这是一段函数体/窗口切片：给两端定个位，
        // 否则摘要里只剩「这里没有声明」。
        if decls.count <= 2 {
            let filled = lines.indices.filter {
                !body(of: lines[$0]).trimmingCharacters(in: .whitespaces).isEmpty
            }
            for i in [filled.first, filled.last].compactMap({ $0 }) where i >= 0 {
                let text = body(of: lines[i]).trimmingCharacters(in: .whitespaces)
                // 纯标签（`</system-reminder>` 这类）不定位任何东西。
                guard !text.isEmpty, !(text.hasPrefix("<") && text.hasSuffix(">")) else { continue }
                let n = number(at: i, in: lines)
                // 已经在声明表里的行不再重复一次。
                guard !decls.contains(where: { $0.0 == n }) else { continue }
                out += "\n[边界 L\(n)] \(cap(text))"
            }
        }
        var shown = 0
        for (n, body) in decls {
            if shown >= 16 { break }
            if out.count > totalBudget - 200 { break }
            out += "\n[声明 L\(n)] \(cap(body.trimmingCharacters(in: .whitespaces)))"
            shown += 1
        }
        if decls.count > shown { out += "\n[规模] 另有 \(decls.count - shown) 条未列" }
        return out
    }

    /// 文档：目录 + 每节第一行实质内容。标题是作者写下的结构，不是猜的。
    static func markdownDigest(_ lines: [String], bytes: Int) -> String {
        let budget = 2600
        var out = header(lineCount: lines.count, bytes: bytes)
        var sections = 0
        var index = 0
        while index < lines.count {
            let b = body(of: lines[index])
            guard isHeading(b) else { index += 1; continue }
            sections += 1
            var line = "\n[标题 L\(number(at: index, in: lines))] "
                + cap(b.trimmingCharacters(in: .whitespaces))
            var j = index + 1
            while j < lines.count {
                let inner = body(of: lines[j])
                let s = inner.trimmingCharacters(in: .whitespaces)
                if !s.isEmpty, !isHeading(inner),
                   !s.allSatisfy({ $0 == "-" || $0 == "=" }) {
                    line += "\n  · " + cap(String(s.prefix(200)))
                    break
                }
                j += 1
            }
            if out.count + line.count > budget { break }
            out += line
            index += 1
        }
        guard sections >= 4 else { return "" }
        return out + "\n[规模] \(sections) 个标题"
    }

    /// 行号取原文那个；没有编号就用数组序号（= 读者能数的行）。
    static func number(at index: Int, in lines: [String]) -> Int {
        splitLineNumber(lines[index])?.0 ?? (index + 1)
    }

    /// 搜索命中：逐条保留原行（`path:line: 正文`），每文件最多两条，先给规模。
    static func searchDigest(_ lines: [String], bytes: Int) -> String {
        var hits: [(at: Int, path: String, line: Int, raw: String)] = []
        var order: [String] = []
        var counts: [String: Int] = [:]
        for (i, raw) in lines.enumerated() {
            guard let hit = searchHit(raw) else { continue }
            hits.append((i + 1, hit.path, hit.line, raw))
            if counts[hit.path] == nil { order.append(hit.path) }
            counts[hit.path, default: 0] += 1
        }
        var out = header(lineCount: lines.count, bytes: bytes)
        out += "\n[规模] \(hits.count) 处命中，\(order.count) 个文件"
        var perFile: [String: Int] = [:]
        var shown = 0
        for hit in hits {
            if perFile[hit.path, default: 0] >= 2 { continue }
            perFile[hit.path, default: 0] += 1
            if shown >= 10 || out.count > totalBudget - 200 { break }
            out += "\n[命中 L\(hit.at)] \(cap(hit.raw.trimmingCharacters(in: .whitespaces)))"
            shown += 1
        }
        return out
    }

    /// diff：规模（增删、hunk 数）＋文件标记＋每个 hunk 的头部，不贴正文。
    static func diffDigest(_ lines: [String], bytes: Int) -> String {
        var added = 0
        var removed = 0
        var hunks: [(Int, String)] = []
        var files: [(Int, String)] = []
        for (i, raw) in lines.enumerated() {
            let s = raw.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("@@") { hunks.append((i + 1, s)) }
            else if s.hasPrefix("+++ ") || s.hasPrefix("--- ") { files.append((i + 1, s)) }
            else if s.hasPrefix("+") { added += 1 }
            else if s.hasPrefix("-") { removed += 1 }
        }
        var out = header(lineCount: lines.count, bytes: bytes)
        out += "\n[规模] +\(added) -\(removed)，\(hunks.count) 个 hunk，\(files.count) 个文件标记"
        for (n, body) in files.prefix(2) {
            out += "\n[引用 L\(n)] \(cap(body))"
        }
        var shown = 0
        for (n, body) in hunks {
            if shown >= 8 { break }
            if out.count > totalBudget - 160 { break }
            out += "\n[范围 L\(n)] \(cap(body))"
            shown += 1
        }
        return out
    }

    static func header(lineCount: Int, bytes: Int) -> String {
        "[leg v\(version) lines=\(lineCount) bytes=\(bytes)]"
    }

    /// `path:line:正文`（grep -n / ripgrep）。路径必须像路径，行号必须是数字。
    static func searchHit(_ line: String) -> (path: String, line: Int)? {
        let parts = line.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let number = Int(parts[1]), number > 0 else { return nil }
        let path = String(parts[0])
        guard !path.isEmpty, path.contains("/") || path.contains(".") else { return nil }
        guard path.contains(where: { $0.isLetter }) else { return nil }
        return (path, number)
    }

    /// 行首 `123<tab>` / `123: ` / `123| ` 的行号前缀。时间戳 `12:30` 不会命中。
    static func splitLineNumber(_ line: String) -> (Int, String)? {
        var i = line.startIndex
        while i < line.endIndex, line[i] == " " { i = line.index(after: i) }
        var j = i
        var digits = 0
        while j < line.endIndex, line[j].isNumber {
            digits += 1
            j = line.index(after: j)
        }
        guard digits > 0, j < line.endIndex else { return nil }
        let separator = line[j]
        guard separator == "\t" || separator == ":" || separator == "|" else { return nil }
        if separator == ":" {
            let next = line.index(after: j)
            guard next < line.endIndex, line[next] == " " else { return nil }
        }
        guard let number = Int(line[i..<j]), number > 0 else { return nil }
        // 保留缩进：结构行判定要用它，`let`/`var` 只有顶格才算结构。
        var rest = String(line[line.index(after: j)...])
        if separator == ":", rest.hasPrefix(" ") { rest.removeFirst() }
        return (number, rest)
    }

    static let declarationPrefixes = [
        "class ", "struct ", "enum ", "protocol ", "extension ", "actor ",
        "func ", "def ", "function ", "typealias ", "interface ", "impl ", "trait ",
        "export ", "import ", "from ", "#include", "#import", "typedef ",
        "public ", "private ", "internal ", "open ", "static ", "final ",
        "module ", "namespace ", "package ", "fn ",
        "func(", "sub ", "property ", "case ",
    ]
    /// 顶格才算结构的弱声明：函数体里到处是它们。
    static let weakDeclarationPrefixes = ["let ", "var ", "const "]

    /// 结构行：Markdown 标题，或缩进 ≤4 的声明行。缩进深的不算——
    /// 函数体里的赋值不该出现在结构表里。
    static func isDeclaration(_ body: String) -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count > 2 else { return false }
        if trimmed.hasPrefix("#") { return true }
        let indent = body.prefix(while: { $0 == " " }).count
        guard indent <= 4 else { return false }
        if declarationPrefixes.contains(where: trimmed.hasPrefix) { return true }
        return indent == 0 && weakDeclarationPrefixes.contains(where: trimmed.hasPrefix)
    }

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
