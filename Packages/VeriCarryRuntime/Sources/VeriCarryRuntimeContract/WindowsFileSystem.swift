#if os(Windows)
import Foundation
import WinSDK

private struct WindowsDescriptor {
    let handle: HANDLE
    let path: String
}

private final class WindowsDescriptors {
    static let shared = WindowsDescriptors()
    private let lock = NSLock()
    private var entries: [Int32: WindowsDescriptor] = [:]
    // Positive on purpose: every caller tests `fd >= 0` to mean "opened", the
    // POSIX convention. A negative id reads as a failure and is thrown away.
    private var next: Int32 = 1 << 20

    func add(handle: HANDLE, path: String) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        let fd = next
        next += 1
        entries[fd] = WindowsDescriptor(handle: handle, path: path)
        return fd
    }

    func get(_ fd: Int32) -> WindowsDescriptor? {
        lock.lock()
        defer { lock.unlock() }
        return entries[fd]
    }

    @discardableResult
    func remove(_ fd: Int32) -> WindowsDescriptor? {
        lock.lock()
        defer { lock.unlock() }
        return entries.removeValue(forKey: fd)
    }
}

private func windowsSetError(_ code: DWORD) {
    switch code {
    case DWORD(ERROR_FILE_NOT_FOUND), DWORD(ERROR_PATH_NOT_FOUND), DWORD(ERROR_INVALID_NAME):
        errno = ENOENT
    case DWORD(ERROR_DIRECTORY):
        errno = ENOTDIR
    case DWORD(ERROR_ACCESS_DENIED), DWORD(ERROR_SHARING_VIOLATION), DWORD(ERROR_LOCK_VIOLATION):
        errno = EACCES
    case DWORD(ERROR_REPARSE_POINT_ENCOUNTERED), DWORD(ERROR_CANT_RESOLVE_FILENAME):
        errno = LibC.symlinkLoopErrorCode
    default:
        errno = EIO
    }
}

private func withWidePath<T>(
    _ path: String, _ body: (UnsafeBufferPointer<WCHAR>) -> T
) -> T {
    var units = Array(path.utf16)
    units.append(0)
    return units.withUnsafeBufferPointer { body($0) }
}

private func openWindowsFile(
    _ path: String, directory: Bool, inspectReparsePoint: Bool = false,
    follow: Bool = false
) -> HANDLE? {
    withWidePath(path) { units -> HANDLE? in
        guard let handle = CreateFileW(
            units.baseAddress, DWORD(GENERIC_READ),
            DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE), nil,
            DWORD(OPEN_EXISTING),
            DWORD(FILE_ATTRIBUTE_NORMAL | FILE_FLAG_BACKUP_SEMANTICS)
                | (follow ? 0 : DWORD(FILE_FLAG_OPEN_REPARSE_POINT)),
            nil), handle != INVALID_HANDLE_VALUE else {
            windowsSetError(GetLastError())
            return nil
        }
        var info = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(handle, &info) else {
            let code = GetLastError()
            CloseHandle(handle)
            windowsSetError(code)
            return nil
        }
        if !follow, info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) != 0,
           !inspectReparsePoint {
            CloseHandle(handle)
            errno = LibC.symlinkLoopErrorCode
            return nil
        }
        if directory, info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) == 0 {
            CloseHandle(handle)
            errno = ENOTDIR
            return nil
        }
        return handle
    }
}

private func fillWindowsStat(
    _ handle: HANDLE, _ info: BY_HANDLE_FILE_INFORMATION, into statInfo: UnsafeMutablePointer<FileStat>
) {
    var standard = FILE_STANDARD_INFO()
    if GetFileInformationByHandleEx(
        handle, FileStandardInfo, &standard, DWORD(MemoryLayout<FILE_STANDARD_INFO>.size)) {
        statInfo.pointee.st_nlink = UInt16(clamping: standard.NumberOfLinks)
    }
    statInfo.pointee.st_dev = Int32(truncatingIfNeeded: info.dwVolumeSerialNumber)
    statInfo.pointee.st_ino = (UInt64(info.nFileIndexHigh) << 32) | UInt64(info.nFileIndexLow)
    statInfo.pointee.st_mode = UInt16(
        info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0 ? 0x4000 : 0x8000)
    statInfo.pointee.st_size = (Int64(info.nFileSizeHigh) << 32) | Int64(info.nFileSizeLow)
    let ticks = (UInt64(info.ftLastWriteTime.dwHighDateTime) << 32)
        | UInt64(info.ftLastWriteTime.dwLowDateTime)
    let seconds = Int64(ticks / 10_000_000) - 11_644_473_600
    statInfo.pointee.st_mtim = FileTimeSpec(
        tv_sec: seconds, tv_nsec: Int64(ticks % 10_000_000) * 100)
    // `BY_HANDLE_FILE_INFORMATION` has no change time, and creation time does
    // not move when a file is rewritten or renamed -- using it would make the
    // root-read check accept a same-size rewrite whose mtime was restored.
    // `FILE_BASIC_INFO` carries the real change time; creation time survives
    // only as the fallback for a handle that cannot answer the query.
    let changeTicks = windowsChangeTime(handle)
        ?? ((UInt64(info.ftCreationTime.dwHighDateTime) << 32)
            | UInt64(info.ftCreationTime.dwLowDateTime))
    statInfo.pointee.st_ctim = FileTimeSpec(
        tv_sec: Int64(changeTicks / 10_000_000) - 11_644_473_600,
        tv_nsec: Int64(changeTicks % 10_000_000) * 100)
}

private func windowsChangeTime(_ handle: HANDLE) -> UInt64? {
    var basic = FILE_BASIC_INFO()
    guard GetFileInformationByHandleEx(
        handle, FileBasicInfo, &basic, DWORD(MemoryLayout<FILE_BASIC_INFO>.size))
    else { return nil }
    return UInt64(bitPattern: basic.ChangeTime.QuadPart)
}

private func windowsFinalPath(_ handle: HANDLE) -> String? {
    var buffer = [WCHAR](repeating: 0, count: 32_768)
    let length = buffer.withUnsafeMutableBufferPointer { units in
        GetFinalPathNameByHandleW(
            handle, units.baseAddress, DWORD(units.count), DWORD(FILE_NAME_NORMALIZED))
    }
    guard length > 0, length < DWORD(buffer.count) else { return nil }
    var path = buffer.withUnsafeBufferPointer {
        String(decodingCString: $0.baseAddress!, as: UTF16.self)
    }
    if path.hasPrefix("\\\\?\\UNC\\") {
        path = "\\\\" + path.dropFirst(8)
    } else if path.hasPrefix("\\\\?\\") {
        path = String(path.dropFirst(4))
    }
    return path
}

extension LibC {
    public static func open(_ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32 {
        let value = String(cString: path)
        guard let handle = openWindowsFile(value, directory: false) else { return -1 }
        return WindowsDescriptors.shared.add(handle: handle, path: value)
    }

    static func openat(
        _ dir: Int32, _ path: UnsafePointer<CChar>, _ flags: Int32
    ) -> Int32 {
        let leaf = String(cString: path)
        guard !leaf.isEmpty, leaf != ".", leaf != "..",
              !leaf.contains("/"), !leaf.contains("\\"),
              let parent = WindowsDescriptors.shared.get(dir),
              let parentPath = windowsFinalPath(parent.handle) else {
            errno = EINVAL
            return -1
        }
        let value = parentPath + "\\" + leaf
        guard let handle = openWindowsFile(value, directory: false) else { return -1 }
        return WindowsDescriptors.shared.add(handle: handle, path: value)
    }

    @discardableResult
    public static func close(_ fd: Int32) -> Int32 {
        guard let entry = WindowsDescriptors.shared.remove(fd) else {
            errno = EBADF
            return -1
        }
        return CloseHandle(entry.handle) ? 0 : -1
    }

    static func dup(_ fd: Int32) -> Int32 {
        guard let entry = WindowsDescriptors.shared.get(fd) else {
            errno = EBADF
            return -1
        }
        var duplicate: HANDLE? = nil
        guard DuplicateHandle(
            GetCurrentProcess(), entry.handle, GetCurrentProcess(), &duplicate,
            0, false, DWORD(DUPLICATE_SAME_ACCESS)), let duplicate else {
            windowsSetError(GetLastError())
            return -1
        }
        return WindowsDescriptors.shared.add(handle: duplicate, path: entry.path)
    }

    public static func read(
        _ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int
    ) -> Int {
        guard let entry = WindowsDescriptors.shared.get(fd), count >= 0 else {
            errno = EBADF
            return -1
        }
        guard count > 0 else { return 0 }
        var read: DWORD = 0
        guard buffer != nil,
              ReadFile(entry.handle, buffer, DWORD(count), &read, nil) else {
            windowsSetError(GetLastError())
            return -1
        }
        return Int(read)
    }

    static func pread(
        _ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int, _ offset: FileOffset
    ) -> Int {
        guard let entry = WindowsDescriptors.shared.get(fd), count >= 0, offset >= 0 else {
            errno = EBADF
            return -1
        }
        guard count > 0 else { return 0 }
        var overlapped = OVERLAPPED()
        overlapped.Offset = UInt32(truncatingIfNeeded: offset)
        overlapped.OffsetHigh = UInt32(truncatingIfNeeded: offset >> 32)
        var read: DWORD = 0
        guard buffer != nil,
              ReadFile(entry.handle, buffer, DWORD(count), &read, &overlapped) else {
            windowsSetError(GetLastError())
            return -1
        }
        return Int(read)
    }

    static func lseek(_ fd: Int32, _ offset: FileOffset, _ whence: Int32) -> FileOffset {
        guard let entry = WindowsDescriptors.shared.get(fd) else {
            errno = EBADF
            return -1
        }
        var distance = LARGE_INTEGER()
        distance.QuadPart = offset
        var result = LARGE_INTEGER()
        guard SetFilePointerEx(entry.handle, distance, &result, DWORD(whence)) else {
            windowsSetError(GetLastError())
            return -1
        }
        return result.QuadPart
    }

    public static func fstat(_ fd: Int32, _ info: UnsafeMutablePointer<FileStat>) -> Int32 {
        guard let entry = WindowsDescriptors.shared.get(fd) else {
            errno = EBADF
            return -1
        }
        var windowsInfo = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(entry.handle, &windowsInfo) else {
            windowsSetError(GetLastError())
            return -1
        }
        fillWindowsStat(entry.handle, windowsInfo, into: info)
        return 0
    }

    static func lstat(
        _ path: UnsafePointer<CChar>, _ info: UnsafeMutablePointer<FileStat>
    ) -> Int32 {
        let value = String(cString: path)
        guard let handle = openWindowsFile(
            value, directory: false, inspectReparsePoint: true) else { return -1 }
        defer { CloseHandle(handle) }
        var windowsInfo = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(handle, &windowsInfo) else {
            windowsSetError(GetLastError())
            return -1
        }
        fillWindowsStat(handle, windowsInfo, into: info)
        if windowsInfo.dwFileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
            info.pointee.st_mode = 0xa000
        }
        return 0
    }

    /// `stat` with the symlink followed, matching `fstatat(..., 0)` on POSIX:
    /// the handle describes the target, not the link.
    public static func stat(
        _ path: UnsafePointer<CChar>, _ info: UnsafeMutablePointer<FileStat>
    ) -> Int32 {
        let value = String(cString: path)
        guard let handle = openWindowsFile(value, directory: false, follow: true) else {
            return -1
        }
        defer { CloseHandle(handle) }
        var windowsInfo = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(handle, &windowsInfo) else {
            windowsSetError(GetLastError())
            return -1
        }
        fillWindowsStat(handle, windowsInfo, into: info)
        return 0
    }
}
#endif
