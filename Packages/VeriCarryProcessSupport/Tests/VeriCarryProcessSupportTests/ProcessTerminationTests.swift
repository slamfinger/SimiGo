import Foundation
import XCTest

@testable import VeriCarryProcessSupport

final class ProcessTerminationTests: XCTestCase {
    func testForceTerminateEndsChildProcess() throws {
        let child = try spawn(["-c", "sleep 30"])
        defer { cleanup(child) }

        XCTAssertTrue(ProcessTermination.isRunning(pid: child.processIdentifier))
        XCTAssertTrue(ProcessTermination.kill(pid: child.processIdentifier))
        waitForExit(child)
        XCTAssertFalse(ProcessTermination.isRunning(pid: child.processIdentifier))
    }

    func testKillTreeTerminatesChildAndDescendant() async throws {
        let shell = try spawnTree()
        defer { cleanup(shell) }
        let output = try XCTUnwrap(shell.standardOutput as? Pipe)
        let data = output.fileHandleForReading.availableData
        let descendant = try XCTUnwrap(Int32(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { _ = ProcessTermination.kill(pid: descendant) }

        let killedTree = await ProcessTermination.killTree(pid: shell.processIdentifier)
        XCTAssertTrue(killedTree)
        waitUntilStopped(pid: descendant)
        XCTAssertFalse(
            ProcessTermination.isRunning(pid: descendant),
            "the descendant survived killTree: \(probe(descendant))")
        // `killTree` covers the children; the caller closes the loop on the
        // process itself, exactly as RuntimeHost does.
        if ProcessTermination.isRunning(pid: shell.processIdentifier) {
            XCTAssertTrue(ProcessTermination.kill(pid: shell.processIdentifier))
        }
        waitForExit(shell)
        XCTAssertFalse(
            ProcessTermination.isRunning(pid: shell.processIdentifier),
            "the shell survived its own kill: \(probe(shell.processIdentifier))")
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

    func testInvalidAndSelfPIDsAreRejected() async {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        XCTAssertTrue(ProcessTermination.isRunning(pid: selfPID))
        XCTAssertFalse(ProcessTermination.isRunning(pid: 0))
        XCTAssertFalse(ProcessTermination.kill(pid: 0))
        XCTAssertFalse(ProcessTermination.kill(pid: -1))
        XCTAssertFalse(ProcessTermination.kill(pid: selfPID))
        let zeroTree = await ProcessTermination.killTree(pid: 0)
        let selfTree = await ProcessTermination.killTree(pid: selfPID)
        XCTAssertFalse(zeroTree)
        XCTAssertFalse(selfTree)
    }

    private func spawn(_ arguments: [String]) throws -> Process {
        let task = Process()
        #if os(Windows)
        task.executableURL = URL(fileURLWithPath:
            ProcessInfo.processInfo.environment["ComSpec"] ?? #"C:\Windows\System32\cmd.exe"#)
        task.arguments = ["/c", "ping -n 30 127.0.0.1 >nul"]
        #else
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = arguments
        #endif
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        return task
    }

    private func spawnTree() throws -> Process {
        let task = Process()
        #if os(Windows)
        let root = ProcessInfo.processInfo.environment["SystemRoot"] ?? #"C:\Windows"#
        task.executableURL = URL(fileURLWithPath: root)
            .appendingPathComponent("System32/WindowsPowerShell/v1.0/powershell.exe")
        task.arguments = ["-NoProfile", "-NonInteractive", "-Command",
            "$child = Start-Process -FilePath $env:ComSpec -ArgumentList '/c', 'ping -n 30 127.0.0.1 >nul' -PassThru -WindowStyle Hidden; Write-Output $child.Id; Wait-Process -Id $child.Id"]
        #else
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 30 & echo $!; wait"]
        #endif
        task.standardOutput = Pipe()
        task.standardError = FileHandle.nullDevice
        try task.run()
        return task
    }

    private func waitUntilStopped(pid: Int32) {
        let deadline = Date().addingTimeInterval(5)
        while ProcessTermination.isRunning(pid: pid), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    private func waitForExit(_ process: Process) {
        let deadline = Date().addingTimeInterval(5)
        // `Process.isRunning` on corelibs stays true until the child is reaped,
        // so ask the product's own predicate instead and then reap explicitly.
        while ProcessTermination.isRunning(pid: process.processIdentifier),
              Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if !ProcessTermination.isRunning(pid: process.processIdentifier) {
            process.waitUntilExit()
        }
    }

    private func cleanup(_ process: Process) {
        if process.isRunning {
            _ = ProcessTermination.kill(pid: process.processIdentifier)
            process.waitUntilExit()
        }
    }
}
