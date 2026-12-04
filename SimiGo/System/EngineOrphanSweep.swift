import Darwin
import Foundation

/// Engine processes outlive the app that spawned them.
///
/// `llama-server` is a plain child, not a job member: quitting or killing SimiGo
/// leaves it running with the weights resident. The engine table belonged to the
/// dead instance, so arbitration reports "nothing loaded" while the GPU is still
/// taken — the next load runs beside the orphan and two models fight for memory.
/// Nothing in this process can see that but the process table, so it is read
/// before every local load.
enum EngineOrphanSweep {
    struct Orphan {
        let pid: Int32
        let parent: Int32
        let command: String
    }

    /// Terminates engine processes whose app is gone. Our own children are left
    /// alone (they are the engine being replaced), and so is an engine owned by a
    /// live SimiGo — that is a second instance serving, not an orphan.
    /// Async on purpose: the caller is the main actor and an engine takes up to two
    /// seconds to release memory, which is not something the UI may wait for.
    @discardableResult
    static func sweep(executables: [String]) async -> [Orphan] {
        let targets = Set(
            executables.map { ($0 as NSString).lastPathComponent }.filter { !$0.isEmpty })
        guard !targets.isEmpty else { return [] }

        let rows = processTable()
        let selfPID = getpid()
        let orphans = rows.filter { row in
            guard row.pid != selfPID, row.parent != selfPID else { return false }
            guard targets.contains(row.executableName) else { return false }
            let parentCommand = rows.first { $0.pid == row.parent }?.command ?? ""
            // Parent gone (reparented to launchd) or parent is something else:
            // whoever asked for this engine is no longer running.
            return !parentCommand.contains("SimiGo.app/Contents/MacOS/SimiGo")
        }.map { Orphan(pid: $0.pid, parent: $0.parent, command: $0.command) }

        RuntimeTraceLogger.shared.trace(
            "[ENGINE] orphan_sweep found=\(orphans.count)")
        guard !orphans.isEmpty else { return [] }

        for orphan in orphans {
            RuntimeTraceLogger.shared.trace(
                "[ENGINE] orphan_kill pid=\(orphan.pid) parent=\(orphan.parent)"
                    + " cmd=\(orphan.command.prefix(100))")
            kill(orphan.pid, SIGTERM)
        }
        // Weights are released on exit, not on the signal: give the engine a
        // moment to unload, then stop waiting for a process that will not go.
        let deadline = Date().addingTimeInterval(2)
        var alive = orphans
        while !alive.isEmpty, Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
            alive = alive.filter { kill($0.pid, 0) == 0 }
        }
        for orphan in alive {
            kill(orphan.pid, SIGKILL)
            RuntimeTraceLogger.shared.trace("[ENGINE] orphan_sigkill pid=\(orphan.pid)")
        }
        return orphans
    }

    private struct Row {
        let pid: Int32
        let parent: Int32
        let command: String
        let executableName: String
    }

    private static func processTable() -> [Row] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,ppid=,command="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[ENGINE] orphan_sweep ps_failed error=\(error.localizedDescription)")
            return []
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [] }

        return text.split(separator: "\n").compactMap { line -> Row? in
            let fields = line.split(
                separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3,
                  let pid = Int32(fields[0]),
                  let parent = Int32(fields[1])
            else { return nil }
            let command = String(fields[2])
            let executable = command.split(separator: " ").first.map(String.init) ?? ""
            return Row(
                pid: pid, parent: parent, command: command,
                executableName: (executable as NSString).lastPathComponent)
        }
    }
}
