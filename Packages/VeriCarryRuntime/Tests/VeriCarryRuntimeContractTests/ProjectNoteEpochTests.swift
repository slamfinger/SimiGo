import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// Epoch normalisation of `project_notes.recorded_at` (defect FDC884A7 / BFC75162).
///
/// On 2026-11-27 nine rows bypassed the write path and landed as Unix seconds. The ledger is
/// append-only and those nine are evidence, not rewritten; the product normalises on the read side.
/// Here we forge same-shaped rows through the product's own write path — `stamp()` writes
/// the `Date` given, so a `Date` with reference-day seconds above 1e9 lands byte-identical
/// to those nine — then assert: originals untouched, readings normalised, ordered by instant.
final class ProjectNoteEpochTests: XCTestCase {

    /// Stock value in the same shape as production's nine rows: Unix seconds, integer, 10 chars.
    private let unixShapedStored = "1795784239"
    /// Reference-day seconds for the same instant (= Unix seconds − 978307200).
    private let referenceShaped = "817477039"

    private func tempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-epoch-\(UUID().uuidString)-\(name).sqlite3")
    }

    private func cleanup(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(
                at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    private func rawText(_ url: URL, _ sql: String) throws -> String? {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else {
            sqlite3_close(handle)
            throw ESISDatabase.DatabaseError.cannotOpen(url.path)
        }
        defer { sqlite3_close(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            throw ESISDatabase.DatabaseError.sql("prepare failed: \(sql)")
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// Normalisation touches only out-of-range values: legal rows must come back byte-identical, or
    /// every read quietly rewrites the ledger's readings — worse than the defect itself.
    func testWellFormedStampIsReturnedByteIdentical() throws {
        let url = tempURL("well-formed")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        defer { db.close() }
        try db.runMigrations()

        let stamp = "817484534.66173196"
        let note = try db.recordProjectNote(
            kind: "brief@owner", claim: "v1",
            at: Date(timeIntervalSinceReferenceDate: 817_484_534.66173196)).note
        XCTAssertEqual(note.recordedAt, stamp)
        XCTAssertEqual(
            try rawText(url, "SELECT recorded_at FROM project_notes;"), stamp,
            "存量与读数一致：合法行根本不进归一分支")
        XCTAssertEqual(
            try db.currentProjectNote(kind: "brief@owner")?.recordedAt, stamp)
    }

    /// Nine-row shape: stock stays Unix seconds (untouched); readings become reference-day seconds.
    func testUnixShapedRowReadsNormalizedAndStaysUnrewritten() throws {
        let url = tempURL("unix-shaped")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        defer { db.close() }
        try db.runMigrations()

        let note = try db.recordProjectNote(
            kind: "defect@owner", claim: "unix-shaped row",
            at: Date(timeIntervalSinceReferenceDate: 1_795_784_239)).note
        XCTAssertEqual(
            try rawText(
                url, "SELECT recorded_at FROM project_notes WHERE note_id='\(note.noteID)';"),
            unixShapedStored,
            "写路径忠实落库＝与生产那九行同形；本修复不得改写它")
        XCTAssertEqual(note.recordedAt, referenceShaped)
        XCTAssertEqual(
            try db.currentProjectNote(kind: "defect@owner")?.recordedAt, referenceShaped)
        XCTAssertEqual(
            try db.projectNoteHistory(kind: "defect@owner").map(\.recordedAt),
            [referenceShaped],
            "历史视图走同一个解码口")
    }

    /// The real damage: a Unix-seconds row beats any legal row, so it is forever "newer";
    /// `stale` stays true and `newer_notes` is permanently polluted; sorting throws it last too.
    func testNewerNotesAreOrderedByTrueInstantAcrossMixedEpochs() throws {
        let url = tempURL("mixed-epochs")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        defer { db.close() }
        try db.runMigrations()

        let base = 817_477_039.0
        let earlier = try db.recordProjectNote(
            kind: "status@owner", claim: "one hour before",
            at: Date(timeIntervalSinceReferenceDate: base - 3600)).note
        let unixShaped = try db.recordProjectNote(
            kind: "defect@owner", claim: "unix-shaped row",
            at: Date(timeIntervalSinceReferenceDate: 1_795_784_239)).note
        let later = try db.recordProjectNote(
            kind: "receipt@owner", claim: "one hour after",
            at: Date(timeIntervalSinceReferenceDate: base + 3600)).note

        for scope in [true, false] {
            let label = scope ? "scoped" : "unscoped"
            func newer(than stamp: String) throws -> [ESISDatabase.ProjectNote] {
                try scope
                    ? db.projectNotesNewerThan(than: stamp, scope: "owner")
                    : db.projectNotesNewerThan(than: stamp)
            }

            XCTAssertEqual(
                try newer(than: earlier.recordedAt).map(\.noteID),
                [unixShaped.noteID, later.noteID],
                "\(label): 越界行按真实时刻排在中间，不是甩到最后")
            XCTAssertEqual(
                try newer(than: unixShaped.recordedAt).map(\.noteID),
                [later.noteID],
                "\(label): 以越界行为基准也按真实时刻比较")
            XCTAssertEqual(
                try newer(than: later.recordedAt).map(\.noteID), [],
                "\(label): 最新一条之后没有材料＝stale 不再被恒钉为 true")
        }
    }

    /// The rule comes from the clock, not a constant: records cannot land far ahead, so only
    /// a value past "now + one day" is treated as Unix seconds. A constant 1e9 looks simpler, but
    /// reference-day seconds pass 1e9 in 2032-09; from then every legal row shifts back 31 years.
    func testRuleIsReadOffTheClockAndIdempotent() {
        let now = Date(timeIntervalSinceReferenceDate: 817_484_534)
        let threshold = ProjectNoteEpoch.threshold(now)
        XCTAssertEqual(threshold, 817_484_534 + ProjectNoteEpoch.futureTolerance)

        XCTAssertEqual(
            ProjectNoteEpoch.referenceSeconds("817484534.66173196", threshold: threshold),
            817_484_534.66173196)
        XCTAssertEqual(
            ProjectNoteEpoch.normalizedStamp("817484534.66173196", threshold: threshold),
            "817484534.66173196", "合法行逐字节原样")
        XCTAssertEqual(
            ProjectNoteEpoch.referenceSeconds(unixShapedStored, threshold: threshold),
            1_795_784_239 - ProjectNoteEpoch.unixToReferenceOffset)
        XCTAssertEqual(
            ProjectNoteEpoch.normalizedStamp(unixShapedStored, threshold: threshold),
            referenceShaped)
        XCTAssertEqual(
            ProjectNoteEpoch.normalizedStamp(
                ProjectNoteEpoch.normalizedStamp(unixShapedStored, threshold: threshold),
                threshold: threshold),
            referenceShaped, "归一两次不再动")
        XCTAssertNil(
            ProjectNoteEpoch.referenceSeconds("2026-11-27T15:30:40Z", threshold: threshold))
        XCTAssertEqual(
            ProjectNoteEpoch.normalizedStamp("2026-11-27T15:30:40Z", threshold: threshold),
            "2026-11-27T15:30:40Z", "旧 ISO 行不归 `Double` 管")
    }

    /// After 2032-09 reference-day seconds pass 1e9: the constant rule hurts legal rows
    /// from then on; the clock rule still separates them. That is why the clock, not decoration.
    func testRuleStillSeparatesEpochsAfterReferenceSecondsPassOneBillion() {
        let threshold = ProjectNoteEpoch.threshold(
            Date(timeIntervalSinceReferenceDate: 1_050_000_000))
        XCTAssertEqual(
            ProjectNoteEpoch.normalizedStamp("1050000000", threshold: threshold),
            "1050000000", "那时的合法行不被当成 Unix 秒")
        XCTAssertEqual(
            ProjectNoteEpoch.normalizedStamp("2050000000", threshold: threshold),
            String(format: "%.17g", 2_050_000_000.0 - ProjectNoteEpoch.unixToReferenceOffset),
            "同一时期的 Unix 秒行照样归一")
    }

    /// `WHERE`/`ORDER BY` use the SQL-side normalisation, readings use the Swift-side one;
    /// if the two rules diverge, compare and display each tell their own story.
    func testSQLExpressionAgreesWithSwiftNormalization() throws {
        let url = tempURL("sql-agreement")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        defer { db.close() }
        try db.runMigrations()

        let stamps: [Double] = [817_477_039, 1_795_784_239, 817_484_534.66173196]
        var ids: [String] = []
        for (index, stamp) in stamps.enumerated() {
            ids.append(try db.recordProjectNote(
                kind: "status@owner", claim: "row \(index)",
                at: Date(timeIntervalSinceReferenceDate: stamp)).note.noteID)
        }
        for id in ids {
            let decoded = try db.projectNoteHistory(kind: "status@owner")
                .first { $0.noteID == id }?.recordedAt
            let fromSQL = try rawText(url, """
            SELECT CAST(\(ProjectNoteEpoch.recordedAtSQL()) AS TEXT)
              FROM project_notes WHERE note_id='\(id)';
            """)
            XCTAssertEqual(
                fromSQL.flatMap { Double($0) }, decoded.flatMap { Double($0) },
                "SQL 与 Swift 对 \(id) 给出同一时刻")
        }
    }
}
