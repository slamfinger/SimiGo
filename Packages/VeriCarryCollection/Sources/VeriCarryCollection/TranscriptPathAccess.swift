#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Descriptor-based access to Qoder transcript files. Candidate paths are
/// discovered by the scanner, but every metadata/content read re-opens the
/// path beneath the pinned scan root with O_NOFOLLOW on each component.
enum TranscriptPathAccess {
    struct OpenedFile {
        let descriptor: PlatformDescriptor
        let size: Int64
        let inode: UInt64
        let creationDate: Date?
        let modificationDate: Date?
    }

    static func canonicalPath(_ path: String) -> String {
        #if os(Windows)
        return URL(fileURLWithPath: path).resolvingSymlinksInPath()
            .standardizedFileURL.path
        #else
        guard let resolved = path.withCString({ realpath($0, nil) }) else {
            return URL(fileURLWithPath: path).standardizedFileURL.path
        }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved)).standardizedFileURL.path
        #endif
    }

    /// Errors from the file layer, said in the codes this file's callers
    /// already branch on (`isNoSuchFileError` and friends).
    static func posix(_ error: Error) -> Error {
        guard let platform = error as? PlatformFileError else { return error }
        switch platform {
        case .notFound: return POSIXError(.ENOENT)
        case .alreadyExists: return POSIXError(.EEXIST)
        case .accessDenied: return POSIXError(.EACCES)
        case .interrupted: return POSIXError(.EINTR)
        case .notDirectory: return POSIXError(.ENOTDIR)
        case .invalidArgument: return POSIXError(.EINVAL)
        case .io: return POSIXError(.EIO)
        }
    }

    static func openDirectoryPathNoFollow(_ path: String) throws -> PlatformDescriptor {
        let standardized = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
        let canonical = canonicalPath(path)
        guard canonical == standardized else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ELOOP))
        }

        // macOS temporary roots may traverse APFS firmlink/alias components
        // that realpath canonicalizes but that cannot all be walked with a
        // component-wise O_NOFOLLOW sequence. Pin the resolved directory by
        // comparing the opened entry's identity with the path's own identity.
        let pathIdentity: FileIdentity
        do {
            guard let found = try PlatformFile.identityOfPath(canonical) else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
            }
            pathIdentity = found
        } catch {
            throw posix(error)
        }
        guard pathIdentity.isDirectory, !pathIdentity.isSymlink else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTDIR))
        }
        let descriptor: PlatformDescriptor
        do {
            descriptor = try PlatformFile.openDirectory(canonical)
        } catch {
            throw posix(error)
        }
        guard let openedInfo = try? PlatformFile.identity(of: descriptor),
              openedInfo.isDirectory, !openedInfo.isSymlink,
              openedInfo.device == pathIdentity.device,
              openedInfo.inode == pathIdentity.inode else {
            PlatformFile.close(descriptor)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ELOOP))
        }
        return descriptor
    }

    /// Open a directory beneath the pinned root without following any
    /// symlink component. The returned descriptor is owned by the caller.
    static func openDirectory(
        rootDirectoryFD: PlatformDescriptor, relativePath: String
    ) throws -> PlatformDescriptor {
        let components: [Substring] = relativePath.isEmpty
            ? [] : relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".."
        }) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }

        // `.` gives the walk an owned handle even for an empty relative path,
        // which is what `dup(rootDirectoryFD)` used to hand back.
        var descriptor: PlatformDescriptor
        do {
            descriptor = try PlatformFile.openSubdirectory(".", in: rootDirectoryFD)
        } catch {
            throw posix(error)
        }
        for component in components {
            let next: PlatformDescriptor
            do {
                next = try PlatformFile.openSubdirectory(String(component), in: descriptor)
            } catch {
                PlatformFile.close(descriptor)
                throw posix(error)
            }
            PlatformFile.close(descriptor)
            descriptor = next
        }
        return descriptor
    }

    static func relativePath(_ path: String, under root: URL) throws -> String {
        let rootParts = root.standardizedFileURL.pathComponents
        let pathParts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        guard pathParts.count > rootParts.count,
              Array(pathParts.prefix(rootParts.count)) == rootParts else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        let relative = pathParts.dropFirst(rootParts.count).joined(separator: "/")
        guard !relative.isEmpty else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        return relative
    }

    static func openFile(
        rootDirectoryFD: PlatformDescriptor,
        relativePath: String,
        expectedInode: UInt64? = nil
    ) throws -> OpenedFile {
        let components = relativePath.split(
            separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        let parentRelative = components.dropLast().joined(separator: "/")
        let parentFD: PlatformDescriptor
        do {
            parentFD = try openDirectory(
                rootDirectoryFD: rootDirectoryFD, relativePath: parentRelative)
        } catch {
            throw posix(error)
        }
        defer { PlatformFile.close(parentFD) }
        let leaf = String(components[components.count - 1])
        let descriptor: PlatformDescriptor
        do {
            descriptor = try PlatformFile.openFile(
                named: leaf, in: parentFD, create: false, exclusive: false, writable: false)
        } catch {
            throw posix(error)
        }
        // Linux keeps no birth time; `created` is nil there and the caller
        // already falls back to the modification time.
        guard let info = try? PlatformFile.identity(of: descriptor),
              info.isRegular,
              PlatformFile.isOwnedByCurrentUser(info),
              info.linkCount == 1,
              info.size >= 0,
              expectedInode == nil || info.inode == expectedInode else {
            PlatformFile.close(descriptor)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        return OpenedFile(
            descriptor: descriptor, size: info.size, inode: info.inode,
            creationDate: info.created, modificationDate: info.modified)
    }

    static func read(descriptor: PlatformDescriptor, offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        do {
            return try PlatformFile.read(descriptor, offset: offset, limit: count)
        } catch {
            throw posix(error)
        }
    }
}
