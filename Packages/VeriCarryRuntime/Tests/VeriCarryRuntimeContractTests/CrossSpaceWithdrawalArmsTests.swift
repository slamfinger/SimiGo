import Foundation
import CSQLite
import XCTest

@testable import VeriCarryRuntimeContract

/// Cross-space withdrawal · four library-level arms.
/// Pre-reg: ES-IS-research/docs/research/EXPERIMENT_COMPOSE_E2_LIBRARY_PREREG_V0.1_20261116.md
/// Readings and verdict: §9 there. Criteria fixed first; **no verdict enters these asserts**.
///
/// Asks only cell B: when the second space has **not rescanned yet**, does it silently serve
/// the old value (α), serve it with the books able to mark stale (α′), or refuse (γ).
///
/// **Discipline: which arms assert, which only print**
///   A (positive control), D (rig check) → hard assertions. Not the question, but "does the probe
///     work": if A does not refuse the rescan never sowed invalidation and no B/C reading counts;
///     if D ≠ 0, these are not two spaces. B (unknown cell) and C → **no assertions** at all;
///     readings are printed only as `ARM_*` lines. α is this round's reading, not a ruling —
///     writing a reading as an assertion rules an open question on the spot. Kin to the
///     neighbouring `ESISSourceInvalidationArmsTests`' "measure only, never rule", except that
///     file asserts no arm at all; this one must assert rig validity, or readings mean nothing.
///
/// The four arms sit in one test method; order is assertion order, not comments: B before C, and
/// no root-touching call on S2 during B — statement order enforces it, discipline not mechanism.
///
/// Mutation control (proves A's assertion has teeth, not decoration that never went red):
/// swap `Array(invalidated)` at `ESISDatabase.swift:6000` for `[]` (rescan runs, nothing sowed):
/// sowed): A and C turn `ADMITTED`, A's assertion goes red, `invalidation_events` stays at 1.
/// After revert sha256 matches. Readings in pre-registration §9.5.
///
///     swift test --filter CrossSpaceWithdrawalArmsTests 2>&1 | grep '^ARM_'
final class CrossSpaceWithdrawalArmsTests: XCTestCase {

    private static let contract =
        #"{"schema_version":"vericarry.result-contract/v1","fields":{"content":{"pattern":"^RESULT=(.+)$","capture_group":1,"type":"string","normalize":"trim","nonempty":true}},"constraints":[{"kind":"equals_binding","field":"content","binding":"next_input"}]}"#

    private let consumer = SettlementIdentityBinding.Identity(
        model: "consumer-model", tokenizer: "consumer-tokenizer")

    private func tempURL(_ name: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vericarry-xspace-\(name)-\(UUID().uuidString).sqlite3")
    }

    private func cleanup(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    private func open(_ name: String) throws -> (URL, ESISDatabase) {
        let url = tempURL(name)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        return (url, db)
    }

    @discardableResult
    private func mkSettlement(_ db: ESISDatabase, stateID: String, value: String) throws -> String {
        try db.recordExecutionState(id: stateID, parentID: nil, modelIdentity: "m",
                                    position: 1, continuationID: "C", anchor: "a",
                                    lifecycle: "active", createdAt: Date())
        let settled = try SettlementAuthority.authorize(
            generatedText: "RESULT=\(value)", contractJSON: Data(Self.contract.utf8),
            verifiedBindings: ["next_input": .string(value)])
        let id = try db.recordNativeSettlement(settled, stateID: stateID)
        try db.linkSettlementToExternalFile(settlementID: id, binding: "content",
                                            rootID: "work", relativePath: "doc.txt")
        return id
    }

    /// Observer reading: bypass the DB API, open its sqlite file and see what the books say.
    /// This is the evidence for α / α′ — present in the books does not mean readable.
    private func observe(_ url: URL, _ sql: String) -> String? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let handle else { return nil }
        defer { sqlite3_close(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// As above, but every row of one column (for the D arm's intersection).
    private func observeAll(_ url: URL, _ sql: String) -> [String] {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let handle else { return [] }
        defer { sqlite3_close(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }
        var rows: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "")
        }
        return rows
    }

    private func admitOutcome(_ db: ESISDatabase, _ settlementID: String) -> String {
        do {
            let admitted = try ISAdmission.admit(
                db: db, settlementID: settlementID, consumer: consumer)
            let notices = admitted.riskNotices
                .map { "\($0.code):\($0.settlementID)" }
                .joined(separator: ",")
            return "ADMITTED(value=\(admitted.recoveredValue), notices=[\(notices)])"
        } catch let refusal as ISAdmission.Refusal {
            return "REFUSED(\(refusal))"
        } catch {
            return "THREW(\(error))"
        }
    }

    private func accountDump(_ db: ESISDatabase, _ label: String) throws -> String {
        let roots = try db.listRoots().map { "\($0.rootID):\($0.status)" }.joined(separator: ",")
        let files = try db.listExternalFiles(rootID: "work")
            .map { "\($0.relativePath):\($0.status)" }.joined(separator: ",")
        return ("\(label) roots=[\(roots)] external_files=[\(files)] "
            + "settlements=\(try db.count("settlements")) "
            + "file_contents=\(try db.count("file_contents")) "
            + "dependency_edges=\(try db.count("dependency_edges")) "
            + "invalidation_events=\(try db.count("settlement_validity_events"))")
    }

    func testCrossSpaceWithdrawalArms() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vericarry-xspace-\(UUID().uuidString)")
        let root = dir.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let shared = root.resolvingSymlinksInPath()
        let doc = shared.appendingPathComponent("doc.txt")

        let (u1, s1) = try open("s1")
        let (u2, s2) = try open("s2")
        defer {
            s1.close(); s2.close(); cleanup(u1); cleanup(u2)
            try? FileManager.default.removeItem(at: dir)
        }

        // ---- Rig: one shared root R, two independent information spaces S1 / S2 ----
        try Data("V1".utf8).write(to: doc)
        _ = try s1.settleWorkRootContents(rootID: "work", rootURL: shared)
        let a1 = try mkSettlement(s1, stateID: "A1", value: "v1")
        _ = try s2.settleWorkRootContents(rootID: "work", rootURL: shared)
        let a2 = try mkSettlement(s2, stateID: "A2", value: "v1")
        print("ARM_SETUP s1=\(a1) s2=\(a2) shared_root=\(shared.path)")
        print("ARM_SETUP " + (try accountDump(s1, "S1")))
        print("ARM_SETUP " + (try accountDump(s2, "S2")))

        // ---- Arm A: change source, S1 rescan. Positive control; no refusal voids the round ----
        try Data("V2".utf8).write(to: doc)
        let r1 = try s1.settleWorkRootContents(rootID: "work", rootURL: shared)
        let aOutcome = admitOutcome(s1, a1)
        XCTAssertTrue(
            aOutcome.hasPrefix("ADMITTED") && !aOutcome.hasSuffix("notices=[]"),
            "A 臂阳性对照失败：S1 重扫后未见失效风险通知，探针是瞎的，B/C 读数不算数")
        print("ARM_A \(aOutcome) validity=\(try s1.settlementValidity(a1)) "
            + "changed=\(r1.changed) removed=\(r1.removed) "
            + "invalidatedSettlements=\(r1.invalidatedSettlements)")
        print("ARM_A " + (try accountDump(s1, "S1")))

        // ---- Arm B: the round's only real unknown. S2 has not rescanned yet ----
        // From here to arm C, no root-touching API may be called on s2.
        let bOutcome = admitOutcome(s2, a2)
        let bValidity = try s2.settlementValidity(a2)
        let bRootsVisible = try s2.listRoots().map { "\($0.rootID):\($0.status)" }
        let bScannedInAccount = observe(u2, "SELECT last_scanned_at FROM roots WHERE root_id='work';")
        let bDigestInAccount = observe(
            u2, "SELECT content_sha256 FROM file_contents WHERE root_id='work' AND relative_path='doc.txt';")
        print("ARM_B \(bOutcome) validity=\(bValidity) "
            + "readonly_roots_visible=\(bRootsVisible.joined(separator: ",")) "
            + "account_last_scanned_at=\(bScannedInAccount ?? "nil") "
            + "account_digest=\(bDigestInAccount?.prefix(12) ?? "nil")")
        print("ARM_B " + (try accountDump(s2, "S2")))
        // Observer reads truth separately (not via S2): the root's digest, to judge staleness.
        let truthDigest = SnapshotContract.sha256Hex(try Data(contentsOf: doc))
        print("ARM_B truth_digest=\(truthDigest.prefix(12)) "
            + "account_matches_truth=\(bDigestInAccount == truthDigest)")

        // ---- Arm C: S2 rescan ----
        let r2 = try s2.settleWorkRootContents(rootID: "work", rootURL: shared)
        let cOutcome = admitOutcome(s2, a2)
        print("ARM_C \(cOutcome) validity=\(try s2.settlementValidity(a2)) "
            + "changed=\(r2.changed) removed=\(r2.removed) "
            + "invalidatedSettlements=\(r2.invalidatedSettlements)")
        print("ARM_C " + (try accountDump(s2, "S2")))

        // ---- Arm D: rig check. Shared row count across both DBs should be 0 ----
        let ids1 = Set(observeAll(u1, "SELECT settlement_id FROM settlements;"))
        let ids2 = Set(observeAll(u2, "SELECT settlement_id FROM settlements;"))
        let sharedRows = ids1.intersection(ids2).count
        print("ARM_D shared_settlement_rows=\(sharedRows) s1_rows=\(ids1.count) s2_rows=\(ids2.count)")
        print("ARM_D " + (try accountDump(s1, "S1")))
        print("ARM_D " + (try accountDump(s2, "S2")))
        XCTAssertEqual(sharedRows, 0, "两库有共享结算行，说明这不是两个空间，本轮设计不成立")
    }
}

