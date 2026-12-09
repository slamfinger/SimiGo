import Foundation
#if os(Windows)
import WinSDK
#endif

public enum ProcessInspection: Sendable {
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
        let succeeded = buffer.withUnsafeMutableBufferPointer {
            QueryFullProcessImageNameW($0.baseAddress, 0, $0.baseAddress, &length)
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
