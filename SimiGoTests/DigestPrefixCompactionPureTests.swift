import XCTest

@testable import SimiGo

/// `DigestPrefixCompaction` is a pure enum: no isolation roots, no model, no
/// server. Kept out of `DigestPrefixSubstitutionTests` because that class
/// XCTSkips without the three isolated roots — these must run anywhere.
final class DigestPrefixCompactionPureTests: XCTestCase {
    /// 分组 brief（owner 2026-12-03）：不能每个 digest 行都建一条。连续落在
    /// 同一中筛话题的轮次合成一个子项，细节留给 digest 与 IS 原文。
    func testCompactionBriefGroupsConsecutiveTurnsOfOneTopic() {
        let entries: [(turnIndex: Int, digest: String, group: String?)] = [
            (1, "看了构建脚本", "a"), (2, "跑了 dmg 打包", "a"), (3, "检查钩子", "a"),
            (4, "换了话题：检索排序", "b"),
            (5, "单独一轮", nil),
        ]
        let brief = DigestPrefixCompaction.brief(entries, budgetChars: 800)
        XCTAssertTrue(brief.contains("t1–t3: "), "同话题连续三轮合成一个子项")
        XCTAssertTrue(brief.contains("t4: "), "单轮子项不成区间")
        XCTAssertTrue(brief.contains("t5: "), "无分段键的轮次仍各自成项")
        XCTAssertFalse(brief.contains("t2: "), "子项内不再逐轮出行")
        XCTAssertEqual(brief, DigestPrefixCompaction.brief(entries, budgetChars: 800),
                       "deterministic")
        XCTAssertLessThanOrEqual(brief.count, 820, "预算仍是硬上限")
    }

    /// 语义层还没写（没有分段键）时会话：逐字退回旧形状，前缀不因这次改动重算。
    func testCompactionBriefWithoutGroupsKeepsTheOldShape() {
        let digests = (1...3).map { (turnIndex: $0, digest: "第\($0)轮结论") }
        XCTAssertEqual(
            DigestPrefixCompaction.brief(digests, budgetChars: 500),
            "t1: 第1轮结论\nt2: 第2轮结论\nt3: 第3轮结论")
    }

    /// 预算 <=0 在旧实现里是"不封顶"：分组路径也不能把它变成空串。
    func testCompactionBriefBudgetZeroNeverTruncates() {
        let long = String(repeating: "x", count: 100)
        let brief = DigestPrefixCompaction.brief(
            [(turnIndex: 1, digest: long, group: "a"),
             (turnIndex: 2, digest: long, group: "a")],
            budgetChars: 0)
        XCTAssertEqual(brief.components(separatedBy: long).count - 1, 2)
        XCTAssertFalse(brief.hasSuffix("…"))
    }
}
