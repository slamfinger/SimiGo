import Foundation

/// Engine processes outlive the app that spawned them.
///
/// `llama-server` is a plain child, not a job member: quitting or killing VeriCarry
/// leaves it running with the weights resident. The engine table belonged to the
/// dead instance, so arbitration reports "nothing loaded" while the GPU is still
/// taken — the next load runs beside the orphan and two models fight for memory.
/// Nothing in this process can see that but the process table, so it is read
/// before every local load.
public enum EngineOrphanSweep {
    public struct Orphan {
        public let pid: Int32
        public let parent: Int32
        public let command: String
    }

    /// Terminates engine processes whose app is gone. Our own children are left
    /// alone (they are the engine being replaced), and so is an engine owned by a
    /// live VeriCarry — that is a second instance serving, not an orphan.
    /// Async on purpose: the caller is the main actor and an engine takes up to two
    /// seconds to release memory, which is not something the UI may wait for.
    @discardableResult
    public static func sweep(
        executables: [String],
        trace: @Sendable (String) -> Void = { _ in }
    ) async -> [Orphan] {
        let rows = await ProcessInspection.processTable()
        let selfPID = Int32(ProcessInfo.processInfo.processIdentifier)
        let orphans = findOrphans(
            in: rows, executables: executables, selfPID: selfPID)
            .map { Orphan(pid: $0.pid, parent: $0.parentPID, command: $0.command) }

        trace("[ENGINE] orphan_sweep found=\(orphans.count)")
        guard !orphans.isEmpty else { return [] }

        for orphan in orphans {
            trace(
                "[ENGINE] orphan_kill pid=\(orphan.pid) parent=\(orphan.parent)"
                    + " cmd=\(orphan.command.prefix(100))")
            _ = ProcessTermination.terminate(pid: orphan.pid)
        }
        // Weights are released on exit, not on the signal: give the engine a
        // moment to unload, then stop waiting for a process that will not go.
        let deadline = Date().addingTimeInterval(2)
        var alive = orphans
        while !alive.isEmpty, Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
            alive = alive.filter { ProcessTermination.isRunning(pid: $0.pid) }
        }
        for orphan in alive {
            _ = ProcessTermination.kill(pid: orphan.pid)
            trace("[ENGINE] orphan_sigkill pid=\(orphan.pid)")
        }
        // SIGKILL is not the exit itself: the kernel still has to tear the
        // address space down. Waiting here is what makes the caller's next
        // step safe — a load that starts now would still meet the old weights.
        let killedBy = Date().addingTimeInterval(2)
        while !alive.isEmpty, Date() < killedBy {
            try? await Task.sleep(nanoseconds: 50_000_000)
            alive = alive.filter { ProcessTermination.isRunning(pid: $0.pid) }
        }
        return orphans
    }

    static func findOrphans(
        in rows: [ProcessSnapshot], executables: [String], selfPID: Int32
    ) -> [ProcessSnapshot] {
        #if os(Windows)
        let targets = Set(executables.map { baseName(of: $0).lowercased() }
            .filter { !$0.isEmpty })
        #else
        let targets = Set(executables.map { baseName(of: $0) }.filter { !$0.isEmpty })
        #endif
        guard !targets.isEmpty else { return [] }
        return rows.filter { row in
            guard row.pid != selfPID, row.parentPID != selfPID else { return false }
            let name = row.executableName
            #if os(Windows)
            let targetName = name.lowercased()
            #else
            let targetName = name
            #endif
            guard targets.contains(targetName) else { return false }
            let parent = rows.first { $0.pid == row.parentPID }
            return !isRunningApp(parent)
        }
    }

    private static func isRunningApp(_ process: ProcessSnapshot?) -> Bool {
        guard let process else { return false }
        #if os(Windows)
        // The portable host (`vericarry-server`) owns an engine child the same way
        // the app does; a second live host is not an orphan source either.
        return ["VeriCarry.exe", "vericarry-server.exe"].contains {
            process.executableName.caseInsensitiveCompare($0) == .orderedSame
        }
        #else
        if process.command.contains("VeriCarry.app/Contents/MacOS/VeriCarry") { return true }
        return process.executableName == "VeriCarry"
            || process.executableName == "vericarry-server"
        #endif
    }

    /// Splits on both separators: `NSString.lastPathComponent` is POSIX-only,
    /// so a `C:\...\llama-server.exe` would otherwise never match the table's
    /// bare image name.
    private static func baseName(of path: String) -> String {
        path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
    }
}
