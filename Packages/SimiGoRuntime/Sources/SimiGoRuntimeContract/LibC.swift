// The one place this package names the platform C library.
//
// Every syscall the ES/IS core makes is named the same way by Darwin and
// Glibc, but the *module* that declares them differs, and a bare name can be
// shadowed by a member of the enclosing type (`ESISDatabase.close()`). So the
// core calls `LibC.<name>`: one spelling, one place to add the next platform.
//
// The other real difference is the timestamp fields of `struct stat`: Darwin
// spells them st_mtimespec / st_ctimespec, Linux spells them st_mtim / st_ctim.
// The accessors at the bottom are the only place that is written down.
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum LibC {
    static func open(_ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32 {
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

    /// Unchecked on purpose: every caller closes a descriptor it already
    /// verified, and a failed close cannot be repaired from here.
    @discardableResult
    static func close(_ fd: Int32) -> Int32 {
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

    static func read(
        _ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int
    ) -> Int {
        #if canImport(Darwin)
        Darwin.read(fd, buffer, count)
        #else
        Glibc.read(fd, buffer, count)
        #endif
    }

    static func pread(
        _ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int, _ offset: off_t
    ) -> Int {
        #if canImport(Darwin)
        Darwin.pread(fd, buffer, count, offset)
        #else
        Glibc.pread(fd, buffer, count, offset)
        #endif
    }

    static func lseek(_ fd: Int32, _ offset: off_t, _ whence: Int32) -> off_t {
        #if canImport(Darwin)
        Darwin.lseek(fd, offset, whence)
        #else
        Glibc.lseek(fd, offset, whence)
        #endif
    }

    static func fstat(_ fd: Int32, _ info: UnsafeMutablePointer<stat>) -> Int32 {
        #if canImport(Darwin)
        Darwin.fstat(fd, info)
        #else
        Glibc.fstat(fd, info)
        #endif
    }

    static func lstat(
        _ path: UnsafePointer<CChar>, _ info: UnsafeMutablePointer<stat>
    ) -> Int32 {
        #if canImport(Darwin)
        Darwin.lstat(path, info)
        #else
        Glibc.lstat(path, info)
        #endif
    }

    static func realpath(
        _ path: UnsafePointer<CChar>, _ resolved: UnsafeMutablePointer<CChar>?
    ) -> UnsafeMutablePointer<CChar>? {
        #if canImport(Darwin)
        Darwin.realpath(path, resolved)
        #else
        Glibc.realpath(path, resolved)
        #endif
    }
}

extension stat {
    /// Last content-modification time of the inode this snapshot describes.
    var modificationTime: timespec {
        #if canImport(Darwin)
        st_mtimespec
        #else
        st_mtim
        #endif
    }

    /// Last inode-change time: the field that catches a rename or a chmod,
    /// which mtime alone does not.
    var changeTime: timespec {
        #if canImport(Darwin)
        st_ctimespec
        #else
        st_ctim
        #endif
    }
}
