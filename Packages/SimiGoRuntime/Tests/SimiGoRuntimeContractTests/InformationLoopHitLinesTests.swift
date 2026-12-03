import XCTest

@testable import SimiGoRuntimeContract

/// chat 候选扫描的「只切命中行」（owner 2026-12-03）。
///
/// 替换的是「先 split 出全部行、再逐行扫」：实测真实候选 42.5 MB / 121 万行，
/// 切行 1.17 s，命中只有 3%。编号口径、空行占号、行内最早命中、关键词不得跨行
/// ——这四条必须与 split 版本逐字一致，否则引用行号会错位。
final class InformationLoopHitLinesTests: XCTestCase {
    private func fold(_ text: String) -> [UInt8] {
        Array(text.utf8).map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 }
    }

    private func buckets(_ keywords: [[UInt8]]) -> [[Int]] {
        var out = [[Int]](repeating: [], count: 256)
        for (index, keyword) in keywords.enumerated() {
            if let first = keyword.first { out[Int(first)].append(index) }
        }
        return out
    }

    func testOnlyHitLinesAreSlicedWithSplitNumbering() {
        let body = "alpha\n\nbeta line\n\ngamma 关键词 here\n"
        let keywords = [fold("关键词")]
        let hits = InformationLoop.hitLines(
            body: body, foldedKeywords: keywords, buckets: buckets(keywords))
        XCTAssertEqual(hits.count, 1, "只有一行命中")
        XCTAssertEqual(hits.first?.lineNo, 5, "空行也占号，与 split 口径一致")
        XCTAssertEqual(hits.first?.line, "gamma 关键词 here")
        XCTAssertEqual(hits.first?.hit, 6, "行内字节偏移：\"gamma \" 六字节")
    }

    func testKeywordCannotCrossLineBoundary() {
        let body = "ab\ncd\n"
        let keywords = [fold("bc")]
        XCTAssertTrue(
            InformationLoop.hitLines(
                body: body, foldedKeywords: keywords, buckets: buckets(keywords)
            ).isEmpty,
            "跨行的字面量不是这一行里的命中")
    }

    func testLastLineWithoutTrailingNewlineIsScanned() {
        let body = "one\ntwo xyz"
        let keywords = [fold("xyz")]
        let hits = InformationLoop.hitLines(
            body: body, foldedKeywords: keywords, buckets: buckets(keywords))
        XCTAssertEqual(hits.map(\.lineNo), [2])
        XCTAssertEqual(hits.first?.line, "two xyz")
        XCTAssertEqual(hits.first?.hit, 4)
    }

    func testFirstHitInLineWinsAndCaseIsFolded() {
        let body = "x\nFoo foo FOO\n"
        let keywords = [fold("foo")]
        let hits = InformationLoop.hitLines(
            body: body, foldedKeywords: keywords, buckets: buckets(keywords))
        XCTAssertEqual(hits.map(\.lineNo), [2])
        XCTAssertEqual(hits.first?.hit, 0, "行里最早的那次命中")
        XCTAssertEqual(hits.first?.line, "Foo foo FOO")
    }

    /// CRLF 是一个 Character：`split(separator: "\n")` 不在它中间断行，字节
    /// 走查也不能。行号与「空行占号」照样与 split 一致。
    func testCRLFNeverEndsALine() {
        let body = "a\r\nb\n\nneedle here\n"
        let crlf = [fold("a\r\nb")]
        let whole = InformationLoop.hitLines(
            body: body, foldedKeywords: crlf, buckets: buckets(crlf))
        XCTAssertEqual(whole.map(\.lineNo), [1], "a\\r\\nb 整行都被 CRLF 词命中")
        XCTAssertEqual(whole.first?.line, "a\r\nb")

        let needle = [fold("needle")]
        let tail = InformationLoop.hitLines(
            body: body, foldedKeywords: needle, buckets: buckets(needle))
        XCTAssertEqual(tail.map(\.lineNo), [3], "中间空行占号")
        XCTAssertEqual(tail.first?.line, "needle here")
    }

    /// 计分只数「哪些关键词出现过」，与 ICU 的 `localizedCaseInsensitiveContains`
    /// 等价：ASCII 大小写折叠，同一关键词出现多次只算一次。
    func testKeywordScoreCountsDistinctPresentKeywords() {
        let text = Substring("Foo 中文 foo2 bar")
        XCTAssertEqual(
            InformationLoop.keywordScore(text, folded: [fold("foo")]), 1,
            "同一个词出现两次只算一分")
        XCTAssertEqual(
            InformationLoop.keywordScore(
                text, folded: [fold("FOO"), fold("中文"), fold("BAR"), fold("absent")]),
            3)
        XCTAssertEqual(InformationLoop.keywordScore(text, folded: []), 0)
        XCTAssertEqual(
            InformationLoop.keywordScore(Substring("ab"), folded: [fold("abc")]), 0,
            "比正文长的词不命中")
    }
}
