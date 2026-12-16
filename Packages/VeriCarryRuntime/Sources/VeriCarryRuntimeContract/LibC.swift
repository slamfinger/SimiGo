// The one place this package names the platform C library.
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import Foundation

#if canImport(Darwin)
public typealias FileStat = Darwin.stat
public typealias FileOffset = Darwin.off_t
public typealias FileTimeSpec = Darwin.timespec
public typealias FileMode = Darwin.mode_t
#elseif canImport(Glibc)
public typealias FileStat = Glibc.stat
public typealias FileOffset = Glibc.off_t
public typealias FileTimeSpec = Glibc.timespec
public typealias FileMode = Glibc.mode_t
#elseif canImport(WinSDK)
public typealias FileOffset = Int64
public typealias FileMode = UInt16
public struct FileTimeSpec {
    public var tv_sec: Int64
    public var tv_nsec: Int64

    public init(tv_sec: Int64, tv_nsec: Int64) {
        self.tv_sec = tv_sec
        self.tv_nsec = tv_nsec
    }
}
public struct FileStat {
    public var st_dev: Int32 = 0
    public var st_ino: UInt64 = 0
    public var st_mode: FileMode = 0
    public var st_nlink: UInt16 = 1
    public var st_size: Int64 = 0
    public var st_atim = FileTimeSpec(tv_sec: 0, tv_nsec: 0)
    public var st_mtim = FileTimeSpec(tv_sec: 0, tv_nsec: 0)
    public var st_ctim = FileTimeSpec(tv_sec: 0, tv_nsec: 0)

    public init() {}
}
#endif

public enum LibC {
    static var openDirectoryFlags: Int32 {
        #if canImport(Darwin) || canImport(Glibc)
        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        #else
        0
        #endif
    }

    public static var openFileFlags: Int32 {
        #if canImport(Darwin) || canImport(Glibc)
        O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        #else
        0
        #endif
    }

    public static var fileTypeMask: FileMode {
        #if canImport(Darwin) || canImport(Glibc)
        S_IFMT
        #else
        0xf000
        #endif
    }

    static var directoryMode: FileMode {
        #if canImport(Darwin) || canImport(Glibc)
        S_IFDIR
        #else
        0x4000
        #endif
    }

    public static var regularFileMode: FileMode {
        #if canImport(Darwin) || canImport(Glibc)
        S_IFREG
        #else
        0x8000
        #endif
    }

    static var symbolicLinkMode: FileMode {
        #if canImport(Darwin) || canImport(Glibc)
        S_IFLNK
        #else
        0xa000
        #endif
    }

    static let seekSet: Int32 = SEEK_SET

    public static var lastErrorCode: Int32 { errno }

    static func errorMessage(_ code: Int32) -> String {
        #if canImport(Darwin) || canImport(Glibc)
        String(cString: strerror(code))
        #else
        String("Windows error \(code)")
        #endif
    }

    public static func isInterrupted(_ code: Int32) -> Bool {
        code == EINTR
    }

    static let unavailableErrorCodes: [Int32] = {
        #if os(Windows)
        // The C runtime has no EHOSTDOWN/EHOSTUNREACH; Winsock reports those
        // conditions with WSA codes that never reach `errno`.
        return [
            ENOENT, ENOTDIR, EACCES, EPERM, EIO, ENOTCONN, ETIMEDOUT,
            Int32(WSAEHOSTDOWN), Int32(WSAEHOSTUNREACH), Int32(WSAENETDOWN),
            ENODEV, ENXIO,
        ]
        #else
        return [
            ENOENT, ENOTDIR, EACCES, EPERM, EIO, ENOTCONN, ETIMEDOUT,
            EHOSTDOWN, EHOSTUNREACH, ENETDOWN, ENODEV, ENXIO,
        ]
        #endif
    }()

    #if os(Windows)
    // The CRT has no ELOOP. This value is private to the package: the Windows
    // file layer writes it into `errno` when it refuses a reparse point, so the
    // POSIX-shaped callers classify the refusal the same way on every platform.
    static let symlinkLoopErrorCode: Int32 = 114
    #else
    static let symlinkLoopErrorCode: Int32 = ELOOP
    #endif

    static func isUnavailable(_ code: Int32) -> Bool {
        unavailableErrorCodes.contains(code)
    }

    static func pathsEqual(_ lhs: String, _ rhs: String) -> Bool {
        #if os(Windows)
        lhs.caseInsensitiveCompare(rhs) == .orderedSame
        #else
        lhs == rhs
        #endif
    }

    /// True when the entry is owned by the user this process runs as.
    /// Windows has no POSIX owner id on the stat surface it fills, and every
    /// path there is opened through this package's own resolver, which refuses
    /// reparse points, so the check has nothing left to compare.
    public static func isOwnedByCurrentUser(_ info: FileStat) -> Bool {
        #if os(Windows)
        true
        #else
        info.st_uid == getuid()
        #endif
    }

    static func realpath(_ path: String) -> String? {
        #if canImport(Darwin) || canImport(Glibc)
        let resolved = path.withCString {
            #if canImport(Darwin)
            Darwin.realpath($0, nil)
            #else
            Glibc.realpath($0, nil)
            #endif
        }
        guard let resolved else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
        #else
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard FileManager.default.fileExists(atPath: resolved) else {
            // Callers map the error by `errno`; without this the value is
            // whatever the last unrelated call left behind, and a root that is
            // gone reads as a plain SQL failure instead of an unavailable
            // source.
            errno = ENOENT
            return nil
        }
        return resolved
        #endif
    }

    #if !os(Windows)
    public static func open(_ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.open(path, flags)
        #else
        Glibc.open(path, flags)
        #endif
    }

    static func openat(
        _ dir: Int32, _ path: UnsafePointer<CChar>, _ flags: Int32
    ) -> Int32 {
        #if canImport(Darwin)
        Darwin.openat(dir, path, flags)
        #else
        Glibc.openat(dir, path, flags)
        #endif
    }

    @discardableResult
    public static func close(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.close(fd)
        #else
        Glibc.close(fd)
        #endif
    }

    static func dup(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.dup(fd)
        #else
        Glibc.dup(fd)
        #endif
    }

    public static func read(
        _ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int
    ) -> Int {
        #if canImport(Darwin)
        Darwin.read(fd, buffer, count)
        #else
        Glibc.read(fd, buffer, count)
        #endif
    }

    static func pread(
        _ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int, _ offset: FileOffset
    ) -> Int {
        #if canImport(Darwin)
        Darwin.pread(fd, buffer, count, offset)
        #else
        Glibc.pread(fd, buffer, count, offset)
        #endif
    }

    static func lseek(_ fd: Int32, _ offset: FileOffset, _ whence: Int32) -> FileOffset {
        #if canImport(Darwin)
        Darwin.lseek(fd, offset, whence)
        #else
        Glibc.lseek(fd, offset, whence)
        #endif
    }

    public static func fstat(_ fd: Int32, _ info: UnsafeMutablePointer<FileStat>) -> Int32 {
        #if canImport(Darwin)
        Darwin.fstat(fd, info)
        #else
        Glibc.fstat(fd, info)
        #endif
    }

    /// Does not follow a final symlink: the caller that must not be led
    /// somewhere else asks this one, not `stat`.
    public static func lstat(
        _ path: UnsafePointer<CChar>, _ info: UnsafeMutablePointer<FileStat>
    ) -> Int32 {
        #if canImport(Darwin)
        Darwin.lstat(path, info)
        #else
        Glibc.lstat(path, info)
        #endif
    }

    /// stat a path while following symlinks: the object a later content read
    /// opens. Asked through `fstatat` because `stat` names both the call and the
    /// struct, and some toolchains read the bare name as the struct's init.
    public static func stat(
        _ path: UnsafePointer<CChar>, _ info: UnsafeMutablePointer<FileStat>
    ) -> Int32 {
        #if canImport(Darwin)
        Darwin.fstatat(AT_FDCWD, path, info, 0)
        #else
        Glibc.fstatat(AT_FDCWD, path, info, 0)
        #endif
    }
    #endif
}

extension FileStat {
    public var accessTime: FileTimeSpec {
        #if canImport(Darwin)
        st_atimespec
        #else
        st_atim
        #endif
    }

    public var modificationTime: FileTimeSpec {
        #if canImport(Darwin)
        st_mtimespec
        #else
        st_mtim
        #endif
    }

    public var changeTime: FileTimeSpec {
        #if canImport(Darwin)
        st_ctimespec
        #else
        st_ctim
        #endif
    }
}
