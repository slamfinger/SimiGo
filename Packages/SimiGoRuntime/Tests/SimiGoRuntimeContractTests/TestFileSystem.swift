import Foundation
#if os(Windows)
import WinSDK
#endif
@testable import SimiGoRuntimeContract

enum TestFileSystem {
    static func inspect(_ url: URL) throws -> FileStat {
        var info = FileStat()
        guard url.path.withCString({ LibC.lstat($0, &info) }) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(LibC.lastErrorCode))
        }
        return info
    }

    static func restoreTimes(_ url: URL, _ info: FileStat) throws {
        let access = info.accessTime
        let modified = info.modificationTime
        #if os(Windows)
        let value = url.path
        // `CreateFileW` reads a NUL-terminated string: without the terminator it
        // walks past the buffer and fails with ERROR_INVALID_NAME.
        var widePath = Array(value.utf16)
        widePath.append(0)
        let result = widePath.withUnsafeBufferPointer { units -> Bool in
            guard let handle = CreateFileW(
                units.baseAddress, DWORD(FILE_WRITE_ATTRIBUTES), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil, DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_BACKUP_SEMANTICS), nil),
                handle != INVALID_HANDLE_VALUE else { return false }
            defer { CloseHandle(handle) }
            func windowsTime(_ time: FileTimeSpec) -> FILETIME {
                let ticks = UInt64(time.tv_sec + 11_644_473_600) * 10_000_000
                    + UInt64(time.tv_nsec) / 100
                return FILETIME(
                    dwLowDateTime: DWORD(truncatingIfNeeded: ticks),
                    dwHighDateTime: DWORD(truncatingIfNeeded: ticks >> 32))
            }
            var write = windowsTime(modified)
            var read = windowsTime(access)
            // lpCreationTime stays nil: passing the access time there rewrote the
            // creation time and left the mtime as the only field in doubt.
            return SetFileTime(handle, nil, &read, &write)
        }
        guard result else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(GetLastError()))
        }
        #else
        var times = [
            FileTimeSpec(tv_sec: access.tv_sec, tv_nsec: access.tv_nsec),
            FileTimeSpec(tv_sec: modified.tv_sec, tv_nsec: modified.tv_nsec),
        ]
        let result = times.withUnsafeBufferPointer { buffer in
            url.path.withCString {
                #if canImport(Darwin)
                Darwin.utimensat(AT_FDCWD, $0, buffer.baseAddress, 0)
                #else
                Glibc.utimensat(AT_FDCWD, $0, buffer.baseAddress, 0)
                #endif
            }
        }
        guard result == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(LibC.lastErrorCode))
        }
        #endif
    }

    /// Replaces the bytes the path names while a reader may hold the file
    /// open. POSIX `Data.write(.atomic)` does that with a rename; on Windows
    /// the same rename is spelled out so the probe does not depend on how
    /// Foundation implements `replaceItem`.
    static func replace(_ url: URL, with data: Data) throws {
        #if os(Windows)
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(
            ".replace-\(UUID().uuidString).tmp")
        try data.write(to: temporary)
        defer { try? FileManager.default.removeItem(at: temporary) }
        func moveIntoPlace() -> Bool {
            var from = Array(temporary.path.utf16)
            from.append(0)
            var to = Array(url.path.utf16)
            to.append(0)
            return from.withUnsafeBufferPointer { source in
                to.withUnsafeBufferPointer { destination in
                    MoveFileExW(
                        source.baseAddress, destination.baseAddress,
                        DWORD(MOVEFILE_REPLACE_EXISTING))
                }
            }
        }
        // The destination is held open by the probe's own reader, which shares
        // delete, so the rename is legal -- but the runner's scanner also opens
        // freshly written bytes with no share mode, and its refusal is
        // transient. Wait it out rather than report it as this probe's verdict.
        var code: DWORD = 0
        for attempt in 0..<20 {
            if moveIntoPlace() { return }
            code = GetLastError()
            let busy = code == DWORD(ERROR_ACCESS_DENIED)
                || code == DWORD(ERROR_SHARING_VIOLATION)
            if !busy || attempt == 19 { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw NSError(
            domain: NSPOSIXErrorDomain, code: Int(code),
            userInfo: [
                NSLocalizedDescriptionKey:
                    "MoveFileExW refused \(url.path), win32 \(code)"
            ])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    static func move(_ source: URL, to destination: URL) throws {
        try FileManager.default.moveItem(at: source, to: destination)
    }

    static func link(_ source: URL, to destination: URL) throws {
        #if os(Windows)
        // `FileManager.linkItem` does not create a hard link on Windows; link
        // the two directory entries to one file id the way the API does.
        var sourcePath = Array(source.path.utf16)
        sourcePath.append(0)
        var destinationPath = Array(destination.path.utf16)
        destinationPath.append(0)
        let created = sourcePath.withUnsafeBufferPointer { from in
            destinationPath.withUnsafeBufferPointer { to in
                CreateHardLinkW(to.baseAddress, from.baseAddress, nil)
            }
        }
        guard created else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(GetLastError()))
        }
        #else
        try FileManager.default.linkItem(at: source, to: destination)
        #endif
    }
}
