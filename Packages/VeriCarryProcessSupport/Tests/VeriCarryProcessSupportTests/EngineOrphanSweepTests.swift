import Foundation
import XCTest
@testable import VeriCarryProcessSupport

final class EngineOrphanSweepTests: XCTestCase {
    private enum FixtureError: Error {
        case processNotVisible(Int32)
        case engineNeverAppeared
    }

    private var directory: URL!
    private var engine: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("orphan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        #if os(Windows)
        engine = directory.appendingPathComponent("fake-engine.exe")
        let command = ProcessInfo.processInfo.environment["ComSpec"] ?? #"C:\Windows\System32\cmd.exe"#
        try FileManager.default.copyItem(atPath: command, toPath: engine.path)
        #else
        engine = directory.appendingPathComponent("fake-engine")
        try FileManager.default.createSymbolicLink(
            atPath: engine.path, withDestinationPath: "/bin/sleep")
        #endif
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testEngineWhoseAppIsGoneIsTerminated() async throws {
        let pid = try await spawnOrphanedEngine()

        let victims = await EngineOrphanSweep.sweep(executables: [engine.path])

        XCTAssertEqual(victims.map(\.pid), [pid])
        XCTAssertFalse(
            ProcessTermination.isRunning(pid: pid),
            "the swept engine survived: \(probe(pid))")
    }

    /// The kernel's own view of the pid, so a Linux-only failure says why.
    private func probe(_ pid: Int32) -> String {
        #if os(Linux)
        guard let handle = FileHandle(forReadingAtPath: "/proc/\(pid)/stat") else {
            return "absent from /proc"
        }
        defer { try? handle.close() }
        // procfs reports st_size 0; a handle read is the reliable one.
        return String(data: handle.readData(ofLength: 4096), encoding: .utf8) ?? "unreadable"
        #else
        return "state unavailable"
        #endif
    }

    func testOwnChildIsNotSwept() async throws {
        let child = try spawnEngine()
        defer { cleanup(child) }
        try await waitUntilVisible(pid: child.processIdentifier)

        let victims = await EngineOrphanSweep.sweep(executables: [engine.path])

        XCTAssertTrue(victims.isEmpty)
        XCTAssertTrue(child.isRunning)
    }

    func testOrphanSelectionProtectsSelfChildrenAndLiveApp() {
        let selfPID = Int32(ProcessInfo.processInfo.processIdentifier)
        let appName: String
        let appCommand: String
        #if os(Windows)
        appName = "VeriCarry.exe"
        appCommand = #"C:\VeriCarry\VeriCarry.exe"#
        #else
        appName = "VeriCarry"
        appCommand = "/Applications/VeriCarry.app/Contents/MacOS/VeriCarry"
        #endif
        let rows = [
            ProcessSnapshot(pid: 101, parentPID: 99, command: engine.lastPathComponent, executableName: engine.lastPathComponent),
            ProcessSnapshot(pid: 102, parentPID: selfPID, command: engine.lastPathComponent, executableName: engine.lastPathComponent),
            ProcessSnapshot(pid: 103, parentPID: 1, command: appCommand, executableName: appName),
            ProcessSnapshot(pid: 104, parentPID: 103, command: engine.lastPathComponent, executableName: engine.lastPathComponent),
            ProcessSnapshot(pid: 105, parentPID: 99, command: "other-engine", executableName: "other-engine"),
            ProcessSnapshot(pid: selfPID, parentPID: 1, command: engine.lastPathComponent, executableName: engine.lastPathComponent),
        ]

        let orphans = EngineOrphanSweep.findOrphans(
            in: rows, executables: [engine.path], selfPID: selfPID)

        XCTAssertEqual(orphans.map(\.pid), [101])
    }

    /// The off-Apple host is `vericarry-server`, not `VeriCarry`: its live engine is
    /// not an orphan, and neither is the one a second host is running.
    func testPortableHostIsALiveOwnerToo() {
        let hostName: String
        let hostCommand: String
        #if os(Windows)
        hostName = "vericarry-server.exe"
        hostCommand = #"C:\vericarry\vericarry-server.exe"#
        #else
        hostName = "vericarry-server"
        hostCommand = "/usr/local/bin/vericarry-server"
        #endif
        let rows = [
            ProcessSnapshot(pid: 201, parentPID: 1, command: hostCommand, executableName: hostName),
            ProcessSnapshot(pid: 202, parentPID: 201, command: engine.lastPathComponent, executableName: engine.lastPathComponent),
        ]

        let orphans = EngineOrphanSweep.findOrphans(
            in: rows, executables: [engine.path],
            selfPID: Int32(ProcessInfo.processInfo.processIdentifier))

        XCTAssertEqual(orphans, [])
    }

    private func spawnEngine() throws -> Process {
        let task = Process()
        task.executableURL = engine
        #if os(Windows)
        task.arguments = ["/c", "ping -n 30 127.0.0.1 >nul"]
        #else
        task.arguments = ["30"]
        #endif
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        return task
    }

    private func spawnOrphanedEngine() async throws -> Int32 {
        let shell = Process()
        shell.standardError = FileHandle.nullDevice
        shell.standardOutput = FileHandle.nullDevice
        #if os(Windows)
        let root = ProcessInfo.processInfo.environment["SystemRoot"] ?? #"C:\Windows"#
        shell.executableURL = URL(fileURLWithPath: root)
            .appendingPathComponent("System32/WindowsPowerShell/v1.0/powershell.exe")
        let output = directory.appendingPathComponent("engine.log").path
        let errors = directory.appendingPathComponent("engine.err").path
        shell.arguments = ["-NoProfile", "-NonInteractive", "-Command",
            "Start-Process -FilePath '\(engine.path)' -ArgumentList '/c','ping -n 30 127.0.0.1' -WindowStyle Hidden -RedirectStandardOutput '\(output)' -RedirectStandardError '\(errors)'"]
        #else
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "\(engine.path) 300 >/dev/null 2>&1 &"]
        #endif
        try shell.run()
        // The shell is not waited for: it can stay in the process table for as
        // long as the job it started lives, and the fixture's whole point is
        // that the job outlives it.
        return try await waitForEngine()
    }

    /// How long the fixture waits for a child to show up in the process table.
    ///
    /// Measured on the Windows lane, the three cases clear this window in
    /// 0.05–0.52 s; a slower platform or a slower runner is still inside the
    /// same order of magnitude. Do not raise it without a log that shows
    /// `engineNeverAppeared` or `processNotVisible` for a process that did
    /// start: widening the window turns a slow spawn into a pass instead of a
    /// finding, and makes a real hang wait that much longer to be reported.
    private static let visibilityTimeout: TimeInterval = 5

    /// The pid comes from the table, not from `$!`: on Linux the shell forks a
    /// child that stays `sh` until it execs, and `$!` names that child. Waiting
    /// for the image name is the same judgement the sweep makes.
    private func waitForEngine() async throws -> Int32 {
        let name = engine.lastPathComponent
        let deadline = Date().addingTimeInterval(Self.visibilityTimeout)
        while Date() < deadline {
            let rows = await ProcessInspection.processTable()
            if let row = rows.first(where: { $0.executableName == name }) {
                return row.pid
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw FixtureError.engineNeverAppeared
    }

    private func waitUntilVisible(pid: Int32) async throws {
        let deadline = Date().addingTimeInterval(Self.visibilityTimeout)
        while Date() < deadline {
            let rows = await ProcessInspection.processTable()
            if rows.contains(where: { $0.pid == pid }) { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw FixtureError.processNotVisible(pid)
    }

    private func cleanup(_ process: Process) {
        guard process.isRunning else { return }
        _ = ProcessTermination.kill(pid: process.processIdentifier)
        // `waitUntilExit` blocked here after the kill in 4 of 13 local runs, with
        // no child left in the table; the pid going quiet is the judgement the
        // sweep itself uses, so wait on that instead.
        let deadline = Date().addingTimeInterval(3)
        while ProcessTermination.isRunning(pid: process.processIdentifier), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
    }
}
