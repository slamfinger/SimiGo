import Foundation
import XCTest
@testable import VeriCarryRuntimeContract

/// Two settlements that exclude each other must both stay in the IS and both be searchable. The IS
/// offers only identity and provenance, not a pick: coexistence is pinned, not newest-wins.
final class ConflictingSettlementTests: XCTestCase {

    private var url: URL!
    private var db: ESISDatabase!
    private var loop: InformationLoop!

    private let identity = SettlementIdentityBinding.Identity(
        model: "model-a", tokenizer: "tokenizer-a")
    private let question = "harbor depth"

    override func setUpWithError() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-conflict-\(UUID().uuidString).sqlite3")
        db = try ESISDatabase(url: url)
        loop = InformationLoop(database: db)
        try db.runMigrations()
    }

    override func tearDownWithError() throws {
        db?.close()
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(
                at: URL(fileURLWithPath: url.path + suffix))
        }
        db = nil; loop = nil; url = nil
    }

    @discardableResult
    private func answer(
        _ text: String, session: String, state: String
    ) throws -> (demandID: String, settlementID: String) {
        let resolution = try loop.resolve(.init(
            sessionID: session, query: question, includeChat: false, limit: 10))
        let settlementID = try loop.settleTurn(
            generatedText: text, resolution: resolution, stateID: state,
            parentStateID: nil, position: 0, modelIdentity: identity.model,
            identity: identity, sessionID: session,
            summaryQuery: question).settlementID
        return (resolution.demandID, settlementID)
    }

    func testMutuallyExclusiveSettlementsBothRemainRetrievable() throws {
        let alpha = try answer(
            "harbor depth is five meters", session: "s-alpha", state: "S-alpha")
        let beta = try answer(
            "harbor depth is nine meters", session: "s-beta", state: "S-beta")
        XCTAssertNotEqual(alpha.demandID, beta.demandID)
        XCTAssertNotEqual(alpha.settlementID, beta.settlementID)

        // All four writes present (two retrievals + two answers): one question does not merge rows.
        XCTAssertEqual(try db.count("settlements"), 4)
        XCTAssertEqual(try db.citableSettlementSummaries(sessionID: nil).count, 2)
        XCTAssertEqual(try db.settlementValidity(alpha.settlementID), "valid")
        XCTAssertEqual(try db.settlementValidity(beta.settlementID), "valid")

        // Third-party space search hits both, each with its own settlement:<id> identity.
        let resolution = try loop.resolve(.init(
            sessionID: "s-gamma", query: question, includeChat: false, limit: 10))
        let ids = Set(resolution.itemIDs)
        XCTAssertTrue(ids.contains("settlement:\(alpha.settlementID)"))
        XCTAssertTrue(ids.contains("settlement:\(beta.settlementID)"))
        XCTAssertEqual(resolution.hits.filter { $0.kind == "settlement" }.count, 2)

        // Neither side is promoted to "the answer": s-gamma published no settlement itself.
        XCTAssertNil(try db.answeredDemand(sessionID: "s-gamma", query: question))
    }
}
