import Crypto
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Where a managed LOCALB file lives: an isolated `VERICARRY_HOME` first, then the
/// production root `<home>/.vericarry`. One rule for every store in this package,
/// so a redirected root cannot leave one identity behind in real user state.
enum LOCALBManagedRoot {
    static func directory(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let home = env["VERICARRY_HOME"], !home.isEmpty {
            return URL(
                fileURLWithPath: (home as NSString).standardizingPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".vericarry", isDirectory: true)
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

#if canImport(Darwin) || canImport(Glibc) || canImport(WinSDK)

/// The record-signing key on a machine without a Keychain: 32 raw bytes in a
/// private file. The trust boundary is the one the Apple store already documents
/// for its own keychain file - a private file inside a private directory in the
/// user's managed root - and every read re-checks it: real file, one link, and
/// either this user's mode bits or, on Windows, the inherited profile ACL.
/// A copy taken by another user does not open.
enum LOCALBSigningKeyFile {
    enum Creation: Equatable {
        case created
        /// Another writer won the race; the caller re-reads the winner.
        case exists
    }

    static func load(_ url: URL) throws -> Data? {
        let root: LOCALBRoot
        do {
            root = try localbParentRoot(of: url)
        } catch LOCALBFileHostError.notFound {
            return nil
        } catch {
            throw LOCALBStatus.keychainUnavailable
        }
        defer { LOCALBFileHost.closeRoot(root) }
        let file: LOCALBFile
        do {
            file = try LOCALBFileHost.open(
                url.lastPathComponent, in: root,
                access: .read, creation: .existing)
        } catch LOCALBFileHostError.notFound {
            return nil
        } catch {
            throw LOCALBStatus.keychainUnavailable
        }
        defer { LOCALBFileHost.close(file) }
        guard let facts = try? LOCALBFileHost.facts(of: file),
              facts.isRegular, facts.isPrivate else {
            // A shared, foreign or non-regular entry is not a key this store
            // wrote, so it is refused rather than interpreted.
            throw LOCALBStatus.keychainUnavailable
        }
        guard facts.size == 32 else { throw LOCALBStatus.keychainItemCorrupt }
        var bytes = [UInt8](repeating: 0, count: 32)
        let read = bytes.withUnsafeMutableBytes {
            LOCALBFileHost.read(file, into: $0.baseAddress!, count: 32)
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
            #if !os(Windows)
            guard chmod(directory.path, 0o700) == 0 else {
                throw LOCALBStatus.keychainUnavailable
            }
            #endif
        } catch {
            throw LOCALBStatus.keychainUnavailable
        }
        let root: LOCALBRoot
        do {
            root = try localbParentRoot(of: url)
        } catch {
            throw LOCALBStatus.keychainUnavailable
        }
        defer { LOCALBFileHost.closeRoot(root) }
        let file: LOCALBFile
        do {
            file = try LOCALBFileHost.open(
                url.lastPathComponent, in: root,
                access: .readWrite, creation: .createNew)
        } catch LOCALBFileHostError.exists {
            return .exists
        } catch {
            throw LOCALBStatus.keychainUnavailable
        }
        defer { LOCALBFileHost.close(file) }
        let written = bytes.withUnsafeBytes {
            LOCALBFileHost.write(file, from: $0.baseAddress!, count: bytes.count)
        }
        guard written == bytes.count, (try? LOCALBFileHost.sync(file)) != nil else {
            // A half-written key must not become the store's next answer.
            #if os(Windows)
            try? FileManager.default.removeItem(at: url)
            #else
            _ = unlink(url.path)
            #endif
            throw LOCALBStatus.keychainUnavailable
        }
        return .created
    }
}

func localbParentRoot(of url: URL) throws -> LOCALBRoot {
    try LOCALBFileHost.openRoot(
        url.deletingLastPathComponent(),
        createIfMissing: false,
        narrowToOwnerOnly: false)
}

#endif
