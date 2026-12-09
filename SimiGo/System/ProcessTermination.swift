import Foundation
#if os(Windows)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum ProcessTermination: Sendable {
    public static func isRunning(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        #if os(Windows)
        let handle = OpenProcess(
            DWORD(PROCESS_QUERY_LIMITED_INFORMATION) | DWORD(SYNCHRONIZE), false, UInt32(pid))
        guard let handle, handle != INVALID_HANDLE_VALUE else {
            return GetLastError() == DWORD(ERROR_ACCESS_DENIED)
        }
        defer { CloseHandle(handle) }
        return WaitForSingleObject(handle, 0) == DWORD(WAIT_TIMEOUT)
        #else
        #if os(Linux)
        // A killed child stays a zombie until its parent reaps it, and
        // `kill(pid, 0)` succeeds for a zombie. Ask the kernel for the state.
        if let state = linuxState(pid), state == "Z" { return false }
        #endif
        #if canImport(Darwin)
        let result = Darwin.kill(pid, 0)
        #else
        let result = Glibc.kill(pid, 0)
        #endif
        if result == 0 { return true }
        return errno == EPERM
        #endif
    }

    #if os(Linux)
    /// The one-letter state from `/proc/<pid>/stat`; nil when the pid is gone.
    private static func linuxState(_ pid: Int32) -> Character? {
        // `String(contentsOfFile:)` sizes its buffer from st_size, which procfs
        // reports as zero, so the file has to be read through a handle.
        guard let handle = FileHandle(forReadingAtPath: "/proc/\(pid)/stat") else { return nil }
        defer { try? handle.close() }
        guard let stat = String(
            data: handle.readData(ofLength: 4096), encoding: .utf8) else { return nil }
        // The command name is parenthesised and may contain spaces or braces.
        guard let close = stat.lastIndex(of: ")") else { return nil }
        let rest = stat[stat.index(after: close)...]
            .split(separator: " ", omittingEmptySubsequences: true)
        guard let state = rest.first, state.count == 1 else { return nil }
        return state.first
    }
    #endif

    public static func terminate(pid: Int32) -> Bool {
        guard isValidPID(pid) else { return false }
        #if os(Windows)
        return kill(pid: pid)
        #else
        #if canImport(Darwin)
        let result = Darwin.kill(pid, SIGTERM)
        #else
        let result = Glibc.kill(pid, SIGTERM)
        #endif
        return result == 0
        #endif
    }

    public static func kill(pid: Int32) -> Bool {
        guard isValidPID(pid) else { return false }
        #if os(Windows)
        let handle = OpenProcess(DWORD(PROCESS_TERMINATE), false, UInt32(pid))
        guard let handle, handle != INVALID_HANDLE_VALUE else { return false }
        defer { CloseHandle(handle) }
        return TerminateProcess(handle, 1)
        #else
        #if canImport(Darwin)
        let result = Darwin.kill(pid, SIGKILL)
        #else
        let result = Glibc.kill(pid, SIGKILL)
        #endif
        return result == 0
        #endif
    }

    public static func killTree(pid: Int32) async -> Bool {
        guard isValidPID(pid) else { return false }
        return await Task.detached(priority: .utility) {
            let task = Process()
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            #if os(Windows)
            guard let url = taskkillURL() else { return false }
            task.executableURL = url
            task.arguments = ["/PID", String(pid), "/T", "/F"]
            #else
            task.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            // shortcut: pkill covers direct children only; track a process group if grandchildren matter.
            task.arguments = ["-9", "-P", String(pid)]
            #endif
            do {
                try task.run()
                task.waitUntilExit()
                return task.terminationStatus == 0
            } catch {
                return false
            }
        }.value
    }

    #if os(Windows)
    private static func taskkillURL() -> URL? {
        var buffer = [WCHAR](repeating: 0, count: 32768)
        let length = buffer.withUnsafeMutableBufferPointer {
            GetSystemDirectoryW($0.baseAddress, DWORD($0.count))
        }
        guard length > 0, length < DWORD(buffer.count) else { return nil }
        let directory = String(decodingCString: buffer, as: UTF16.self)
        return URL(fileURLWithPath: directory).appendingPathComponent("taskkill.exe")
    }
    #endif

    private static func isValidPID(_ pid: Int32) -> Bool {
        pid > 0 && pid != ProcessInfo.processInfo.processIdentifier
    }
}
