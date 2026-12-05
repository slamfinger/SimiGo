import XCTest

@testable import SimiGoRuntimeContract

/// 前缀重建：fork 点用已结算轮重建上下文。渲染器只做三件事——新轮优先、
/// 旧轮先出、指针随行；不重写任何行。
final class ForkRebuildTests: XCTestCase {
    private func rows(_ count: Int, digestChars: Int = 30) -> [(turn: Int, digest: String)] {
        (1...count).map { turn in
            let body = String(repeating: "字", count: digestChars)
            return (turn: turn, digest: "问题：t\(turn)。回答要点：\(body) {note\(turn)}")
        }
    }

    func testEmptyIsNil() {
        XCTAssertNil(ESISDatabase.renderForkRebuild([], maxChars: 1000))
    }

    func testHeaderCountsAndOldestFirst() {
        let report = ESISDatabase.renderForkRebuild(rows(3), maxChars: 4000)
        let lines = report!.block.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines[0], ESISDatabase.forkRebuildHeader)
        XCTAssertTrue(lines[1].hasPrefix("t1 "))
        XCTAssertTrue(lines[3].hasPrefix("t3 "))
        XCTAssertEqual(report!.turns, 3)
        XCTAssertEqual(report!.firstTurn, 1)
        XCTAssertEqual(report!.lastTurn, 3)
    }

    /// 头一行是常量：增量时要原样接在旧块后面，任何随轮次变化的首行都会在
    /// 块内部打断前缀。
    func testHeaderIsConstantAcrossBuilds() {
        let first = ESISDatabase.renderForkRebuild(rows(2), maxChars: 4000)!
        let later = ESISDatabase.renderForkRebuild(rows(5), maxChars: 4000)!
        XCTAssertEqual(
            first.block.split(separator: "\n").first,
            later.block.split(separator: "\n").first)
    }

    /// 状态头（cwd／上一步／在跑）紧跟常量头，是数组尾部即将丢掉的那部分。
    func testStateHeadRidesUnderHeader() {
        let report = ESISDatabase.renderForkRebuild(
            rows(2), maxChars: 4000,
            stateHead: ["cwd=/tmp/x", "在跑：exec_command"], coveredThrough: 9)!
        let lines = report.block.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines[0], ESISDatabase.forkRebuildHeader)
        XCTAssertEqual(lines[1], "cwd=/tmp/x")
        XCTAssertEqual(lines[2], "在跑：exec_command")
        XCTAssertTrue(lines[3].hasPrefix("t1 "))
        XCTAssertEqual(report.coveredThrough, 9)
    }

    /// 只有状态头、没有已结算轮时，块仍然成立：fork 至少要把活的操作事实带上。
    func testStateOnlyBlockIsValid() {
        let report = ESISDatabase.renderForkRebuild(
            [], maxChars: 4000, stateHead: ["cwd=/tmp/x"])!
        XCTAssertEqual(report.block, ESISDatabase.forkRebuildHeader + "\ncwd=/tmp/x")
        XCTAssertEqual(report.turns, 0)
    }

    func testBudgetDropsOldestKeepsNewest() {
        let report = ESISDatabase.renderForkRebuild(rows(5), maxChars: 120)
        let lines = report!.block.split(separator: "\n").map(String.init)
        XCTAssertGreaterThanOrEqual(report!.turns, 1)
        XCTAssertLessThan(report!.turns, 5)
        XCTAssertTrue(lines.last!.hasPrefix("t5 "), "最新一轮必须在")
        XCTAssertFalse(report!.block.contains("\nt1 "), "预算不够时最旧的先出")
    }

    func testOneOversizedLineStillRenders() {
        let report = ESISDatabase.renderForkRebuild(rows(1, digestChars: 400), maxChars: 80)
        XCTAssertEqual(report?.turns, 1)
        XCTAssertTrue(report!.block.contains("t1 "))
    }

    // 客户端压缩的往返会被结算成 ledger 轮（压缩调用本身、以及把摘要当提问的续跑轮）。
    // 实测会话 01a24438：36 轮里 13 轮、66% 的 digest 字节是这类产物。重建只渲染
    // 真实用户轮，否则 6,000 字预算会被压缩噪音吃光。
    func testCompactionArtifactsAreNotRendered() {
        let rows: [(turn: Int, digest: String)] = [
            (1, "问题：问一。回答要点：答一。"),
            (2, "问题：You are performing a CONTEXT CHECKPOINT COMPACTION。回答要点：# 交接。"),
            (3, "问题：Another language model started to solve this problem。回答要点：续。"),
            (4, "问题：问二。回答要点：答二。"),
        ]
        let report = ESISDatabase.renderForkRebuild(rows, maxChars: 6000)!
        XCTAssertFalse(report.block.contains("CONTEXT CHECKPOINT"))
        XCTAssertFalse(report.block.contains("Another language model"))
        XCTAssertTrue(report.block.contains("问一") && report.block.contains("问二"))
        XCTAssertEqual(report.turns, 2)
        XCTAssertEqual(report.firstTurn, 1)
        XCTAssertEqual(report.lastTurn, 4)
    }

    /// 已结算轮超过 `maxTurns` 时留最新的：水位会推到最新 digest，这次没取到的
    /// 旧轮不会再被下一次增量取到，取错了就是永久丢最新历史。
    func testOverLimitBuildKeepsTheNewestTurns() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("simigo-fork-rebuild-\(UUID().uuidString).sqlite3")
        let db = try ESISDatabase(url: url)
        defer {
            db.close()
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix)) }
        }
        try db.runMigrations()
        let session = "fork-over-limit"
        for turn in 1...5 {
            try db.recordTurnDigest(
                sessionID: session, turnIndex: turn,
                digest: "问题：问\(turn)。回答要点：答\(turn)。", keywords: "")
        }
        let report = try XCTUnwrap(try db.forkRebuildBlock(sessionID: session, maxTurns: 3))
        XCTAssertEqual(report.firstTurn, 3)
        XCTAssertEqual(report.lastTurn, 5)
        XCTAssertEqual(report.coveredThrough, 5)
        XCTAssertFalse(report.block.contains("答2"), "最旧的先出")
    }
}
