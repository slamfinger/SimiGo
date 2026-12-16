import XCTest
@testable import VeriCarry

/// Installer self-check: `bin/llama-server` is a thin shell; the real work is done by the
/// `libllama*.dylib` beside it. Copy only the shell, drop `build/`, and the shell dies in dyld
/// a same-named 49_984-byte file, `--version` reports `Library not loaded:
/// @rpath/libllama-server-impl.dylib`). So these two things each need a test:
///
/// 1. Dynamic libraries must land in `bin/` alongside the binary;
/// 2. "file present, permissions present" ≠ "it starts"; a non-starting binary is not installed.
final class EnvManagerInstallTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("envmanager-install-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - shared libraries travel with the binary

    @MainActor
    func testSharedLibrariesAreCopiedNextToTheBinary() throws {
        let buildBin = root.appendingPathComponent("build/bin", isDirectory: true)
        let installBin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: buildBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: installBin, withIntermediateDirectories: true)
        try Data("binary".utf8).write(to: buildBin.appendingPathComponent("llama-server"))
        try Data("impl".utf8).write(to: buildBin.appendingPathComponent("libllama-server-impl.dylib"))
        try Data("llama".utf8).write(to: buildBin.appendingPathComponent("libllama.0.dylib"))
        try Data("readme".utf8).write(to: buildBin.appendingPathComponent("README.md"))

        let copied = EnvManager.installSharedLibraries(
            from: buildBin.appendingPathComponent("llama-server").path,
            into: installBin.path)

        XCTAssertEqual(copied, ["libllama-server-impl.dylib", "libllama.0.dylib"])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: installBin.appendingPathComponent("libllama-server-impl.dylib").path),
            "the library the shell loads must land in bin/, or pruning build/ kills it")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: installBin.appendingPathComponent("README.md").path),
            "only dylibs are installed beside the binary")
    }

    @MainActor
    func testStaleLibraryWithTheSameNameIsReplaced() throws {
        let buildBin = root.appendingPathComponent("build/bin", isDirectory: true)
        let installBin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: buildBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: installBin, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: buildBin.appendingPathComponent("libllama.0.dylib"))
        try Data("old".utf8).write(to: installBin.appendingPathComponent("libllama.0.dylib"))

        EnvManager.installSharedLibraries(
            from: buildBin.appendingPathComponent("llama-server").path,
            into: installBin.path)

        let installed = try Data(contentsOf: installBin.appendingPathComponent("libllama.0.dylib"))
        XCTAssertEqual(String(decoding: installed, as: UTF8.self), "new",
                       "an upgrade must overwrite the previous build's library")
    }

    // MARK: - "can it start" is a question about running, not about the file

    @MainActor
    func testProbeAcceptsAZeroExitAndRejectsAFailure() throws {
        let ok = try script(named: "ok", body: "exit 0")
        let bad = try script(named: "bad", body: "exit 1")

        XCTAssertTrue(EnvManager.llamaServerRuns(ok.path))
        XCTAssertFalse(EnvManager.llamaServerRuns(bad.path))
    }

    @MainActor
    func testProbeRejectsMissingAndNonExecutableFiles() throws {
        let missing = root.appendingPathComponent("absent/llama-server")
        XCTAssertFalse(EnvManager.llamaServerRuns(missing.path))

        let plain = root.appendingPathComponent("llama-server")
        try Data("not executable".utf8).write(to: plain)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: plain.path)
        XCTAssertFalse(EnvManager.llamaServerRuns(plain.path),
                       "an executable bit is required before the probe even runs")
    }

    private func script(named name: String, body: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }
}
