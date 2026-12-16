import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import VeriCarryHTTPServer

/// The off-Apple engine install path, driven with a local archive: the pin, the
/// digest refusal, the flattening and the existing-binary short circuit.
/// Nothing here reaches GitHub, so the Windows and Linux lanes stay hermetic.
final class EngineInstallerTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("engine-install-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testPinnedArchiveInstallsTheEngineAndItsSidecars() throws {
        let archive = try makeArchive()
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        let installed = try EngineInstaller.install(
            pin: .init(
                url: archive.absoluteString,
                sha256: try sha256HexOfFile(at: archive)),
            into: bin, staging: root.appendingPathComponent("staging"), force: true)

        XCTAssertEqual(installed.lastPathComponent, EngineInstaller.binaryName)
        // Flattened out of `llama-b0/`, and the file the engine loads from
        // beside itself came along — a lone binary would not start.
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: bin.appendingPathComponent("sidecar.txt").path))
        #if !os(Windows)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: installed.path))
        #endif
    }

    func testDigestMismatchInstallsNothing() throws {
        let archive = try makeArchive()
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        XCTAssertThrowsError(
            try EngineInstaller.install(
                pin: .init(
                    url: archive.absoluteString,
                    sha256: String(repeating: "0", count: 64)),
                into: bin, staging: root.appendingPathComponent("staging"), force: true)
        ) { error in
            guard case EngineInstaller.InstallError.digestMismatch = error else {
                return XCTFail("expected a digest refusal, got \(error)")
            }
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: bin.appendingPathComponent(EngineInstaller.binaryName).path))
    }

    /// A second start must not re-fetch: the pin costs tens of megabytes.
    func testAnInstalledEngineIsReusedWithoutFetching() throws {
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let existing = bin.appendingPathComponent(EngineInstaller.binaryName)
        try Data("installed".utf8).write(to: existing)
        #if !os(Windows)
        // The guard is "executable", not "present": a leftover data file is
        // replaced rather than trusted.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: existing.path)
        #endif

        let reused = try EngineInstaller.install(
            pin: .init(url: "https://127.0.0.1:9/nothing.tar.gz", sha256: "00"),
            into: bin, staging: root.appendingPathComponent("staging"), force: false)

        XCTAssertEqual(reused, existing)
        XCTAssertEqual(try Data(contentsOf: existing), Data("installed".utf8))
    }

    // MARK: - Fixture

    private func makeArchive() throws -> URL {
        let payload = root.appendingPathComponent("src/llama-b0", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho fixture\n".utf8)
            .write(to: payload.appendingPathComponent(EngineInstaller.binaryName))
        try Data("sidecar".utf8)
            .write(to: payload.appendingPathComponent("sidecar.txt"))

        let archive = root.appendingPathComponent("asset.tar.gz")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        #if os(Windows)
        process.executableURL = URL(fileURLWithPath: "C:/Windows/System32/tar.exe")
        #endif
        process.arguments = [
            "-c", "-z", "-f", archive.path,
            "-C", payload.deletingLastPathComponent().path, "llama-b0",
        ]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "fixture archive could not be written")
        return archive
    }
}
