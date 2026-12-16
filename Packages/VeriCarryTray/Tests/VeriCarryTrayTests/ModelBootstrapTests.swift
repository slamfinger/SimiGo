import Foundation
import XCTest
@testable import VeriCarryTray

/// The settings windows' model download button runs the host's own installer;
/// these pin the contract with it without touching the real download.
final class ModelBootstrapTests: XCTestCase {
    #if !os(Windows)
    func testDownloadRunsTheServersInstallerAndReturnsTheModelPath() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try writeFakeServer(
            in: root,
            body: """
            test "$1" = "--install-model" || exit 9
            test "$2" = "https://example.invalid/tiny.gguf" || exit 8
            mkdir -p "$VERICARRY_HOME/models"
            printf 'GGUF' > "$VERICARRY_HOME/models/tiny.gguf"
            echo "vericarry-server: model installed at $VERICARRY_HOME/models/tiny.gguf"
            """)

        let path = try ModelBootstrap.download(
            url: "https://example.invalid/tiny.gguf",
            serverExecutable: server,
            environment: ["VERICARRY_HOME": root.path, "PATH": "/usr/bin:/bin"])

        XCTAssertEqual(path, root.appendingPathComponent("models/tiny.gguf").path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    func testDownloadFailureCarriesTheServersOwnMessage() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try writeFakeServer(
            in: root,
            body: """
            echo "curl failed with status 22: HTTP 404" >&2
            exit 3
            """)

        XCTAssertThrowsError(try ModelBootstrap.download(
            url: "https://example.invalid/tiny.gguf",
            serverExecutable: server,
            environment: ["VERICARRY_HOME": root.path, "PATH": "/usr/bin:/bin"])
        ) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("3"), message)
            XCTAssertTrue(message.contains("HTTP 404"), message)
        }
    }

    func testNonGGUFURLIsRefusedBeforeLaunchingTheServer() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = root.appendingPathComponent("does-not-exist")

        XCTAssertThrowsError(try ModelBootstrap.download(
            url: "https://example.invalid/page.html",
            serverExecutable: server,
            environment: ["VERICARRY_HOME": root.path])
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains(".gguf"),
                          error.localizedDescription)
        }
    }
    #endif

    private func makeRoot() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("model-bootstrap-\(UUID().uuidString)", isDirectory: true)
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
