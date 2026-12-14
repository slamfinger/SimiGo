#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import Foundation

#if canImport(Darwin)
/// `DIR` is nameable on Darwin; the Linux Glibc module imports it as an opaque
/// pointer, which is what `fdopendir` / `readdir` / `closedir` accept there.
private typealias DirectoryStream = UnsafeMutablePointer<DIR>
#else
private typealias DirectoryStream = OpaquePointer
#endif

#if os(Windows)
/// `CreateFileW` and friends take UTF-16 paths; `withCString` hands out C
/// characters, which they refuse.
private func withWidePath<T>(
    _ path: String, _ body: (UnsafePointer<WCHAR>) throws -> T
) rethrows -> T {
    var wide = Array(path.utf16)
    wide.append(0)
    return try wide.withUnsafeBufferPointer { try body($0.baseAddress!) }
}

#endif

/// One shape for the descriptor work this package does on either platform.
///
/// POSIX has descriptor-relative opens (`openat`) and a `stat` that names the
/// object; Windows has neither, so its descriptor carries the path it was opened
/// from and its identity comes from the handle, not the path. Call sites see the
/// same values either way.
struct PlatformDescriptor: @unchecked Sendable {
    #if os(Windows)
    let handle: HANDLE
    let path: String
    let directory: Bool
    #else
    let fd: Int32
    #endif
}

/// What `stat` says about an entry, reduced to the questions this package asks.
struct FileIdentity: Sendable {
    let isDirectory: Bool
    let isRegular: Bool
    let isSymlink: Bool
    /// POSIX only. Windows has no uid; ownership there is the profile ACL the
    /// file inherited, so `PlatformFile.isOwnedByCurrentUser` answers true.
    let ownerID: UInt32
    /// POSIX permission bits. Windows reports 0: there is no mode to compare a
    /// group/world bit against, the inherited ACL is the answer there.
    let mode: UInt32
    let linkCount: UInt64
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let modified: Date
    let created: Date?
}

enum PlatformFileError: Error {
    case notFound
    case alreadyExists
    case accessDenied
    case interrupted
    case notDirectory
    case invalidArgument
    case io(String)
}

enum PlatformFile {
    /// Open a directory without following a symlink at the leaf. The handle is
    /// owned by the caller.
    static func openDirectory(_ path: String) throws -> PlatformDescriptor {
        #if os(Windows)
        let handle = withWidePath(path) { widePath in
            CreateFileW(
                widePath, DWORD(GENERIC_READ),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE),
                nil, DWORD(OPEN_EXISTING),
                DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT), nil)
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else {
            throw windowsError()
        }
        let identity = try identity(of: PlatformDescriptor(
            handle: handle, path: path, directory: true))
        guard identity.isDirectory, !identity.isSymlink else {
            close(PlatformDescriptor(handle: handle, path: path, directory: true))
            throw PlatformFileError.notDirectory
        }
        return PlatformDescriptor(handle: handle, path: path, directory: true)
        #else
        let descriptor = path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard descriptor >= 0 else { throw posixError() }
        return PlatformDescriptor(fd: descriptor)
        #endif
    }

    /// Open `name` inside an already-pinned directory. On POSIX this is
    /// `openat`, so a parent substitution cannot redirect it; on Windows the
    /// child path is rebuilt from the parent's path while the parent handle is
    /// held open (share mode excludes delete), and the leaf is opened with
    /// `FILE_FLAG_OPEN_REPARSE_POINT` so a link is refused, not followed.
    ///
    /// The leaf itself is shared for delete, the way POSIX poses no sharing
    /// rule at all: the atomic publish pattern writes a temporary file and
    /// renames it while this descriptor is still open, and Windows will not
    /// rename a file whose only open handle refuses delete.
    static func openFile(
        named name: String, in directory: PlatformDescriptor,
        create: Bool, exclusive: Bool, writable: Bool
    ) throws -> PlatformDescriptor {
        #if os(Windows)
        let child = (directory.path as NSString).appendingPathComponent(name)
        let access = writable
            ? DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE) : DWORD(GENERIC_READ)
        let disposition = exclusive
            ? DWORD(CREATE_NEW) : (create ? DWORD(OPEN_ALWAYS) : DWORD(OPEN_EXISTING))
        let handle = withWidePath(child) { widePath in
            CreateFileW(
                widePath, access,
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil, disposition, DWORD(FILE_FLAG_OPEN_REPARSE_POINT), nil)
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else { throw windowsError() }
        let descriptor = PlatformDescriptor(handle: handle, path: child, directory: false)
        let identity = try identity(of: descriptor)
        guard identity.isRegular else {
            close(descriptor)
            throw PlatformFileError.invalidArgument
        }
        return descriptor
        #else
        var flags: Int32 = writable ? O_RDWR : O_RDONLY
        if exclusive {
            flags |= O_CREAT | O_EXCL
        } else if create {
            flags |= O_CREAT
        }
        // O_NONBLOCK matters only for a non-regular entry planted at the name:
        // it must fail the post-open type check, never block.
        flags |= O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        let descriptor = name.withCString {
            openat(directory.fd, $0, flags, mode_t(0o600))
        }
        guard descriptor >= 0 else { throw posixError() }
        return PlatformDescriptor(fd: descriptor)
        #endif
    }

    /// Open a child *directory* by name under an already-pinned directory, with
    /// the same no-follow rule at that one component. Callers walk a path
    /// component by component with this, which is what replaces `openat(O_DIRECTORY)`
    /// on Windows.
    static func openSubdirectory(
        _ name: String, in parent: PlatformDescriptor
    ) throws -> PlatformDescriptor {
        #if os(Windows)
        let child = (parent.path as NSString).appendingPathComponent(name)
        let handle = withWidePath(child) { widePath in
            CreateFileW(
                widePath, DWORD(GENERIC_READ),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE),
                nil, DWORD(OPEN_EXISTING),
                DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT), nil)
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else { throw windowsError() }
        let descriptor = PlatformDescriptor(handle: handle, path: child, directory: true)
        guard let identity = try? identity(of: descriptor),
              identity.isDirectory, !identity.isSymlink else {
            close(descriptor)
            throw PlatformFileError.notDirectory
        }
        return descriptor
        #else
        let descriptor = name.withCString {
            openat(parent.fd, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard descriptor >= 0 else { throw posixError() }
        return PlatformDescriptor(fd: descriptor)
        #endif
    }

    /// One-shot listing of an open directory. Takes ownership of the
    /// descriptor, the way `fdopendir` does on POSIX.
    ///
    /// An iterator, not an array: the scan budget has to stop the read itself,
    /// so the next name is fetched only when it is asked for.
    final class DirectoryList {
        #if os(Windows)
        private var handle: HANDLE?
        private var pending: WIN32_FIND_DATAW?
        #else
        private var stream: DirectoryStream?
        #endif
        private let directory: PlatformDescriptor

        init(_ directory: PlatformDescriptor) throws {
            self.directory = directory
            #if os(Windows)
            var data = WIN32_FIND_DATAW()
            let pattern = (directory.path as NSString).appendingPathComponent("*")
            let handle = withWidePath(pattern) { FindFirstFileW($0, &data) }
            guard let handle, handle != INVALID_HANDLE_VALUE else {
                let error = windowsError()
                close(directory)
                throw error
            }
            self.handle = handle
            self.pending = data
            #else
            guard let stream = fdopendir(directory.fd) else {
                let error = posixError()
                close(directory)
                throw error
            }
            self.stream = stream
            #endif
        }

        /// The next entry name, `.` and `..` included. `nil` means the listing
        /// ended; a failure mid-stream throws instead of ending.
        func next() throws -> String? {
            #if os(Windows)
            guard var current = pending, let handle else { return nil }
            pending = nil
            var following = WIN32_FIND_DATAW()
            if FindNextFileW(handle, &following) {
                pending = following
            } else {
                let code = GetLastError()
                if code != DWORD(ERROR_NO_MORE_FILES) { throw windowsError(code) }
            }
            return withUnsafePointer(to: &current.cFileName) { name in
                name.withMemoryRebound(to: WCHAR.self, capacity: 260) {
                    String(decodingCString: $0, as: UTF16.self)
                }
            }
            #else
            guard let stream else { return nil }
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw posixError() }
                return nil
            }
            var record = entry.pointee
            return withUnsafeBytes(of: &record.d_name) { buffer in
                String(cString: buffer.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            #endif
        }

        deinit {
            #if os(Windows)
            if let handle { _ = FindClose(handle) }
            close(directory)
            #else
            if let stream {
                closedir(stream)
            } else {
                close(directory)
            }
            #endif
        }
    }

    static func identity(of descriptor: PlatformDescriptor) throws -> FileIdentity {
        #if os(Windows)
        var info = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(descriptor.handle, &info) else {
            throw windowsError()
        }
        let attributes = info.dwFileAttributes
        let directory = attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0
        return FileIdentity(
            isDirectory: directory,
            isRegular: !directory && attributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) == 0,
            isSymlink: attributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) != 0,
            ownerID: 0,
            mode: 0,
            linkCount: UInt64(info.nNumberOfLinks),
            device: UInt64(info.dwVolumeSerialNumber),
            inode: (UInt64(info.nFileIndexHigh) << 32) | UInt64(info.nFileIndexLow),
            size: (Int64(info.nFileSizeHigh) << 32) | Int64(info.nFileSizeLow),
            modified: date(from: info.ftLastWriteTime),
            created: date(from: info.ftCreationTime))
        #else
        var info = stat()
        guard fstat(descriptor.fd, &info) == 0 else { throw posixError() }
        return identity(from: info)
        #endif
    }

    /// `lstat`: identity of the entry itself, never of what it points at.
    /// `nil` means the entry does not exist.
    static func identityOfPath(_ path: String) throws -> FileIdentity? {
        #if os(Windows)
        // The identity has to come from a handle: the volume serial and file
        // index are what the caller compares an opened handle against, and
        // attributes alone carry neither. OPEN_REPARSE_POINT keeps this an
        // lstat: the entry itself, not what a link points at.
        let handle = withWidePath(path) { widePath in
            CreateFileW(
                widePath, DWORD(FILE_READ_ATTRIBUTES),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil, DWORD(OPEN_EXISTING),
                DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT), nil)
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else {
            let error = windowsError()
            if case PlatformFileError.notFound = error { return nil }
            throw error
        }
        defer { _ = CloseHandle(handle) }
        return try identity(of: PlatformDescriptor(
            handle: handle, path: path, directory: false))
        #else
        var info = stat()
        let status = path.withCString { lstat($0, &info) }
        if status == 0 { return identity(from: info) }
        if errno == ENOENT { return nil }
        throw posixError()
        #endif
    }

    /// The directory is about to hold state this user owns: restrict it on
    /// POSIX. Windows inherits the profile ACL, which is already user-only.
    static func secureDirectory(_ descriptor: PlatformDescriptor) throws {
        #if os(Windows)
        _ = descriptor
        #else
        guard fchmod(descriptor.fd, 0o700) == 0 else { throw posixError() }
        #endif
    }

    static func secureFile(_ descriptor: PlatformDescriptor) throws {
        #if os(Windows)
        _ = descriptor
        #else
        guard fchmod(descriptor.fd, 0o600) == 0 else { throw posixError() }
        #endif
    }

    /// Offset of the single byte the lease lock covers. Windows byte-range
    /// locks are mandatory: another handle, in this process included, cannot
    /// read a locked byte. The file's contents are the holder's pid, read as a
    /// diagnostic while the lock is held, so the lock sits far past anything
    /// this file holds. POSIX `flock` has no offsets.
    private static let leaseLockOffset: UInt64 = 1 << 20

    /// Non-blocking exclusive lock. `false` means another runner holds it.
    static func tryLockExclusive(_ descriptor: PlatformDescriptor) throws -> Bool {
        #if os(Windows)
        var overlapped = OVERLAPPED()
        overlapped.Offset = DWORD(truncatingIfNeeded: leaseLockOffset)
        overlapped.OffsetHigh = DWORD(truncatingIfNeeded: leaseLockOffset >> 32)
        let locked = LockFileEx(
            descriptor.handle,
            DWORD(LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY),
            0, 1, 0, &overlapped)
        if locked { return true }
        let error = GetLastError()
        if error == DWORD(ERROR_LOCK_VIOLATION) { return false }
        throw windowsError(error)
        #else
        if flock(descriptor.fd, LOCK_EX | LOCK_NB) == 0 { return true }
        if errno == EWOULDBLOCK { return false }
        throw posixError()
        #endif
    }

    static func truncate(_ descriptor: PlatformDescriptor) throws {
        #if os(Windows)
        var origin = LARGE_INTEGER()
        origin.QuadPart = 0
        guard SetFilePointerEx(descriptor.handle, origin, nil, DWORD(FILE_BEGIN)) else {
            throw windowsError()
        }
        guard SetEndOfFile(descriptor.handle) else { throw windowsError() }
        #else
        guard ftruncate(descriptor.fd, 0) == 0 else { throw posixError() }
        #endif
    }

    /// Identity of the entry `name` inside `parent`, never of what a link there
    /// points at: POSIX `fstatat(AT_SYMLINK_NOFOLLOW)`, Windows the child path
    /// opened with `OPEN_REPARSE_POINT`. `nil` means the entry does not exist.
    static func identityOfEntry(
        named name: String, in parent: PlatformDescriptor
    ) throws -> FileIdentity? {
        #if os(Windows)
        return try identityOfPath(
            (parent.path as NSString).appendingPathComponent(name))
        #else
        var info = stat()
        let status = name.withCString {
            fstatat(parent.fd, $0, &info, AT_SYMLINK_NOFOLLOW)
        }
        if status == 0 { return identity(from: info) }
        if errno == ENOENT { return nil }
        throw posixError()
        #endif
    }

    static func createDirectory(named name: String, in parent: PlatformDescriptor) throws {
        #if os(Windows)
        let child = (parent.path as NSString).appendingPathComponent(name)
        guard withWidePath(child, { CreateDirectoryW($0, nil) }) else {
            throw windowsError()
        }
        #else
        let status = name.withCString { mkdirat(parent.fd, $0, mode_t(0o700)) }
        guard status == 0 else { throw posixError() }
        #endif
    }

    /// Remove a non-directory entry. POSIX `unlinkat(…, 0)`, Windows
    /// `DeleteFileW`; neither follows a link at the name.
    static func removeFile(named name: String, in parent: PlatformDescriptor) throws {
        #if os(Windows)
        let child = (parent.path as NSString).appendingPathComponent(name)
        guard withWidePath(child, { DeleteFileW($0) }) else { throw windowsError() }
        #else
        let status = name.withCString { unlinkat(parent.fd, $0, 0) }
        guard status == 0 else { throw posixError() }
        #endif
    }

    /// Move `source` under `destination` and refuse an existing name there.
    ///
    /// Darwin has `renameatx_np(RENAME_EXCL)`. Linux has no `renameat2` in the
    /// Swift Glibc module, so it links first (which refuses an existing name)
    /// and unlinks the source; a crash between the two leaves both names, and
    /// every caller here already treats "both exist" as refuse-and-report.
    /// Windows `MoveFileExW` without `MOVEFILE_REPLACE_EXISTING`.
    static func renameExclusive(
        _ source: String, in sourceDirectory: PlatformDescriptor,
        to destination: String, in destinationDirectory: PlatformDescriptor
    ) throws {
        #if os(Windows)
        let from = (sourceDirectory.path as NSString).appendingPathComponent(source)
        let to = (destinationDirectory.path as NSString).appendingPathComponent(destination)
        guard withWidePath(from, { fromPath in
            withWidePath(to) { toPath in
                MoveFileExW(fromPath, toPath, 0)
            }
        }) else {
            throw windowsError()
        }
        #else
        let status: Int32
        #if canImport(Darwin)
        status = source.withCString { sourceName in
            destination.withCString { destinationName in
                renameatx_np(
                    sourceDirectory.fd, sourceName,
                    destinationDirectory.fd, destinationName, UInt32(RENAME_EXCL))
            }
        }
        #else
        let linked = source.withCString { sourceName in
            destination.withCString { destinationName in
                linkat(sourceDirectory.fd, sourceName,
                       destinationDirectory.fd, destinationName, 0)
            }
        }
        guard linked == 0 else { throw posixError() }
        status = source.withCString {
            unlinkat(sourceDirectory.fd, $0, 0)
        }
        #endif
        guard status == 0 else { throw posixError() }
        #endif
    }

    /// Flush one entry's bytes to the volume. A directory on Windows cannot be
    /// opened for flushing, so `syncDirectory` there answers without work —
    /// the rename/create that preceded it is already ordered by the file system.
    static func sync(_ descriptor: PlatformDescriptor) throws {
        #if os(Windows)
        guard FlushFileBuffers(descriptor.handle) else { throw windowsError() }
        #else
        guard fsync(descriptor.fd) == 0 else { throw posixError() }
        #endif
    }

    static func syncDirectory(_ descriptor: PlatformDescriptor) throws {
        #if os(Windows)
        _ = descriptor
        #else
        guard fsync(descriptor.fd) == 0 else { throw posixError() }
        #endif
    }

    static func write(_ data: Data, to descriptor: PlatformDescriptor) throws {
        #if os(Windows)
        var written: DWORD = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else {
                throw PlatformFileError.invalidArgument
            }
            guard WriteFile(descriptor.handle, base, DWORD(raw.count), &written, nil),
                  Int(written) == raw.count else {
                throw windowsError()
            }
        }
        #else
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else {
                throw PlatformFileError.invalidArgument
            }
            var offset = 0
            while offset < raw.count {
                let count = systemWrite(
                    descriptor.fd, base.advanced(by: offset), raw.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw posixError()
                }
                guard count > 0 else { throw PlatformFileError.io("write made no progress") }
                offset += count
            }
        }
        #endif
    }

    /// Bounded read from an offset, stopping at end of file.
    static func read(
        _ descriptor: PlatformDescriptor, offset: Int64, limit: Int
    ) throws -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: min(64 * 1024, max(1, limit)))
        while result.count < limit {
            let requested = min(buffer.count, limit - result.count)
            #if os(Windows)
            var origin = LARGE_INTEGER()
            origin.QuadPart = Int64(offset + Int64(result.count))
            var read: DWORD = 0
            guard SetFilePointerEx(descriptor.handle, origin, nil, DWORD(FILE_BEGIN)) else {
                throw windowsError()
            }
            let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                return ReadFile(descriptor.handle, base, DWORD(requested), &read, nil)
            }
            guard ok else { throw windowsError() }
            #else
            let read = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return pread(
                    descriptor.fd, base, requested,
                    off_t(offset + Int64(result.count)))
            }
            if read < 0 {
                if errno == EINTR { continue }
                throw posixError()
            }
            #endif
            if read <= 0 { break }
            result.append(contentsOf: buffer.prefix(Int(read)))
        }
        return result
    }

    static func close(_ descriptor: PlatformDescriptor) {
        #if os(Windows)
        _ = CloseHandle(descriptor.handle)
        #else
        _ = systemClose(descriptor.fd)
        #endif
    }

    #if !os(Windows)
    private static func systemWrite(
        _ descriptor: Int32, _ buffer: UnsafeRawPointer, _ count: Int
    ) -> Int {
        #if canImport(Darwin)
        return Darwin.write(descriptor, buffer, count)
        #else
        return Glibc.write(descriptor, buffer, count)
        #endif
    }

    private static func systemClose(_ descriptor: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.close(descriptor)
        #else
        return Glibc.close(descriptor)
        #endif
    }
    #endif

    static func isOwnedByCurrentUser(_ identity: FileIdentity) -> Bool {
        #if os(Windows)
        _ = identity
        return true
        #else
        return identity.ownerID == geteuid()
        #endif
    }

    // MARK: - Platform detail

    #if os(Windows)
    private static func date(from fileTime: FILETIME) -> Date {
        let ticks = (UInt64(fileTime.dwHighDateTime) << 32) | UInt64(fileTime.dwLowDateTime)
        // FILETIME counts 100 ns ticks from 1601-01-01; Unix time starts 11644473600 s later.
        return Date(timeIntervalSince1970: Double(ticks) / 10_000_000 - 11_644_473_600)
    }

    private static func windowsError(_ code: DWORD = GetLastError()) -> PlatformFileError {
        switch code {
        case DWORD(ERROR_FILE_NOT_FOUND), DWORD(ERROR_PATH_NOT_FOUND):
            return .notFound
        case DWORD(ERROR_ALREADY_EXISTS), DWORD(ERROR_FILE_EXISTS):
            return .alreadyExists
        case DWORD(ERROR_ACCESS_DENIED), DWORD(ERROR_SHARING_VIOLATION):
            return .accessDenied
        default:
            return .io("windows error \(code)")
        }
    }
    #else
    private static func identity(from info: stat) -> FileIdentity {
        let mode = info.st_mode & S_IFMT
        #if canImport(Darwin)
        let modified = Date(
            timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
        let created = Date(
            timeIntervalSince1970: Double(info.st_birthtimespec.tv_sec)
                + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000)
        #else
        let modified = Date(
            timeIntervalSince1970: Double(info.st_mtim.tv_sec)
                + Double(info.st_mtim.tv_nsec) / 1_000_000_000)
        let created: Date? = nil
        #endif
        return FileIdentity(
            isDirectory: mode == S_IFDIR,
            isRegular: mode == S_IFREG,
            isSymlink: mode == S_IFLNK,
            ownerID: info.st_uid,
            mode: UInt32(info.st_mode),
            linkCount: UInt64(info.st_nlink),
            device: UInt64(info.st_dev),
            inode: UInt64(info.st_ino),
            size: Int64(info.st_size),
            modified: modified,
            created: created)
    }

    /// POSIX errno, mapped to the same values the Windows branch reports, so a
    /// call site can branch on the error instead of on a platform constant.
    private static func posixError() -> PlatformFileError {
        switch errno {
        case ENOENT:
            return .notFound
        case EEXIST:
            return .alreadyExists
        case EACCES, EPERM:
            return .accessDenied
        case EINTR:
            return .interrupted
        case ENOTDIR:
            return .notDirectory
        case EINVAL, ELOOP:
            return .invalidArgument
        default:
            return .io(String(cString: strerror(errno)))
        }
    }
    #endif
}
