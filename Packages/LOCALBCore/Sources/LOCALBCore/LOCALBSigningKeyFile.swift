import Crypto
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Where a managed LOCALB file lives: an isolated `SIMIGO_HOME` first, then the
/// production root `<home>/.simigo`. One rule for every store in this package,
/// so a redirected root cannot leave one identity behind in real user state.
enum LOCALBManagedRoot {
    static func directory(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let home = env["SIMIGO_HOME"], !home.isEmpty {
            return URL(
                fileURLWithPath: (home as NSString).standardizingPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".simigo", isDirectory: true)
    }

    static func file(
        _ name: String,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        directory(env: env)
            .appendingPathComponent("localb", isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
            .path
    }
}

#if canImport(Darwin) || canImport(Glibc)

/// The record-signing key on a machine without a Keychain: 32 raw bytes in a
/// private file. The trust boundary is the one the Apple store already documents
/// for its own keychain file - a 0600 file inside a 0700 directory in the user's
/// managed root - and every read re-checks it: real file, one link, owned by this
/// user, no group or world write. A copy taken by another user does not open.
enum LOCALBSigningKeyFile {
    enum Creation: Equatable {
        case created
        /// Another writer won the race; the caller re-reads the winner.
        case exists
    }

    static func load(_ url: URL) throws -> Data? {
        let fd = url.path.withCString {
            open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        }
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw LOCALBStatus.keychainUnavailable
        }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(),
              info.st_nlink == 1,
              (info.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
            // A shared, foreign or non-regular entry is not a key this store
            // wrote, so it is refused rather than interpreted.
            throw LOCALBStatus.keychainUnavailable
        }
        guard info.st_size == 32 else { throw LOCALBStatus.keychainItemCorrupt }
        var bytes = [UInt8](repeating: 0, count: 32)
        let read = bytes.withUnsafeMutableBytes {
            localbKeyFileRead(fd, $0.baseAddress!, 32)
        }
        guard read == 32 else { throw LOCALBStatus.keychainItemCorrupt }
        return Data(bytes)
    }

    static func create(_ url: URL, bytes: Data) throws -> Creation {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            guard chmod(directory.path, 0o700) == 0 else {
                throw LOCALBStatus.keychainUnavailable
            }
        } catch {
            throw LOCALBStatus.keychainUnavailable
        }
        let fd = url.path.withCString {
            open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        if fd < 0 {
            if errno == EEXIST { return .exists }
            throw LOCALBStatus.keychainUnavailable
        }
        defer { _ = close(fd) }
        let written = bytes.withUnsafeBytes {
            localbKeyFileWrite(fd, $0.baseAddress!, bytes.count)
        }
        guard written == bytes.count, fsync(fd) == 0 else {
            // A half-written key must not become the store's next answer.
            _ = unlink(url.path)
            throw LOCALBStatus.keychainUnavailable
        }
        return .created
    }
}

#if canImport(Darwin)
private func localbKeyFileRead(
    _ fd: Int32, _ base: UnsafeMutableRawPointer, _ count: Int
) -> Int {
    Darwin.read(fd, base, count)
}
private func localbKeyFileWrite(
    _ fd: Int32, _ base: UnsafeRawPointer, _ count: Int
) -> Int {
    Darwin.write(fd, base, count)
}
#else
private func localbKeyFileRead(
    _ fd: Int32, _ base: UnsafeMutableRawPointer, _ count: Int
) -> Int {
    Glibc.read(fd, base, count)
}
private func localbKeyFileWrite(
    _ fd: Int32, _ base: UnsafeRawPointer, _ count: Int
) -> Int {
    Glibc.write(fd, base, count)
}
#endif

#endif
