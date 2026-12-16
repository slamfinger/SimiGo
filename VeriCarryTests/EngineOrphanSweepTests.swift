import Darwin
import Foundation
import XCTest

@testable import VeriCarry

/// An engine that outlived its app keeps the weights resident while arbitration
/// reports nothing loaded. Measured 2026-12-04: a killed VeriCarry left llama-server
/// holding 18.6GB, the next load started beside it, and the GPU answered with
/// `kIOGPUCommandBufferCallbackErrorOutOfMemory`. The sweep is what sees that.
final class EngineOrphanSweepTests: XCTestCase {
    private var directory: URL!
    private var engine: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("orphan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        // A symlink, not a copy: macOS kills copies of platform binaries (AMFI), and
        // only the process table identity is under test here.
        engine = directory.appendingPathComponent("fake-engine")
        try FileManager.default.createSymbolicLink(
            atPath: engine.path, withDestinationPath: "/bin/sleep")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Parent exited, so the engine belongs to nobody: it must be gone after the
    /// sweep, or it competes with the model we are about to load.
    func testEngineWhoseAppIsGoneIsTerminated() async throws {
        let pid = try spawnOrphanedEngine()
        XCTAssertEqual(kill(pid, 0), 0, "the orphan must be alive before the sweep")

        let victims = await EngineOrphanSweep.sweep(executables: [engine.path])

        XCTAssertEqual(victims.map(\.pid), [pid])
        XCTAssertNotEqual(kill(pid, 0), 0, "the orphan must be gone")
    }

    /// Our own child is the engine being replaced, not an orphan: arbitration
    /// stops it, and the sweep must not race that by killing it first.
    func testOwnChildIsNotSwept() async throws {
        let child = Process()
        child.executableURL = engine
        child.arguments = ["30"]
        try child.run()
        defer { child.terminate() }
        waitUntilVisible(pid: child.processIdentifier)

        let victims = await EngineOrphanSweep.sweep(executables: [engine.path])

        XCTAssertTrue(victims.isEmpty, "a child of this process is not an orphan")
        XCTAssertTrue(child.isRunning)
    }

    /// Spawns through a shell that exits at once, so the engine is reparented to
    /// launchd — the exact shape a killed app leaves behind.
    private func spawnOrphanedEngine() throws -> Int32 {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "\(engine.path) 300 >/dev/null 2>&1 & echo $!"]
        let pipe = Pipe()
        shell.standardOutput = pipe
        try shell.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        shell.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(Int32(text), "shell must report the engine pid")
        waitUntilVisible(pid: pid)
        return pid
    }

    /// `ps` is sampled: a process spawned a millisecond ago may not be listed yet.
    private func waitUntilVisible(pid: Int32) {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, kill(pid, 0) != 0 {
            usleep(20_000)
        }
    }
}
