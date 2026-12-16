import Foundation
import XCTest

@testable import VeriCarryRuntimeContract

/// Issue #388: a four-digit question injected 5,617 B of an unrelated PDF
/// object stream. Lexical matching is a candidate generator, not an admission
/// decision: `4021` appears in every PDF as an object number, so a twelve-term
/// question must not treat that one shared term as evidence of relevance.
final class RetrievalRelevanceGateTests: XCTestCase {
    private var scratch: [URL] = []

    override func tearDown() {
        for url in scratch {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(
                    at: URL(fileURLWithPath: url.path + suffix))
            }
        }
        scratch = []
        super.tearDown()
    }

    private func open() throws -> (URL, ESISDatabase) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-gate-\(UUID().uuidString).sqlite3")
        scratch.append(url)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        return (url, db)
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-gate-root-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        return root.resolvingSymlinksInPath()
    }

    private func write(_ text: String, to root: URL, name: String) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(name))
    }

    private func resolve(
        _ loop: InformationLoop, query: String
    ) throws -> InformationLoop.Resolution {
        try loop.resolve(.init(
            sessionID: "s-gate", clientIdentityID: nil,
            query: query, rootIDs: ["work"], includeRoots: true,
            includeChat: false, chatSessionIDs: [], limit: 20))
    }

    func testASingleSharedTermDoesNotAdmitAPDFObjectLine() throws {
        let (url, db) = try open()
        let root = try makeRoot()
        defer {
            db.close()
            try? FileManager.default.removeItem(at: root)
            _ = url
        }
        // The shape that fooled the old ranking: an xref dump. `4021` is an
        // object number here, not the number the question asked to remember.
        try write("""
        000040206 65535 f
        00014017 65535 f
        4021 0 obj
        << /Type /Page >>
        endobj
        """, to: root, name: "trace.pdf")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)

        let loop = InformationLoop(database: db)
        let resolution = try resolve(loop, query: "记住数字 4021。只回答：记住了")

        XCTAssertTrue(
            resolution.hits.isEmpty,
            "one term out of twelve must not admit an unrelated line")
        XCTAssertEqual(
            resolution.emptyReason, "below_score_threshold",
            "the reading must say the candidates were refused, not that none existed")
        XCTAssertEqual(loop.contextBlock(resolution), "")
    }

    func testTwoSharedTermsStillAdmitTheLine() throws {
        let (url, db) = try open()
        let root = try makeRoot()
        defer {
            db.close()
            try? FileManager.default.removeItem(at: root)
            _ = url
        }
        try write("记住数字 4021。只回答：记住了", to: root, name: "fact.md")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)

        let loop = InformationLoop(database: db)
        let resolution = try resolve(loop, query: "记住数字 4021。只回答：记住了")

        XCTAssertEqual(resolution.hits.count, 1)
        XCTAssertTrue(loop.contextBlock(resolution).contains("4021"))
    }

    func testAOneTermQuestionKeepsTheOneTermFloor() throws {
        let (url, db) = try open()
        let root = try makeRoot()
        defer {
            db.close()
            try? FileManager.default.removeItem(at: root)
            _ = url
        }
        try write("contract amount 4021", to: root, name: "amount.md")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)

        let loop = InformationLoop(database: db)
        let resolution = try resolve(loop, query: "4021")

        XCTAssertEqual(
            resolution.hits.count, 1,
            "a question that offers one term has nothing else to corroborate it")
    }
}
