import Foundation
import XCTest
@testable import SimiGoBridge

final class BridgeTests: XCTestCase {
    var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-tests-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "hello world\nsecond line\n".write(
            to: root.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func config(read: Bool = true, write: Bool = false, execute: Bool = false,
                codex: Bool = false) -> BridgeConfig {
        var config = BridgeConfig()
        config.authToken = "test-token"
        config.connectorSecret = "connector-secret"
        config.enableCodexTasks = codex
        config.toolProfile = "full"
        config.grants = [Grant(path: root.path, read: read, write: write, execute: execute)]
        return config
    }

    func testConfigParsesFlatKeysAndGrants() {
        let toml = """
        host = "127.0.0.1"
        port = 9001
        auth_token = "abc"
        connector_secret = "def"
        trust_mode = "restricted"
        tool_profile = "delegate"
        enable_codex_tasks = true
        max_file_chars = 1234

        [[grants]]
        path = "/tmp/one"
        name = "one"
        read = true
        write = false
        execute = true
        """
        let parsed = BridgeConfig.parse(toml: toml)
        XCTAssertEqual(9001, parsed.port)
        XCTAssertEqual("abc", parsed.authToken)
        XCTAssertEqual("delegate", parsed.toolProfile)
        XCTAssertTrue(parsed.enableCodexTasks)
        XCTAssertEqual(1234, parsed.maxFileChars)
        XCTAssertEqual(1, parsed.grants.count)
        XCTAssertEqual("/tmp/one", parsed.grants[0].path)
        XCTAssertEqual("one", parsed.grants[0].name)
        XCTAssertTrue(parsed.grants[0].execute)
    }

    func testReadInsideGrantAndTruncation() throws {
        let toolbox = Toolbox(config: config())
        let text = try toolbox.call(name: "read_file", arguments: [
            "path": root.appendingPathComponent("note.txt").path, "max_chars": 5,
        ])
        XCTAssertTrue(text.contains("\"truncated\":true"))
        XCTAssertTrue(text.contains("hello"))
    }

    func testReadOutsideGrantIsRefused() {
        let toolbox = Toolbox(config: config())
        XCTAssertThrowsError(try toolbox.call(name: "read_file", arguments: ["path": "/etc/hosts"]))
    }

    func testSymlinkEscapeIsRefused() throws {
        let link = root.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/etc"))
        let toolbox = Toolbox(config: config())
        XCTAssertThrowsError(try toolbox.call(name: "read_file", arguments: ["path": link.appendingPathComponent("hosts").path]))
    }

    func testWriteNeedsWriteGrant() throws {
        let target = root.appendingPathComponent("out.txt").path
        XCTAssertThrowsError(try Toolbox(config: config()).call(
            name: "write_file", arguments: ["path": target, "content": "x"]
        ))
        let written = try Toolbox(config: config(write: true)).call(
            name: "write_file", arguments: ["path": target, "content": "x"]
        )
        XCTAssertTrue(written.contains("\"written\":true"))
    }

    func testSearchFindsTextInsideGrant() throws {
        let result = try Toolbox(config: config()).call(
            name: "search_files", arguments: ["query": "second line"]
        )
        XCTAssertTrue(result.contains("note.txt:2:"))
    }

    func testSensitiveNamesAreRefusedEvenInsideGrant() throws {
        let secret = root.appendingPathComponent(".env")
        try "TOKEN=1".write(to: secret, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try Toolbox(config: config()).call(
            name: "read_file", arguments: ["path": secret.path]
        ))
    }

    func testToolsListHidesDelegateUntilEnabled() {
        let off = Toolbox(config: config()).definitions().compactMap { $0["name"] as? String }
        XCTAssertFalse(off.contains("codex_delegate"))
        let on = Toolbox(config: config(codex: true)).definitions().compactMap { $0["name"] as? String }
        XCTAssertTrue(on.contains("codex_delegate"))
    }

    func testDelegateProfileHidesFileTools() {
        var config = self.config(codex: true)
        config.toolProfile = "delegate"
        let names = Toolbox(config: config).definitions().compactMap { $0["name"] as? String }
        XCTAssertEqual(["bridge_status", "codex_delegate"], names)
    }

    func testBearerAndConnectorSecretAuthentication() throws {
        let bridge = Bridge(config: config())
        let body = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
        XCTAssertEqual(401, bridge.handle(method: "POST", path: "/mcp", headers: [:], body: body).status)
        XCTAssertEqual(401, bridge.handle(
            method: "POST", path: "/mcp",
            headers: ["authorization": "Bearer wrong"], body: body
        ).status)
        XCTAssertEqual(200, bridge.handle(
            method: "POST", path: "/mcp",
            headers: ["authorization": "Bearer test-token"], body: body
        ).status)
        XCTAssertEqual(200, bridge.handle(
            method: "POST", path: "/mcp/connector-secret", headers: [:], body: body
        ).status)
    }

    func testMcpInitializeAndToolCall() throws {
        let bridge = Bridge(config: config())
        let headers = ["authorization": "Bearer test-token"]
        let initialize = Data(#"""
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}
        """#.utf8)
        let response = bridge.handle(method: "POST", path: "/mcp", headers: headers, body: initialize)
        let object = try JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        let result = object?["result"] as? [String: Any]
        XCTAssertEqual("simigo-bridge", (result?["serverInfo"] as? [String: Any])?["name"] as? String)

        let call = Data(#"""
        {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"bridge_status","arguments":{}}}
        """#.utf8)
        let called = bridge.handle(method: "POST", path: "/mcp", headers: headers, body: call)
        let calledObject = try JSONSerialization.jsonObject(with: called.body) as? [String: Any]
        let content = ((calledObject?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first
        XCTAssertTrue((content?["text"] as? String ?? "").contains("\"status\":\"ok\""))
    }
}
