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
                    + UInt64(time.tv_nsec) / 1_000
                return FILETIME(
                    dwLowDateTime: DWORD(truncatingIfNeeded: ticks),
                    dwHighDateTime: DWORD(truncatingIfNeeded: ticks >> 32))
            }
            var write = windowsTime(modified)
            var read = windowsTime(access)
            return SetFileTime(handle, &read, nil, &write)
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
