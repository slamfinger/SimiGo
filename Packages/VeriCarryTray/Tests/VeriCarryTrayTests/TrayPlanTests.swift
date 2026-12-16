import Foundation
import XCTest
import VeriCarryHTTPServer
@testable import VeriCarryTray

/// The tray hands out one address: the root the host took. A second resolution path
/// would be a second answer waiting to disagree with the host's.
final class TrayPlanTests: XCTestCase {

    func testPlanTakesThePortTheConfigDeclares() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig(in: root, port: 8123)

        let plan = TrayPlan.resolved(environment: ["VERICARRY_HOME": root.path])

        XCTAssertEqual(plan.port, 8123)
        XCTAssertEqual(plan.baseURL, "http://127.0.0.1:8123")
        XCTAssertEqual(plan.healthURL, "http://127.0.0.1:8123/health")
    }

    /// LAN mode binds TLS on every interface: the loopback address the tray
    /// hands out and the URL it probes both have to follow the scheme.
    func testLANModeMovesTheAddressAndTheHealthProbeToHTTPS() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig(in: root, port: 8123, listenMode: "lan")

        let plan = TrayPlan.resolved(environment: ["VERICARRY_HOME": root.path])

        XCTAssertEqual(plan.listenMode, .lan)
        XCTAssertEqual(plan.baseURL, "https://127.0.0.1:8123")
        XCTAssertEqual(plan.healthURL, "https://127.0.0.1:8123/health")
    }

    /// An unreadable file falls back to the product default, not to port 0: a
    /// tray pointing an agent at `:0` is worse than the address a fresh install
    /// uses.
    func testUnreadableConfigFallsBackToTheProductDefault() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("{ not json".utf8).write(to: root.appendingPathComponent("config.json"))

        let plan = TrayPlan.resolved(environment: ["VERICARRY_HOME": root.path])

        // The product default the app installs with.
        XCTAssertEqual(plan.port, 8000)
    }

    // MARK: - Fixtures

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tray-plan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func writeConfig(in root: URL, port: Int, listenMode: String? = nil) throws {
        var settings: [String: Any] = ["APIPort": "\(port)"]
        if let listenMode { settings["APIListenMode"] = listenMode }
        let document: [String: Any] = ["version": 3, "settings": settings]
        try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted])
            .write(to: root.appendingPathComponent("config.json"))
    }
}
