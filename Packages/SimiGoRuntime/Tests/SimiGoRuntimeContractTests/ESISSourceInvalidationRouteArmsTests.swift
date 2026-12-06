import Darwin
import Foundation
import SQLite3
import XCTest

@testable import SimiGoRuntimeContract

/// Invalidation path · seed and expansion.
/// Pre-reg: ES-IS-research/docs/research/EXPERIMENT_INVALIDATION_ROUTES_PREREG_V0.1_20261116.md
///
/// Asks: where does the closure's **kindling** come from when a source changes. The CTE in
/// `affectedClosure` seeds from `settlement_bindings ⋈ external_files`; only recursion walks
/// `dependency_edges` (`ESISDatabase.swift:11236`). But `PAPER_S4_MECHANISM:51` says
/// "only if it has a dependency edge"; the two cannot both hold.
///
/// **Discipline: where we assert, where we only print**
///   Rig checks carry hard assertions: F must have zero dependency edges, E zero bindings. This
///   is not the question but the foundation: if F really has an edge, the "`dependency_edges=0`
///   yet invalidated" observation has another cause and the round is void. R1's validity
///   readings carry **no assertion**, only `ROUTE_*` lines; the verdict is §3, not an assert.
///
/// R2/R3 are two production-code mutations (cut the seed / drop recursion) run by one test
/// method; sites and expectations in §2; after revert sha256 must be byte-identical.
///
///     swift test --filter ESISSourceInvalidationRouteArmsTests 2>&1 | grep '^ROUTE_'
final class ESISSourceInvalidationRouteArmsTests: XCTestCase {

    private let identity = SettlementIdentityBinding.Identity(
        model: "route-model", tokenizer: "route-tokenizer")
    private let query = "route facts"

    private struct Fixture {
        let directory: URL
        let dbURL: URL
        let rootURL: URL
        let db: ESISDatabase
    }

    private func makeFixture(_ name: String) throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("simigo-route-\(UUID().uuidString)-\(name)")
        let rootURL = directory.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try Data("V1".utf8).write(to: rootURL.appendingPathComponent("doc.txt"))
        let dbURL = directory.appendingPathComponent("esis.sqlite3")
        let db = try ESISDatabase(url: dbURL)
        try db.runMigrations()
        try db.settleWorkRootContents(rootID: "work", rootURL: rootURL)
        return Fixture(directory: directory, dbURL: dbURL,
                       rootURL: rootURL.resolvingSymlinksInPath(), db: db)
    }

    private func cleanup(_ f: Fixture) {
        f.db.close()
        try? FileManager.default.removeItem(at: f.directory)
    }

    /// Observer reading: bypass the DB under test and open its sqlite file to count rows.
    private func observeCount(_ url: URL, _ sql: String) -> Int {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let handle else { return -1 }
        defer { sqlite3_close(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return -1
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    // Three gauges, because v1 mixed two things into one and went red three times on the spot:
    //   out-edges ≠ in-edges: F is consumed by E, so F has 1 **in-edge**, but depends on nothing.
    //     "F has no deps yet was invalidated" must count out-edges.
    //   all bindings ≠ file bindings: consumption writes `consumer.*` binding rows for derived
    //     settlements whose `source_file_id` is empty, missing the seed JOIN in `affectedClosure`.
    //     "Directly bound file" needs exactly the seed's predicate.

    /// Count of file-binding rows under exactly the `affectedClosure` seed predicate.
    private func fileBindings(_ f: Fixture, _ id: String) -> Int {
        observeCount(f.dbURL, """
        SELECT COUNT(*) FROM settlement_bindings b
          JOIN external_files e ON e.file_id=b.source_file_id AND e.root_id=b.source_root_id
         WHERE b.settlement_id='\(id)' AND b.source_root_id='work';
        """)
    }

    /// All binding rows (including non-file `consumer.*` bindings), to explain the difference.
    private func allBindings(_ f: Fixture, _ id: String) -> Int {
        observeCount(f.dbURL,
            "SELECT COUNT(*) FROM settlement_bindings WHERE settlement_id='\(id)';")
    }

    /// Out-edges: what this settlement depends on.
    private func outEdges(_ f: Fixture, _ id: String) -> Int {
        observeCount(f.dbURL,
            "SELECT COUNT(*) FROM dependency_edges WHERE from_settlement='\(id)';")
    }

    /// In-edges: what depends on this settlement.
    private func inEdges(_ f: Fixture, _ id: String) -> Int {
        observeCount(f.dbURL,
            "SELECT COUNT(*) FROM dependency_edges WHERE to_settlement='\(id)';")
    }

    @discardableResult
    private func makeNative(_ f: Fixture, state: String, linkFile: Bool) throws -> String {
        try f.db.recordExecutionState(
            id: state, parentID: nil, modelIdentity: identity.model, position: 0,
            continuationID: UUID().uuidString, anchor: "anchor-\(state)",
            lifecycle: "active", createdAt: Date())
        let settled = try SettlementAuthority.authorize(
            generatedText: "alpha beta gamma",
            contractJSON: InformationLoop.chatResultContractJSON,
            verifiedBindings: [:])
        let id = try f.db.recordNativeSettlement(settled, stateID: state)
        if linkFile {
            try f.db.linkSettlementToExternalFile(
                settlementID: id, binding: "content",
                rootID: "work", relativePath: "doc.txt")
        }
        return id
    }

    private func declare(_ f: Fixture, settlement: String) throws {
        try f.db.declareSettlementReuseContract(
            settlementID: settlement,
            contractID: SettlementConsumption.Contract.contractID,
            demandClass: SettlementConsumption.Contract.demandClass,
            contractVersion: SettlementConsumption.Contract.version,
            query: query,
            rootIDs: ["work"],
            extractField: SettlementConsumption.Contract.defaultExtractField)
    }

    /// Consume upstream with zero model calls, returning the derived id (edges come from here).
    private func consume(_ f: Fixture, source: String, state: String) throws -> String {
        let outcome = try SettlementConsumption.consume(db: f.db, request: .init(
            sourceSettlementID: source,
            consumerStateID: state,
            consumerModelIdentity: identity.model,
            consumerIdentity: identity,
            query: query,
            rootIDs: ["work"]))
        guard case .consumed(let value) = outcome else {
            XCTFail("expected a consumption, got \(outcome)")
            throw SettlementConsumption.Refusal.missingField("outcome")
        }
        return value.consumerSettlementID
    }

    /// Rig + R1: F binds a file directly (zero dependency edges), E depends on F only via a
    /// consume edge, U has neither. Rescan after changing the file; read validity for all three.
    func testSeedAndExpansionRoutes() throws {
        let f = try makeFixture("rescan")
        defer { cleanup(f) }

        let fileID = try makeNative(f, state: "F", linkFile: true)
        try declare(f, settlement: fileID)
        let edgeID = try consume(f, source: fileID, state: "E")
        let unrelatedID = try makeNative(f, state: "U", linkFile: false)

        // ---- Rig check: if it fails the whole round is void — foundation, not the question ----
        XCTAssertEqual(fileBindings(f, fileID), 1, "F 必须直绑文件")
        XCTAssertEqual(outEdges(f, fileID), 0,
                       "F 必须零出边——它不依赖任何东西。否则 §10.2 的观察另有成因，本轮作废")
        XCTAssertEqual(fileBindings(f, edgeID), 0, "E 自身不绑文件")
        XCTAssertEqual(outEdges(f, edgeID), 1, "E 只有一条出边指向 F")
        XCTAssertEqual(fileBindings(f, unrelatedID), 0, "U 不绑文件")
        XCTAssertEqual(outEdges(f, unrelatedID), 0, "U 无出边")
        print("ROUTE_SETUP F=\(fileID) E=\(edgeID) U=\(unrelatedID)")
        print("ROUTE_SETUP file_bindings F/E/U=\(fileBindings(f, fileID))/\(fileBindings(f, edgeID))/\(fileBindings(f, unrelatedID)) "
            + "all_bindings F/E/U=\(allBindings(f, fileID))/\(allBindings(f, edgeID))/\(allBindings(f, unrelatedID))")
        print("ROUTE_SETUP out_edges F/E/U=\(outEdges(f, fileID))/\(outEdges(f, edgeID))/\(outEdges(f, unrelatedID)) "
            + "in_edges F/E/U=\(inEdges(f, fileID))/\(inEdges(f, edgeID))/\(inEdges(f, unrelatedID))")

        // ---- R1: change the file, rescan ----
        try Data("V2".utf8).write(to: f.rootURL.appendingPathComponent("doc.txt"))
        let report = try f.db.settleWorkRootContents(rootID: "work", rootURL: f.rootURL)
        print("ROUTE_R1 changed=\(report.changed) removed=\(report.removed) "
            + "invalidatedSettlements=\(report.invalidatedSettlements)")
        print("ROUTE_R1 validity F=\(try f.db.settlementValidity(fileID)) "
            + "E=\(try f.db.settlementValidity(edgeID)) "
            + "U=\(try f.db.settlementValidity(unrelatedID))")
        print("ROUTE_R1 edges_after total=\(try f.db.count("dependency_edges")) "
            + "out F/E/U=\(outEdges(f, fileID))/\(outEdges(f, edgeID))/\(outEdges(f, unrelatedID)) "
            + "file_bindings F/E/U=\(fileBindings(f, fileID))/\(fileBindings(f, edgeID))/\(fileBindings(f, unrelatedID))")
        print("ROUTE_R1 closure_of_E=\(try f.db.upstreamDependencyClosure(ofSettlement: edgeID))")
    }

    /// Cross-check: same rig, through the public `invalidateSourceFile` entry instead of a rescan.
    /// Both share `affectedClosure`, so readings should match; a mismatch means an unseen path.
    func testInvalidateSourceFileUsesTheSameSeed() throws {
        let f = try makeFixture("direct")
        defer { cleanup(f) }

        let fileID = try makeNative(f, state: "F", linkFile: true)
        try declare(f, settlement: fileID)
        let edgeID = try consume(f, source: fileID, state: "E")
        let unrelatedID = try makeNative(f, state: "U", linkFile: false)
        XCTAssertEqual(fileBindings(f, fileID), 1, "装置检查同 R1")
        XCTAssertEqual(outEdges(f, fileID), 0, "装置检查同 R1：F 零出边")
        XCTAssertEqual(fileBindings(f, edgeID), 0, "装置检查同 R1：E 不绑文件")

        let returned = try f.db.invalidateSourceFile(rootID: "work", relativePath: "doc.txt")
        print("ROUTE_X returned=\(returned.sorted())")
        print("ROUTE_X contains_F=\(returned.contains(fileID)) contains_E=\(returned.contains(edgeID)) "
            + "contains_U=\(returned.contains(unrelatedID))")
        print("ROUTE_X validity F=\(try f.db.settlementValidity(fileID)) "
            + "E=\(try f.db.settlementValidity(edgeID)) "
            + "U=\(try f.db.settlementValidity(unrelatedID))")
    }
}


extension ESISSourceInvalidationRouteArmsTests {
    func testSourceFilesystemErrorsAreCallScopedUnavailableUnlessRefused() {
        // Deletion is no more evidence of changed historical content than a
        // disconnected volume or a cloud placeholder. All reachability failures
        // are returned to this call; none may create a persisted invalidation.
        for code in [
            ENOENT, ENOTDIR, EACCES, EPERM, EIO, ENOTCONN, ETIMEDOUT,
            EHOSTDOWN, EHOSTUNREACH, ENETDOWN, ENODEV, ENXIO,
        ] {
            let error = sourceFilesystemError(
                path: "root/doc.md", code: code, operation: "test-read")
            guard case .sourceReadUnavailable(let path, let actualCode) = error else {
                return XCTFail("errno \(code) must be transient unavailable, got \(error)")
            }
            XCTAssertEqual(path, "root/doc.md")
            XCTAssertEqual(actualCode, code)
        }

        let redirected = sourceFilesystemError(
            path: "root/doc.md", code: ELOOP, operation: "test-open")
        guard case .sql = redirected else {
            return XCTFail("ELOOP/symlink refusal must not be downgraded to unavailable")
        }
    }
}
