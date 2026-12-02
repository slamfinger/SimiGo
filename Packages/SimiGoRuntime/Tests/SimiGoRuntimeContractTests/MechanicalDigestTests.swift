import XCTest
@testable import SimiGoRuntimeContract

/// 机械摘要 v2 的不变式：纯函数、幂等、引用可对账、有界、允许为空。
final class MechanicalDigestTests: XCTestCase {

    // MARK: - 夹具

    private func buildLog() -> String {
        var lines: [String] = []
        lines.append("Building for debugging...")
        lines.append("[1/37] Compiling SimiGoRuntimeContract TurnDigest.swift")
        for i in 1...20 {
            lines.append("[\(i + 1)/37] Compiling SimiGoRuntimeContract File\(i).swift")
        }
        lines.append("")
        lines.append("/Users/mr.simi/SimiGo/Packages/Runtime/Sources/TurnDigest.swift:41:12: error: cannot find 'fooo' in scope")
        lines.append("        let x = fooo(1)")
        lines.append("                   ^~~~")
        lines.append("")
        for i in 1...30 {
            lines.append("note: candidate \(i) did not match the expected type")
        }
        lines.append("")
        lines.append("error: fatal error: build stopped")
        lines.append("BUILD FAILED in 12.4s")
        return lines.joined(separator: "\n")
    }

    private func dirListing() -> String {
        (0..<2000).map { _ in "drwxr-xr-x  27 user staff 864 Dec 2 02:47 ." }
            .joined(separator: "\n")
    }

    private func progressLog() -> String {
        (0..<400).map { i in "Downloading model-\(i).safetensors: \(i % 100)%" }
            .joined(separator: "\n")
    }

    // MARK: - 解析

    private struct Entry {
        let kind: String
        let start: Int
        let end: Int
        let body: String
    }

    private func entries(_ digest: String) -> [Entry] {
        var out: [Entry] = []
        for raw in digest.split(separator: "\n") {
            let line = String(raw)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let head = line[line.index(after: line.startIndex)..<close]
            let parts = head.split(separator: " ")
            guard parts.count == 2, parts[1].hasPrefix("L") else { continue }
            let span = parts[1].dropFirst()
            let bounds = span.split(separator: "-")
            guard let start = Int(bounds[0]) else { continue }
            let end = bounds.count > 1 ? (Int(bounds[1]) ?? start) : start
            var body = String(line[line.index(after: close)...])
                .trimmingCharacters(in: .whitespaces)
            if let mark = body.range(of: " ×", options: .backwards) {
                body = String(body[..<mark.lowerBound])
            }
            out.append(Entry(kind: String(parts[0]), start: start, end: end, body: body))
        }
        return out
    }

    // MARK: - 不变式

    func testDeterministic() {
        let log = buildLog()
        XCTAssertEqual(MechanicalDigest.toolDigest(log), MechanicalDigest.toolDigest(log))
        let dir = dirListing()
        XCTAssertEqual(MechanicalDigest.toolDigest(dir), MechanicalDigest.toolDigest(dir))
    }

    func testIdempotent() {
        let once = MechanicalDigest.toolDigest(buildLog())
        XCTAssertEqual(MechanicalDigest.toolDigest(once), once)
    }

    func testShortTextUnchanged() {
        let short = "ok: 3 files"
        XCTAssertEqual(MechanicalDigest.toolDigest(short), short)
    }

    /// 每条坐标都必须落在原文行号内，且正文能在原文该行里找到。
    /// 这条决定「引用」是真坐标还是装饰。
    func testCitationsAreRealCoordinates() {
        let log = buildLog()
        let source = log.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let digest = MechanicalDigest.toolDigest(log)
        let parsed = entries(digest)
        XCTAssertFalse(parsed.isEmpty)
        for entry in parsed {
            XCTAssertGreaterThanOrEqual(entry.start, 1, "行号从 1 起：\(entry)")
            XCTAssertLessThanOrEqual(entry.end, source.count, "行号越界：\(entry)")
            XCTAssertLessThanOrEqual(entry.start, entry.end)
            let original = source[entry.start - 1]
            let probe = String(entry.body.trimmingCharacters(in: .whitespaces).prefix(12))
            if !probe.isEmpty, !probe.hasSuffix("…") {
                XCTAssertTrue(original.contains(probe),
                              "摘要正文必须是原文片段：\(probe) ∉ \(original)")
            }
        }
    }

    func testEvidenceKept() {
        let digest = MechanicalDigest.toolDigest(buildLog())
        XCTAssertTrue(digest.contains("TurnDigest.swift:41"), digest)
        XCTAssertTrue(digest.contains("cannot find 'fooo'"), digest)
    }

    func testConclusionKept() {
        let digest = MechanicalDigest.toolDigest(buildLog())
        XCTAssertTrue(digest.contains("BUILD FAILED"), digest)
    }

    /// 纯重复输出：2000 行同形目录条目应折成一条，并说明重复规模。
    func testRepeatedLinesCollapse() {
        let digest = MechanicalDigest.toolDigest(dirListing())
        XCTAssertLessThan(digest.count, 400, digest)
        XCTAssertTrue(digest.contains("drwxr-xr-x"), digest)
        XCTAssertTrue(digest.contains("×2000"), digest)
    }

    /// 只有进度输出的腿：允许为空。不占前缀的一千字。
    func testProgressOnlyBecomesEmpty() {
        let digest = MechanicalDigest.toolDigest(progressLog())
        XCTAssertLessThan(digest.count, 120, digest)
        XCTAssertTrue(digest.contains("无结论"), digest)
    }

    /// 散文/文档不是日志：没有重复、没有括号前缀、没有行首 path:line。
    /// 这种形状必须走头尾兜底——把一篇文档压成三行「完成/通过」是误导。
    func testProseFallsBackToHeadTail() {
        let topics = ["延迟", "内存", "复用", "压实", "锚定", "结算", "依赖", "回退"]
        var lines = [String]()
        for i in 1...60 {
            lines.append("第 \(i) 段：\(topics[i % topics.count]) 仍是一个开放问题，需要继续验证。")
        }
        let doc = lines.joined(separator: "\n")
        let digest = MechanicalDigest.toolDigest(doc)
        XCTAssertTrue(digest.hasPrefix("[leg 原文"), digest)
        XCTAssertFalse(digest.contains("[结论"))
    }

    func testBoundedAndProfitable() {
        let log = buildLog()
        let digest = MechanicalDigest.toolDigest(log)
        XCTAssertLessThanOrEqual(digest.count, MechanicalDigest.totalBudget, "总预算")
        XCTAssertLessThan(digest.count, log.count, "必须真的更短")
    }

    func testLongLineCappedAtWordBoundary() {
        var lines = [String]()
        for i in 1...40 {
            lines.append("2026-12-03T05:07:1\(i % 10)Z verylongwordwithoutspaces\(i)")
        }
        lines.append("BUILD FAILED")
        let digest = MechanicalDigest.toolDigest(lines.joined(separator: "\n"))
        for entry in entries(digest) {
            XCTAssertLessThanOrEqual(entry.body.count, MechanicalDigest.lineCap + 2)
        }
    }
}
