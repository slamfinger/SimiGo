import Foundation
import XCTest
@testable import VeriCarryTray

/// The settings windows' engine button runs the host's own installer; these
/// pin the contract with it (argument, return path, failure message) without
/// touching the real download.
final class EngineBootstrapTests: XCTestCase {
    func testDefaultBinaryLivesUnderTheManagedRoot() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("engine-bootstrap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = EngineBootstrap.defaultBinary(environment: ["VERICARRY_HOME": root.path])
        #if os(Windows)
        let expected = root.appendingPathComponent("bin/llama-server.exe").path
        #else
        let expected = root.appendingPathComponent("bin/llama-server").path
        #endif
        XCTAssertEqual(path, expected)
    }

    #if !os(Windows)
    func testInstallRunsTheServersInstallerAndReturnsTheBinary() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try writeFakeServer(
            in: root,
            body: """
            test "$1" = "--install-engine" || exit 9
            mkdir -p "$VERICARRY_HOME/bin"
            printf '#!/bin/sh\\n' > "$VERICARRY_HOME/bin/llama-server"
            chmod +x "$VERICARRY_HOME/bin/llama-server"
            echo "vericarry-server: engine installed at $VERICARRY_HOME/bin/llama-server"
            """)

        let binary = try EngineBootstrap.install(
            serverExecutable: server,
            environment: ["VERICARRY_HOME": root.path, "PATH": "/usr/bin:/bin"])

        XCTAssertEqual(binary, root.appendingPathComponent("bin/llama-server").path)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: binary))
    }

    func testInstallFailureCarriesTheServersOwnMessage() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try writeFakeServer(
            in: root,
            body: """
            echo "engine archive digest mismatch: expected a, got b" >&2
            exit 3
            """)

        XCTAssertThrowsError(try EngineBootstrap.install(
            serverExecutable: server,
            environment: ["VERICARRY_HOME": root.path, "PATH": "/usr/bin:/bin"])
        ) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("3"), message)
            XCTAssertTrue(message.contains("digest mismatch"), message)
        }
    }
    #endif

    private func makeRoot() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("engine-bootstrap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    #if !os(Windows)
    private func writeFakeServer(in root: URL, body: String) throws -> URL {
        let server = root.appendingPathComponent("vericarry-server")
        try ("#!/bin/sh\n" + body + "\n").write(to: server, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: server.path)
        return server
    }
    #endif
}
