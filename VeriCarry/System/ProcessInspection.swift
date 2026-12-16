import Foundation
#if os(Windows)
import WinSDK
#endif

public struct ProcessSnapshot: Sendable, Equatable {
    public let pid: Int32
    public let parentPID: Int32
    public let command: String
    public let executableName: String

    public init(pid: Int32, parentPID: Int32, command: String, executableName: String) {
        self.pid = pid
        self.parentPID = parentPID
        self.command = command
        self.executableName = executableName
    }
}

public enum ProcessInspection: Sendable {
    public static func processTable() async -> [ProcessSnapshot] {
        #if os(Windows)
        return await Task.detached(priority: .utility) { windowsProcessTable() }.value
        #else
        // `-e` lists every process; `-a` excludes session leaders, which hides
        // a process the sweep is meant to see when it leads its own session.
        let output = await run("/usr/bin/env", arguments: ["ps", "-e", "-o", "pid=,ppid=,command="])
            return output.split(separator: "\n").compactMap { line -> ProcessSnapshot? in
                let fields = line.split(
                    separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                guard fields.count == 3,
                      let pid = Int32(fields[0]),
                      let parent = Int32(fields[1])
                else { return nil }
                let command = String(fields[2])
                let executable = command.split(separator: " ").first.map(String.init) ?? ""
                return ProcessSnapshot(
                    pid: pid, parentPID: parent, command: command,
                    executableName: (executable as NSString).lastPathComponent)
            }
        #endif
    }

    public static func processIDsOnPort(_ port: Int) async -> [Int32] {
        guard (1...65535).contains(port) else { return [] }
        #if os(Windows)
        return await Task.detached(priority: .utility) { windowsProcessIDsOnPort(port) }.value
        #else
        let output = await run("/usr/bin/env", arguments: [
            "lsof", "-nP", "-tiTCP:\(port)", "-sTCP:LISTEN"])
        return output.split(whereSeparator: \.isNewline).compactMap {
            Int32($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        #endif
    }

    public static func processCommandLine(_ pid: Int32) async -> String {
        guard pid > 0 else { return "" }
        #if os(Windows)
        return await Task.detached(priority: .utility) { windowsProcessImagePath(pid) }.value
        #else
        return await run("/usr/bin/env", arguments: ["ps", "-p", String(pid), "-o", "command="])
        #endif
    }

    public static func isProcessMatch(_ command: String, executable: String) -> Bool {
        let expected = URL(fileURLWithPath: executable).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !expected.isEmpty else { return false }
        #if os(Windows)
        let actualPath = URL(fileURLWithPath: command.trimmingCharacters(in: .whitespacesAndNewlines))
            .resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        let expectedPath = URL(fileURLWithPath: executable)
            .resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        return actualPath == expectedPath
        #else
        return command.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().contains(expected)
        #endif
    }

    #if os(Windows)
    private static func windowsProcessTable() -> [ProcessSnapshot] {
        let snapshot = CreateToolhelp32Snapshot(DWORD(TH32CS_SNAPPROCESS), 0)
        guard snapshot != INVALID_HANDLE_VALUE else { return [] }
        defer { CloseHandle(snapshot) }
        var entry = PROCESSENTRY32W()
        entry.dwSize = DWORD(MemoryLayout<PROCESSENTRY32W>.size)
        guard Process32FirstW(snapshot, &entry) else { return [] }
        var rows: [ProcessSnapshot] = []
        repeat {
            let name = withUnsafePointer(to: entry.szExeFile) {
                $0.withMemoryRebound(to: WCHAR.self, capacity: 260) {
                    String(decodingCString: $0, as: UTF16.self)
                }
            }
            rows.append(ProcessSnapshot(
                pid: Int32(bitPattern: entry.th32ProcessID),
                parentPID: Int32(bitPattern: entry.th32ParentProcessID),
                command: name, executableName: name))
        } while Process32NextW(snapshot, &entry)
        return rows
    }

    private static func windowsProcessIDsOnPort(_ port: Int) -> [Int32] {
        var size: DWORD = 16_384
        var table: UnsafeMutableRawPointer?
        for _ in 0..<8 {
            let previousSize = size
            table = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<UInt32>.alignment)
            let status = GetExtendedTcpTable(
                table, &size, false, ULONG(AF_INET), TCP_TABLE_OWNER_PID_LISTENER, 0)
            if status == NO_ERROR { break }
            table?.deallocate()
            table = nil
            guard status == DWORD(ERROR_INSUFFICIENT_BUFFER), size > previousSize else { return [] }
        }
        guard let table else { return [] }
        defer { table.deallocate() }

        let count = Int(table.load(as: DWORD.self))
        let rowOffset = MemoryLayout<MIB_TCPTABLE_OWNER_PID>.offset(of: \.table)!
        let rowSize = MemoryLayout<MIB_TCPROW_OWNER_PID>.stride
        guard count > 0, count <= (Int(size) - rowOffset) / rowSize else { return [] }
        let rows = (table + rowOffset).assumingMemoryBound(to: MIB_TCPROW_OWNER_PID.self)
        var pids = Set<Int32>()
        for index in 0..<count {
            let row = rows[index]
            let localPort = UInt16(truncatingIfNeeded: row.dwLocalPort).byteSwapped
            guard Int(localPort) == port, row.dwState == 2,
                  let pid = Int32(exactly: row.dwOwningPid)
            else { continue }
            pids.insert(pid)
        }
        return pids.sorted()
    }

    private static func windowsProcessImagePath(_ pid: Int32) -> String {
        let handle = OpenProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION), false, UInt32(pid))
        guard let handle, handle != INVALID_HANDLE_VALUE else { return "" }
        defer { CloseHandle(handle) }
        var buffer = [WCHAR](repeating: 0, count: 32768)
        var length = DWORD(buffer.count)
        // The first argument is the process handle, not the buffer: passing the
        // buffer there compiled (both are pointers) and every call failed, so
        // the pid's image path was always empty on Windows.
        let succeeded = buffer.withUnsafeMutableBufferPointer { name in
            QueryFullProcessImageNameW(handle, 0, name.baseAddress, &length)
        }
        guard succeeded else { return "" }
        return String(decoding: buffer.prefix(Int(length)), as: UTF16.self)
    }
    #endif

    #if !os(Windows)
    private static func run(_ executable: String, arguments: [String]) async -> String {
        await Task.detached(priority: .utility) {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: executable)
            task.arguments = arguments
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            do {
                try task.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                return String(decoding: data, as: UTF8.self)
            } catch {
                return ""
            }
        }.value
    }
    #endif
}
