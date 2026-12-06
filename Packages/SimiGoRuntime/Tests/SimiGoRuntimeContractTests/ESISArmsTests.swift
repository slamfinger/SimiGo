import Foundation
import XCTest
@testable import SimiGoRuntimeContract

/// The two divergence arms the paper skeleton §3 calls for, run on the product path:
/// Arm A — direct reuse (zero calls, no settlement born, only a reuse event written);
/// Arm B — naive key-cache baseline; returns stale under the same upstream change, silently.
/// Both arms print one reading line for the research record to cite.
final class ESISArmsTests: XCTestCase {

    private let identity = SettlementIdentityBinding.Identity(
        model: "arm-model", tokenizer: "arm-tokenizer")

    private func tempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("simigo-arms-\(UUID().uuidString)-\(name).sqlite3")
    }

    private func cleanup(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(
                at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("simigo-arms-root-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.resolvingSymlinksInPath()
    }

    /// Arm A: a second ask on the same demand takes direct reuse, zero calls, no new settlement,
    /// exec state or consumption row — only the reuse event carries the distinction.
    func testArmAReadOnlyReuseWritesEventAndNoSettlement() throws {
        let url = tempURL("arm-a")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        defer { db.close() }
        try db.runMigrations()
        let loop = InformationLoop(database: db)
        let q = "arm a question"

        let first = try loop.resolve(.init(
            sessionID: "s-arm-a", query: q, includeChat: false, limit: 10))
        let turn = try loop.settleTurn(
            generatedText: "arm a answer", resolution: first, stateID: "S-arm-a",
            parentStateID: nil, position: 1, modelIdentity: identity.model,
            identity: identity, sessionID: "s-arm-a", summaryQuery: q)

        let again = try loop.resolve(.init(
            sessionID: "s-arm-a", query: q, includeChat: false, limit: 10))
        XCTAssertEqual(again.demandID, first.demandID, "same basis, same demand")
        let reuse = try XCTUnwrap(loop.reusableAnswer(
            sessionID: "s-arm-a", query: q,
            expectedDemandID: again.demandID, identity: identity))
        XCTAssertEqual(reuse.text, "arm a answer")

        let before = (settlements: try db.count("settlements"),
                      states: try db.count("execution_states"),
                      consumptions: try db.count("settlement_consumptions"))
        _ = try db.recordInformationReuse(
            sourceSettlementID: reuse.settlementID,
            sourceStateID: reuse.sourceStateID,
            demandID: reuse.demandID,
            sessionID: "s-arm-a", query: q)
        let after = (settlements: try db.count("settlements"),
                     states: try db.count("execution_states"),
                     consumptions: try db.count("settlement_consumptions"))
        XCTAssertEqual(after.settlements, before.settlements)
        XCTAssertEqual(after.states, before.states)
        XCTAssertEqual(after.consumptions, before.consumptions)

        let event = try XCTUnwrap(db.informationReuseEvent(demandID: reuse.demandID))
        XCTAssertEqual(event.modelCalls, 0)
        XCTAssertEqual(try db.count("information_reuse_events"), 1)
        print("ARM_A reuse_hit=1 model_calls=0 settlements_delta=0 "
            + "states_delta=0 consumptions_delta=0 source=\(turn.settlementID.prefix(8))")
    }

    /// Arm B: same query, same upstream change. The naive cache hits stale 5.6; the product path
    /// creates a new demand, reads 7.2, and marks the old retrieval and answer settlements invalid.
    func testArmBNaiveKeyCacheIsSilentlyStaleWhereProductInvalidates() throws {
        let url = tempURL("arm-b")
        let root = try makeRoot()
        defer {
            cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        let db = try ESISDatabase(url: url)
        defer { db.close() }
        try db.runMigrations()
        let loop = InformationLoop(database: db)
        let file = root.appendingPathComponent("doc.txt")

        try Data("alpha distance 5.6m".utf8).write(to: file)
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)

        // Naive baseline: keyed by query text; hits forever after the first "call".
        var naiveCache: [String: String] = [:]
        func naiveAnswer(_ query: String) throws -> String {
            if let cached = naiveCache[query] { return cached }
            let text = try String(contentsOf: file, encoding: .utf8)
            naiveCache[query] = text
            return text
        }
        XCTAssertTrue(try naiveAnswer("alpha").contains("5.6"))

        let first = try loop.resolve(.init(
            query: "alpha", includeChat: false, limit: 10))
        XCTAssertTrue(first.hits.contains { $0.lineText.contains("5.6") })
        let answer = try loop.settleTurn(
            generatedText: "alpha distance is 5.6m", resolution: first,
            stateID: "S-alpha", parentStateID: nil, position: 1,
            modelIdentity: identity.model, identity: identity,
            sessionID: "s-arm-b", summaryQuery: "alpha")

        // Upstream change: value goes from 5.6 to 7.2.
        try Data("alpha distance 7.2m".utf8).write(to: file)
        let scan = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        XCTAssertEqual(scan.changed, 1)
        // Item-scoped bindings invalidate on item re-observation, not at file
        // reconcile: the stale chain flips inside the next resolve that reads
        // the changed bytes.
        XCTAssertEqual(scan.invalidatedSettlements, 0)
        XCTAssertEqual(try db.settlementValidity(first.retrievalSettlementID), "valid")
        XCTAssertEqual(try db.settlementValidity(answer.settlementID), "valid")

        // Naive cache: hit, old value returned, no marks.
        let stale = try naiveAnswer("alpha")
        XCTAssertTrue(stale.contains("5.6"))
        XCTAssertFalse(stale.contains("7.2"))

        // Product: same query lands on a new demand, reads the new value.
        let second = try loop.resolve(.init(
            query: "alpha", includeChat: false, limit: 10))
        XCTAssertNotEqual(second.demandID, first.demandID)
        XCTAssertTrue(second.hits.contains { $0.lineText.contains("7.2") })
        XCTAssertFalse(second.hits.contains { $0.lineText.contains("5.6") },
                       "the invalidated answer's summary must not ride along")
        XCTAssertEqual(try db.settlementValidity(first.retrievalSettlementID), "invalid",
                       "the re-observation invalidates the stale retrieval")
        XCTAssertEqual(try db.settlementValidity(answer.settlementID), "invalid",
                       "and transitively the answer built on it")
        print("ARM_B naive=stale_silent:5.6 product invalidated=2 "
            + "new_demand=\(second.demandID.prefix(8)) fresh=7.2")
    }
}
