import Foundation
import SQLite3
import XCTest
@testable import SimiGoRuntimeContract

/// 只在显式给出活库副本路径时运行：
///   SIMIGO_LIVE_DB=/tmp/livecopy.sqlite3 swift test --filter LiveRetrievalProbe
///
/// 它不判对错，只把「读库」「逐行构造」「查询计划」三段摊开。v63 就是靠它
/// 定位的：同一条 SQL 在活库 6.68 s → 加两条索引 0.385 s，输出逐行相同。
final class LiveRetrievalProbe: XCTestCase {

    private static let sql = """
    SELECT o.object_id, CAST(o.content AS TEXT),
           p.note_id, p.kind,
           CASE WHEN p.note_id IS NOT NULL AND EXISTS (
               SELECT 1 FROM project_notes q WHERE q.supersedes = p.note_id)
           THEN 1 ELSE 0 END
    FROM is_search_indexed s
    JOIN is_objects o ON o.rowid = s.object_rowid
    LEFT JOIN project_notes p ON p.object_id = o.object_id
                             AND p.rowid = (
                                 SELECT MAX(q.rowid) FROM project_notes q
                                  WHERE q.object_id = o.object_id)
    WHERE (o.rowid IN (SELECT rowid FROM is_objects_fts WHERE is_objects_fts MATCH ?)
        OR CAST(o.content AS TEXT) LIKE ? ESCAPE '\\')
      AND ltrim(CAST(o.content AS TEXT)) NOT LIKE '{%'
    ORDER BY o.created_order;
    """

    private func liveURL() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["SIMIGO_LIVE_DB"] else {
            throw XCTSkip("SIMIGO_LIVE_DB not set")
        }
        return URL(fileURLWithPath: path)
    }

    /// 一次 resolve 的投影读取：行数、字节数、耗时。
    func testProjectionReadTiming() throws {
        let url = try liveURL()
        let terms = (ProcessInfo.processInfo.environment["SIMIGO_PROBE_QUERY"]
            ?? "digest 替换").split(separator: " ").map(String.init)
        let started = Date()
        let db = try ESISDatabase(url: url, createIfNeeded: false)
        defer { db.close() }
        let openMS = Int(Date().timeIntervalSince(started) * 1000)

        let readStart = Date()
        var rows = 0
        var bytes = 0
        try db.forEachSearchableObjectRow(matchingAny: terms) { row in
            rows += 1
            bytes += row.content.utf8.count
        }
        print("[LIVE_PROBE] open=\(openMS)ms read=\(Int(Date().timeIntervalSince(readStart) * 1000))ms "
            + "rows=\(rows) bytes=\(bytes)")
    }

    /// 查询计划：两条相关子查询都必须是 SEARCH，不能是 SCAN q。
    func testProjectionPlanUsesIndexes() throws {
        let url = try liveURL()
        let db = try ESISDatabase(url: url, createIfNeeded: false)
        defer { db.close() }
        let stmt = try db.prepare("EXPLAIN QUERY PLAN " + Self.sql)
        defer { sqlite3_finalize(stmt) }
        var plan: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            plan.append(sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "")
        }
        print("[LIVE_PROBE] plan " + plan.joined(separator: " | "))
        XCTAssertFalse(
            plan.contains { $0.hasPrefix("SCAN q") },
            "project_notes 的相关子查询退化成全表扫：\(plan)")
    }
}
