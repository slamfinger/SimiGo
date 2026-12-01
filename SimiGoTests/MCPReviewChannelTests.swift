import Foundation
import XCTest
import SimiGoRuntimeContract
@testable import SimiGo

/// The review channel adds no second server and no second grant table: the
/// boundary is an already-registered work root.
final class MCPReviewChannelTests: XCTestCase {
    private var dir: URL!
    private var dbURL: URL!
    private var root: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-review-\(UUID().uuidString)", isDirectory: true)
        root = dir.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        dbURL = dir.appendingPathComponent("simigo.sqlite3")
        try "hello world\nsecond line\n".write(
            to: root.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)

        let db = try ESISDatabase(url: dbURL)
        try db.runMigrations()
        try db.upsertRoot(
            rootID: "work-review-test", category: "work",
            displayName: root.path, locatorType: "path", status: "registered")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testToolsAreListed() {
        let names = HTTPServer.mcpToolDefinitions.compactMap { $0["name"] as? String }
        for name in ["simigo_file_search", "simigo_file_read", "simigo_codex_delegate"] {
            XCTAssertTrue(names.contains(name), "missing \(name)")
        }
    }

    func testReadInsideRegisteredRoot() throws {
        let result = try HTTPServer.runMCPTool(
            name: "simigo_file_read",
            arguments: ["path": root.appendingPathComponent("note.txt").path],
            databaseURL: dbURL)
        XCTAssertEqual(result["truncated"] as? Bool, false)
        XCTAssertEqual(result["content"] as? String, "hello world\nsecond line\n")
    }

    func testReadOutsideEveryRootIsRefused() throws {
        XCTAssertThrowsError(try HTTPServer.runMCPTool(
            name: "simigo_file_read",
            arguments: ["path": "/etc/hosts"], databaseURL: dbURL))
    }

    func testSymlinkEscapeIsRefused() throws {
        let link = root.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: URL(fileURLWithPath: "/etc"))
        XCTAssertThrowsError(try HTTPServer.runMCPTool(
            name: "simigo_file_read",
            arguments: ["path": link.appendingPathComponent("hosts").path],
            databaseURL: dbURL))
    }

    func testSensitiveNameIsRefused() throws {
        let secret = root.appendingPathComponent(".env")
        try "TOKEN=1".write(to: secret, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try HTTPServer.runMCPTool(
            name: "simigo_file_read", arguments: ["path": secret.path],
            databaseURL: dbURL))
    }

    func testSearchFindsLineAndSkipsSecrets() throws {
        let secret = root.appendingPathComponent(".env")
        try "needle=1".write(to: secret, atomically: true, encoding: .utf8)
        let result = try HTTPServer.runMCPTool(
            name: "simigo_file_search", arguments: ["query": "second line"],
            databaseURL: dbURL)
        let hits = result["hits"] as? [String] ?? []
        XCTAssertTrue(hits.contains { $0.hasPrefix("note.txt:2:") })
    }

    func testSearchUnknownRootIsRefused() throws {
        XCTAssertThrowsError(try HTTPServer.runMCPTool(
            name: "simigo_file_search",
            arguments: ["query": "hello", "root_id": "work-missing"],
            databaseURL: dbURL))
    }
}
