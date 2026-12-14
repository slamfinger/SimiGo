#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import Foundation

/// Why an entry could not be opened, in the three shapes the registry acts on.
enum LOCALBFileHostError: Error {
    case notFound
    case exists
    case other
}

/// What the opened entry says about itself, reduced to the trust questions the
/// registry asks of a journal, a lock or a key file.
///
/// `isPrivate` is the one place the two platforms differ. POSIX answers with
/// uid, link count and the group/world write bits - the mode is the boundary a
/// copy has to cross. Windows has no mode: the profile ACL inherited under the
/// managed root is what keeps another user out, so the link count and the
/// reparse attribute are what can still be checked here.
struct LOCALBFileFacts {
    let isRegular: Bool
    let isPrivate: Bool
    let size: Int64
}

#if os(Windows)
private func localbWithWidePath<T>(
    _ path: String, _ body: (UnsafePointer<WCHAR>) throws -> T
) rethrows -> T {
    var wide = Array(path.utf16)
    wide.append(0)
    return try wide.withUnsafeBufferPointer { try body($0.baseAddress!) }
}
#endif

/// The pinned root directory the journal lives in. POSIX keeps its descriptor
/// and opens children `openat`-relative; Windows has no such call, so the root
/// carries the path it was validated from and children are rebuilt from it.
struct LOCALBRoot {
    #if os(Windows)
    let handle: HANDLE
    let path: String
    #else
    let fd: Int32
    #endif
}

struct LOCALBFile {
    #if os(Windows)
    let handle: HANDLE
    #else
    let fd: Int32
    #endif
}

/// The file work the LOCALB stores do, in one shape for Darwin, Linux and
/// Windows. Call sites see the same values on every platform; only the calls
/// underneath change.
enum LOCALBFileHost {
    enum Access {
        case read
        case append
        case readWrite
    }

    enum Creation {
        case existing
        case openOrCreate
        case createNew
    }

    /// Opens the root directory itself, never what a link at that path points
    /// at. POSIX additionally checks the descriptor is this user's and has no
    /// group/world write bit; `narrowToOwnerOnly` is what lets the registry
    /// tighten a root it is about to write into without a read-only caller
    /// changing someone else's directory mode. Windows inherits the profile
    /// ACL, so the directory-type and reparse checks are what remain.
    static func openRoot(
        _ url: URL, createIfMissing: Bool, narrowToOwnerOnly: Bool
    ) throws -> LOCALBRoot {
        #if os(Windows)
        let path = url.standardizedFileURL.path
        var handle = localbOpenWindowsDirectory(path)
        if handle == nil {
            let code = GetLastError()
            let missing = code == DWORD(ERROR_FILE_NOT_FOUND)
                || code == DWORD(ERROR_PATH_NOT_FOUND)
            guard missing, createIfMissing else {
                throw missing ? LOCALBFileHostError.notFound : LOCALBFileHostError.other
            }
            do {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: true)
            } catch {
                throw LOCALBFileHostError.other
            }
            handle = localbOpenWindowsDirectory(path)
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else {
            throw LOCALBFileHostError.other
        }
        let info = try windowsInfo(handle)
        let directory = info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0
        let reparse = info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) != 0
        guard directory, !reparse else {
            _ = CloseHandle(handle)
            throw LOCALBFileHostError.other
        }
        return LOCALBRoot(handle: handle, path: path)
        #else
        var rootInfo = stat()
        if lstat(url.path, &rootInfo) == 0 {
            guard (rootInfo.st_mode & S_IFMT) == S_IFDIR else {
                throw LOCALBFileHostError.other
            }
        } else {
            let code = errno
            guard code == ENOENT else { throw LOCALBFileHostError.other }
            guard createIfMissing else { throw LOCALBFileHostError.notFound }
            do {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            } catch {
                throw LOCALBFileHostError.other
            }
            guard lstat(url.path, &rootInfo) == 0,
                  (rootInfo.st_mode & S_IFMT) == S_IFDIR else {
                throw LOCALBFileHostError.other
            }
        }
        // Anchor the open to the validated directory; O_NOFOLLOW on the final
        // component alone does not protect a symlinked root.
        let fd = localbPOSIXOpenDirectory(url.path)
        guard fd >= 0 else { throw LOCALBFileHostError.other }
        var openedRoot = stat()
        guard fstat(fd, &openedRoot) == 0,
              (openedRoot.st_mode & S_IFMT) == S_IFDIR,
              openedRoot.st_dev == rootInfo.st_dev,
              openedRoot.st_ino == rootInfo.st_ino,
              openedRoot.st_uid == geteuid(),
              (openedRoot.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
            localbPOSIXClose(fd)
            throw LOCALBFileHostError.other
        }
        if narrowToOwnerOnly, fchmod(fd, 0o700) != 0 {
            localbPOSIXClose(fd)
            throw LOCALBFileHostError.other
        }
        return LOCALBRoot(fd: fd)
        #endif
    }

    static func closeRoot(_ root: LOCALBRoot) {
        #if os(Windows)
        _ = CloseHandle(root.handle)
        #else
        localbPOSIXClose(root.fd)
        #endif
    }

    /// Opens `name` inside the pinned root, never a link planted at that name.
    /// On Windows the child path is rebuilt from the root's validated path
    /// while the root handle is held open.
    static func open(
        _ name: String, in root: LOCALBRoot, access: Access, creation: Creation
    ) throws -> LOCALBFile {
        #if os(Windows)
        let child = (root.path as NSString).appendingPathComponent(name)
        let desired: DWORD
        switch access {
        case .read: desired = DWORD(GENERIC_READ)
        // Appends are serialized by the registry lock, so an ordinary write
        // handle positioned at the end is enough; `FILE_APPEND_DATA` alone
        // cannot flush, and `FILE_WRITE_DATA` beside it would turn the append
        // back into a positioned write.
        case .append: desired = DWORD(GENERIC_WRITE)
        case .readWrite: desired = DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE)
        }
        let disposition: DWORD
        switch creation {
        case .existing: disposition = DWORD(OPEN_EXISTING)
        case .openOrCreate: disposition = DWORD(OPEN_ALWAYS)
        case .createNew: disposition = DWORD(CREATE_NEW)
        }
        let handle = localbWithWidePath(child) { widePath in
            CreateFileW(
                widePath, desired,
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil, disposition, DWORD(FILE_FLAG_OPEN_REPARSE_POINT), nil)
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else {
            switch GetLastError() {
            case DWORD(ERROR_FILE_NOT_FOUND), DWORD(ERROR_PATH_NOT_FOUND):
                throw LOCALBFileHostError.notFound
            case DWORD(ERROR_FILE_EXISTS), DWORD(ERROR_ALREADY_EXISTS):
                throw LOCALBFileHostError.exists
            default:
                throw LOCALBFileHostError.other
            }
        }
        if case .append = access {
            var end = LARGE_INTEGER()
            end.QuadPart = 0
            guard SetFilePointerEx(
                handle, end, nil, DWORD(FILE_END)) else {
                _ = CloseHandle(handle)
                throw LOCALBFileHostError.other
            }
        }
        return LOCALBFile(handle: handle)
        #else
        var flags: Int32
        switch access {
        case .read: flags = O_RDONLY
        case .append: flags = O_WRONLY | O_APPEND
        case .readWrite: flags = O_RDWR
        }
        switch creation {
        case .existing: break
        case .openOrCreate: flags |= O_CREAT
        case .createNew: flags |= O_CREAT | O_EXCL
        }
        // O_NONBLOCK matters only for a non-regular file planted at the name:
        // it must fail the post-open type check, never be waited on.
        flags |= O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        let fd = name.withCString { openat(root.fd, $0, flags, mode_t(0o600)) }
        guard fd >= 0 else {
            switch errno {
            case ENOENT: throw LOCALBFileHostError.notFound
            case EEXIST: throw LOCALBFileHostError.exists
            default: throw LOCALBFileHostError.other
            }
        }
        return LOCALBFile(fd: fd)
        #endif
    }

    static func facts(of file: LOCALBFile) throws -> LOCALBFileFacts {
        #if os(Windows)
        let info = try windowsInfo(file.handle)
        let attributes = info.dwFileAttributes
        let directory = attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0
        let reparse = attributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) != 0
        return LOCALBFileFacts(
            isRegular: !directory && !reparse,
            isPrivate: !reparse && info.nNumberOfLinks == 1,
            size: (Int64(info.nFileSizeHigh) << 32) | Int64(info.nFileSizeLow))
        #else
        var info = stat()
        guard fstat(file.fd, &info) == 0 else { throw LOCALBFileHostError.other }
        return LOCALBFileFacts(
            isRegular: (info.st_mode & S_IFMT) == S_IFREG,
            isPrivate: info.st_uid == geteuid()
                && info.st_nlink == 1
                && (info.st_mode & (S_IWGRP | S_IWOTH)) == 0,
            size: Int64(info.st_size))
        #endif
    }

    /// The lock sits on one byte of the lock file. Windows byte-range locks are
    /// mandatory, so a range is used rather than the whole file; POSIX `flock`
    /// has no offsets. Both wait for a held lock, the way `flock` does without
    /// `LOCK_NB`.
    static func lock(_ file: LOCALBFile, exclusive: Bool) throws {
        #if os(Windows)
        var overlapped = OVERLAPPED()
        let flags = exclusive ? DWORD(LOCKFILE_EXCLUSIVE_LOCK) : 0
        guard LockFileEx(file.handle, flags, 0, 1, 0, &overlapped) else {
            throw LOCALBFileHostError.other
        }
        #else
        guard flock(file.fd, exclusive ? LOCK_EX : LOCK_SH) == 0 else {
            throw LOCALBFileHostError.other
        }
        #endif
    }

    static func unlock(_ file: LOCALBFile) {
        #if os(Windows)
        var overlapped = OVERLAPPED()
        _ = UnlockFileEx(file.handle, 0, 1, 0, &overlapped)
        #else
        _ = flock(file.fd, LOCK_UN)
        #endif
    }

    /// Reads up to `count` bytes. `0` is end of file, `-1` is an I/O failure.
    static func read(
        _ file: LOCALBFile, into base: UnsafeMutableRawPointer, count: Int
    ) -> Int {
        #if os(Windows)
        var read = DWORD(0)
        guard ReadFile(file.handle, base, DWORD(count), &read, nil) else {
            return GetLastError() == DWORD(ERROR_HANDLE_EOF) ? 0 : -1
        }
        return Int(read)
        #else
        return localbPOSIXRead(file.fd, base, count)
        #endif
    }

    static func write(
        _ file: LOCALBFile, from base: UnsafeRawPointer, count: Int
    ) -> Int {
        #if os(Windows)
        var written = DWORD(0)
        guard WriteFile(file.handle, base, DWORD(count), &written, nil) else {
            return -1
        }
        return Int(written)
        #else
        return localbPOSIXWrite(file.fd, base, count)
        #endif
    }

    static func sync(_ file: LOCALBFile) throws {
        #if os(Windows)
        guard FlushFileBuffers(file.handle) else { throw LOCALBFileHostError.other }
        #else
        guard fsync(file.fd) == 0 else { throw LOCALBFileHostError.other }
        #endif
    }

    /// Windows has no directory fsync; the entry either reached the directory
    /// index or it did not, and there is no call to force the second answer.
    static func syncDirectory(_ root: LOCALBRoot) throws {
        #if os(Windows)
        _ = root
        #else
        guard fsync(root.fd) == 0 else { throw LOCALBFileHostError.other }
        #endif
    }

    static func close(_ file: LOCALBFile) {
        #if os(Windows)
        _ = CloseHandle(file.handle)
        #else
        localbPOSIXClose(file.fd)
        #endif
    }

    #if os(Windows)
    private static func localbOpenWindowsDirectory(_ path: String) -> HANDLE? {
        let handle = localbWithWidePath(path) { widePath in
            CreateFileW(
                widePath, DWORD(GENERIC_READ),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE),
                nil, DWORD(OPEN_EXISTING),
                DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT),
                nil)
        }
        // `CreateFileW` reports failure as `INVALID_HANDLE_VALUE`, not nil, so
        // the caller's "missing?" branch would never see it otherwise.
        guard let handle, handle != INVALID_HANDLE_VALUE else { return nil }
        return handle
    }

    private static func windowsInfo(_ handle: HANDLE?) throws -> BY_HANDLE_FILE_INFORMATION {
        var info = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(handle, &info) else {
            throw LOCALBFileHostError.other
        }
        return info
    }
    #endif
}

#if canImport(Darwin)
private func localbPOSIXClose(_ fd: Int32) {
    _ = Darwin.close(fd)
}

private func localbPOSIXOpenDirectory(_ path: String) -> Int32 {
    path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
}

private func localbPOSIXRead(
    _ fd: Int32, _ base: UnsafeMutableRawPointer, _ count: Int
) -> Int {
    Darwin.read(fd, base, count)
}

private func localbPOSIXWrite(
    _ fd: Int32, _ base: UnsafeRawPointer, _ count: Int
) -> Int {
    Darwin.write(fd, base, count)
}
#elseif canImport(Glibc)
private func localbPOSIXClose(_ fd: Int32) {
    _ = Glibc.close(fd)
}

private func localbPOSIXOpenDirectory(_ path: String) -> Int32 {
    path.withCString { Glibc.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
}

private func localbPOSIXRead(
    _ fd: Int32, _ base: UnsafeMutableRawPointer, _ count: Int
) -> Int {
    Glibc.read(fd, base, count)
}

private func localbPOSIXWrite(
    _ fd: Int32, _ base: UnsafeRawPointer, _ count: Int
) -> Int {
    Glibc.write(fd, base, count)
}
#endif
