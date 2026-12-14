import Foundation
#if os(Windows)
import WinSDK
#endif

/// Process-level exclusive ownership of one collection state directory.
///
/// The inbox serializes transactions, but that alone cannot stop a second
/// runner from committing an older in-memory cursor snapshot over a newer one,
/// because both snapshots are individually valid writes. A non-blocking
/// `flock` on `<stateDirectory>/collector.lock` admits one runner at a time
/// across threads and processes; the kernel drops the lock when the owner
/// exits, so a crash does not leave a stale lease behind.
final class CollectionLease {
    static let lockFileName = "collector.lock"

    let fileURL: URL
    private let descriptor: PlatformDescriptor

    private init(fileURL: URL, descriptor: PlatformDescriptor) {
        self.fileURL = fileURL
        self.descriptor = descriptor
    }

    static func acquire(directoryURL: URL) throws -> CollectionLease {
        let path = directoryURL.path
        // Refuse a state-directory entry that is itself a symlink. The lock
        // is then opened relative to a verified directory descriptor, so a
        // parent-path substitution cannot redirect this child open.
        var rootInfo = try identityOrUnreadable(path)
        if rootInfo == nil {
            do {
                try FileManager.default.createDirectory(
                    at: directoryURL, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            } catch {
                throw unreadable(path, String(describing: error))
            }
            rootInfo = try identityOrUnreadable(path)
        }
        guard let rootIdentity = rootInfo,
              rootIdentity.isDirectory, !rootIdentity.isSymlink else {
            throw unreadable(path, "state directory must be a real directory")
        }
        let directory: PlatformDescriptor
        do {
            directory = try PlatformFile.openDirectory(path)
        } catch {
            throw unreadable(path, String(describing: error))
        }
        defer { PlatformFile.close(directory) }
        guard let openedIdentity = try? PlatformFile.identity(of: directory),
              openedIdentity.isDirectory, !openedIdentity.isSymlink,
              openedIdentity.device == rootIdentity.device,
              openedIdentity.inode == rootIdentity.inode,
              PlatformFile.isOwnedByCurrentUser(openedIdentity),
              openedIdentity.mode & 0o022 == 0 else {
            throw unreadable(
                path,
                "state directory changed or could not be secured while opening its descriptor")
        }
        do {
            try PlatformFile.secureDirectory(directory)
        } catch {
            throw unreadable(path, String(describing: error))
        }

        let fileURL = directoryURL.appendingPathComponent(lockFileName)
        // O_NONBLOCK matters only for a non-regular entry planted at the lock
        // name: a FIFO must fail the post-open type check, never block.
        let descriptor: PlatformDescriptor
        do {
            descriptor = try PlatformFile.openFile(
                named: lockFileName, in: directory,
                create: true, exclusive: false, writable: true)
        } catch {
            throw unreadable(fileURL.path, String(describing: error))
        }
        guard let fileInfo = try? PlatformFile.identity(of: descriptor),
              fileInfo.isRegular,
              PlatformFile.isOwnedByCurrentUser(fileInfo),
              fileInfo.linkCount == 1,
              fileInfo.mode & 0o022 == 0 else {
            PlatformFile.close(descriptor)
            throw unreadable(fileURL.path, "lease must be a regular, non-symlink file")
        }
        let locked: Bool
        do {
            locked = try PlatformFile.tryLockExclusive(descriptor)
        } catch {
            PlatformFile.close(descriptor)
            throw unreadable(fileURL.path, String(describing: error))
        }
        guard locked else {
            // Read the diagnostic PID from the exact inode whose lock attempt
            // failed. Re-opening fileURL after closing this descriptor would
            // re-resolve a mutable path and could follow a swapped symlink.
            let holderPID = holder(of: descriptor)
            PlatformFile.close(descriptor)
            throw CollectionStateFailure.stateAlreadyOwned(
                path: fileURL.path,
                detail: holderPID.map { "held by pid \($0)" }
                    ?? "held by another runner")
        }
        do {
            try PlatformFile.truncate(descriptor)
            try PlatformFile.write(Data("\(processID)\n".utf8), to: descriptor)
        } catch {
            PlatformFile.close(descriptor)
            throw unreadable(fileURL.path, String(describing: error))
        }
        return CollectionLease(fileURL: fileURL, descriptor: descriptor)
    }

    private static var processID: Int32 {
        #if os(Windows)
        return Int32(GetCurrentProcessId())
        #else
        return getpid()
        #endif
    }

    private static func unreadable(_ path: String, _ detail: String) -> CollectionStateFailure {
        .unreadableState(path: path, detail: detail)
    }

    private static func identityOrUnreadable(_ path: String) throws -> FileIdentity? {
        do {
            return try PlatformFile.identityOfPath(path)
        } catch {
            throw unreadable(path, String(describing: error))
        }
    }

    /// Best-effort diagnostic only; the lock, not the contents, is the truth.
    /// Read through the already-validated descriptor so diagnostics cannot
    /// follow a path substitution after the lock attempt.
    private static func holder(of descriptor: PlatformDescriptor) -> String? {
        guard let data = try? PlatformFile.read(descriptor, offset: 0, limit: 64) else {
            return nil
        }
        let text = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return text
    }

    deinit {
        PlatformFile.close(descriptor)
    }
}
