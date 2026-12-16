import XCTest
@testable import VeriCarryRuntimeContract

/// The one-time adoption of the pre-rename local profile.
///
/// Every case states the rule it locks: nothing is overwritten, nothing is
/// deleted, the authoritative database is only adopted when the managed root
/// has none, and the run is recorded so it happens at most once.
final class LegacyProfileAdoptionTests: XCTestCase {

    private let fm = FileManager.default
    private var scratch: URL!
    private var managed: URL!
    private var legacy: URL!

    override func setUpWithError() throws {
        scratch = fm.temporaryDirectory
            .appendingPathComponent("legacy-profile-\(UUID().uuidString)", isDirectory: true)
        managed = scratch.appendingPathComponent(".vericarry", isDirectory: true)
        legacy = scratch.appendingPathComponent(".simigo", isDirectory: true)
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: scratch)
    }

    @discardableResult
    private func adopt() -> LegacyProfileAdoptionReport {
        LegacyProfileAdoption.adopt(
            managedRoot: managed,
            legacyRoot: legacy,
            currentDatabaseName: "vericarry.sqlite3")
    }

    private func writeLegacy(_ name: String, _ bytes: String) throws {
        try Data(bytes.utf8).write(to: legacy.appendingPathComponent(name))
    }

    // MARK: the happy path

    func testAdoptsTheLegacyRootAndRenamesTheDatabase() throws {
        try writeLegacy("simigo.sqlite3", "legacy-db")
        try writeLegacy("config.json", "{}")
        try fm.createDirectory(
            at: legacy.appendingPathComponent("bin", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("engine".utf8).write(
            to: legacy.appendingPathComponent("bin/llama-server"))

        let report = adopt()

        XCTAssertEqual(report.decision, .adopted)
        XCTAssertEqual(report.reason, "adopted")
        XCTAssertEqual(report.renamedDatabase, "vericarry.sqlite3")
        XCTAssertTrue(
            fm.fileExists(atPath: managed.appendingPathComponent("vericarry.sqlite3").path),
            "the authoritative database must carry the current name")
        XCTAssertFalse(
            fm.fileExists(atPath: legacy.appendingPathComponent("simigo.sqlite3").path),
            "the legacy database must not stay behind")
        XCTAssertTrue(
            fm.fileExists(atPath: managed.appendingPathComponent("config.json").path))
        XCTAssertTrue(
            fm.fileExists(
                atPath: managed.appendingPathComponent("bin/llama-server").path),
            "the engine tree must travel with the profile")
    }

    func testWritesAReceiptThatMakesTheAdoptionHappenOnce() throws {
        try writeLegacy("simigo.sqlite3", "legacy-db")

        let first = adopt()
        XCTAssertEqual(first.decision, .adopted)
        let receiptPath = try XCTUnwrap(first.receiptPath)
        XCTAssertTrue(fm.fileExists(atPath: receiptPath))
        let receipt = try Data(contentsOf: URL(fileURLWithPath: receiptPath))
        let decoded = try JSONDecoder().decode(LegacyProfileAdoptionReport.self, from: receipt)
        XCTAssertEqual(decoded.decision, .adopted)
        XCTAssertEqual(decoded.renamedDatabase, "vericarry.sqlite3")

        // A second run must not touch anything again.
        let second = adopt()
        XCTAssertEqual(second.decision, .skipped)
        XCTAssertEqual(second.reason, "already-adopted")
        XCTAssertTrue(second.movedItems.isEmpty)
    }

    // MARK: the fail-closed paths

    func testNeverOverwritesAnAuthoritativeManagedRoot() throws {
        try fm.createDirectory(at: managed, withIntermediateDirectories: true)
        try Data("live-db".utf8).write(
            to: managed.appendingPathComponent("vericarry.sqlite3"))
        try writeLegacy("simigo.sqlite3", "legacy-db")
        try writeLegacy("config.json", "{\"engine\":\"legacy\"}")

        let report = adopt()

        XCTAssertEqual(report.decision, .skipped)
        XCTAssertEqual(report.reason, "managed-root-already-authoritative")
        XCTAssertEqual(
            try String(contentsOf: managed.appendingPathComponent("vericarry.sqlite3"), encoding: .utf8),
            "live-db",
            "the managed root's own database must survive untouched")
        XCTAssertTrue(
            fm.fileExists(atPath: legacy.appendingPathComponent("simigo.sqlite3").path),
            "a second profile must be left where it is")
        XCTAssertFalse(
            fm.fileExists(atPath: managed.appendingPathComponent("config.json").path),
            "a second profile's settings must not be mixed into the live one")
    }

    func testTheSkipDecisionIsRecordedSoTheOperatorCanSeeIt() throws {
        try fm.createDirectory(at: managed, withIntermediateDirectories: true)
        try Data("live-db".utf8).write(
            to: managed.appendingPathComponent("vericarry.sqlite3"))
        try writeLegacy("simigo.sqlite3", "legacy-db")

        let report = adopt()

        XCTAssertEqual(report.reason, "managed-root-already-authoritative")
        let receiptPath = try XCTUnwrap(report.receiptPath)
        let decoded = try JSONDecoder().decode(
            LegacyProfileAdoptionReport.self,
            from: Data(contentsOf: URL(fileURLWithPath: receiptPath)))
        XCTAssertEqual(decoded.decision, .skipped)
        XCTAssertEqual(decoded.reason, "managed-root-already-authoritative")
    }

    func testASkipReceiptDoesNotBlockALaterAdoption() throws {
        try fm.createDirectory(at: managed, withIntermediateDirectories: true)
        try Data("live-db".utf8).write(
            to: managed.appendingPathComponent("vericarry.sqlite3"))
        try writeLegacy("simigo.sqlite3", "legacy-db")
        XCTAssertEqual(adopt().reason, "managed-root-already-authoritative")

        // The managed root's database is gone: the legacy profile is the
        // profile now, and the receipt from the earlier skip must not block
        // the adoption.
        try fm.removeItem(at: managed.appendingPathComponent("vericarry.sqlite3"))
        let second = adopt()
        XCTAssertEqual(second.decision, .adopted)
        XCTAssertTrue(
            fm.fileExists(atPath: managed.appendingPathComponent("vericarry.sqlite3").path))
    }

    func testSkipsWhenThereIsNoLegacyRoot() throws {
        try fm.removeItem(at: legacy)
        let report = adopt()
        XCTAssertEqual(report.decision, .skipped)
        XCTAssertEqual(report.reason, "no-legacy-root")
    }

    func testSkipsWhenTheLegacyRootHasNoDatabase() throws {
        try writeLegacy("config.json", "{}")
        let report = adopt()
        XCTAssertEqual(report.decision, .skipped)
        XCTAssertEqual(report.reason, "no-legacy-database")
        XCTAssertFalse(
            fm.fileExists(atPath: managed.appendingPathComponent("config.json").path),
            "a root without an authoritative database is not a profile to adopt")
    }

    // MARK: the details that decide whether the migration is safe

    func testTheLegacyConfigWinsAndTheManagedDefaultIsPreserved() throws {
        try writeLegacy("simigo.sqlite3", "legacy-db")
        try writeLegacy("config.json", "{\"engine\":\"legacy\"}")
        try fm.createDirectory(at: managed, withIntermediateDirectories: true)
        try Data("{\"engine\":\"default\"}".utf8).write(
            to: managed.appendingPathComponent("config.json"))

        let report = adopt()

        XCTAssertEqual(report.decision, .adopted)
        let adopted = try String(
            contentsOf: managed.appendingPathComponent("config.json"), encoding: .utf8)
        XCTAssertTrue(adopted.contains("legacy"),
                      "the operator's real settings must be the ones that survive")
        let preserved = try XCTUnwrap(report.preservedFiles.first)
        XCTAssertTrue(preserved.contains("pre-adoption"))
        XCTAssertTrue(fm.fileExists(atPath: preserved),
                      "the managed root's own config must be preserved, not deleted")
    }

    func testTheWALSidecarTravelsWithTheDatabase() throws {
        try writeLegacy("simigo.sqlite3", "legacy-db")
        try writeLegacy("simigo.sqlite3-wal", "wal")
        try writeLegacy("simigo.sqlite3-shm", "shm")

        let report = adopt()

        XCTAssertEqual(report.decision, .adopted)
        XCTAssertTrue(
            fm.fileExists(atPath: managed.appendingPathComponent("vericarry.sqlite3-wal").path),
            "a WAL whose name does not match its database loses the unflushed turns")
        XCTAssertTrue(
            fm.fileExists(atPath: managed.appendingPathComponent("vericarry.sqlite3-shm").path))
    }

    func testAnIsolatedRootNeverReachesIntoTheRealProfile() {
        XCTAssertNil(
            LegacyProfileAdoption.legacyRoot(env: ["VERICARRY_HOME": "/tmp/isolated"]),
            "an isolated root must not adopt the operator's real profile")
        XCTAssertNotNil(LegacyProfileAdoption.legacyRoot(env: [:]))
    }

    func testATestHostNeverReachesIntoTheRealProfile() {
        XCTAssertNil(
            LegacyProfileAdoption.legacyRoot(
                env: ["XCTestConfigurationFilePath": "/tmp/xctest-configuration"]),
            "a test host must not adopt the operator's real profile")
    }

    // MARK: the Application Support container

    func testAdoptsTheLegacyApplicationSupportContainer() throws {
        let base = scratch.appendingPathComponent("Application Support", isDirectory: true)
        let current = base.appendingPathComponent("VeriCarry", isDirectory: true)
        let legacyContainer = base.appendingPathComponent("SimiGo", isDirectory: true)
        try fm.createDirectory(
            at: legacyContainer.appendingPathComponent("StateGraph", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("{}".utf8).write(
            to: legacyContainer.appendingPathComponent("StateGraph/reference-graph-v1.json"))
        // The current container already has its own StateGraph directory; the
        // file inside it is what has to travel.
        try fm.createDirectory(
            at: current.appendingPathComponent("StateGraph", isDirectory: true),
            withIntermediateDirectories: true)

        let moved = LegacyProfileAdoption.adoptApplicationSupport(
            currentDirectory: current, legacyDirectory: legacyContainer)

        XCTAssertEqual(moved, ["StateGraph/reference-graph-v1.json"])
        XCTAssertTrue(
            fm.fileExists(
                atPath: current.appendingPathComponent("StateGraph/reference-graph-v1.json").path),
            "the legacy JSON graph must reach the current container")
    }

    func testTheCurrentApplicationSupportContainerIsNeverOverwritten() throws {
        let base = scratch.appendingPathComponent("Application Support", isDirectory: true)
        let current = base.appendingPathComponent("VeriCarry", isDirectory: true)
        let legacyContainer = base.appendingPathComponent("SimiGo", isDirectory: true)
        try fm.createDirectory(
            at: legacyContainer.appendingPathComponent("StateGraph", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("legacy".utf8).write(
            to: legacyContainer.appendingPathComponent("StateGraph/reference-graph-v1.json"))
        try fm.createDirectory(
            at: current.appendingPathComponent("StateGraph", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("current".utf8).write(
            to: current.appendingPathComponent("StateGraph/reference-graph-v1.json"))

        let moved = LegacyProfileAdoption.adoptApplicationSupport(
            currentDirectory: current, legacyDirectory: legacyContainer)

        XCTAssertTrue(moved.isEmpty)
        XCTAssertEqual(
            try String(
                contentsOf: current.appendingPathComponent("StateGraph/reference-graph-v1.json"),
                encoding: .utf8),
            "current",
            "the current container's own file must survive")
    }
}
