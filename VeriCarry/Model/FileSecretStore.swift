import Foundation
import VeriCarryRuntimeContract

/// One secret per file, under the user's managed root.
///
/// Off Apple there is no Keychain, so a provider API key or a LOCALB identity
/// cannot be stored the way macOS stores it. This is the file backend, and its
/// boundary is the one the LOCALB record-signing key already uses: a file below
/// the managed root, mode `0600` where modes exist, owned by the invoking user,
/// re-read on every access instead of being cached in memory.
///
/// **What this does not protect against.** Another process running as the same
/// user, and an administrator. That is the same boundary as `~/.aws/credentials`
/// or `gh`'s `hosts.yml`, chosen deliberately for a single-user single-machine
/// host. DPAPI (Windows) / libsecret (Linux, needs a Secret Service and D-Bus)
/// would add at-rest binding to the login and can replace this backend behind
/// the same four calls.
///
/// **What it does refuse.** A directory that is a link, not owned by this user,
/// or reachable by group/other; a secret file that is a link, not a regular
/// file, owned by somebody else, or hard-linked (`st_nlink != 1`); a name that
/// could escape the directory or name a Windows device; a value above
/// `maximumBytes`.
///
/// **Known gap, stated rather than papered over.** The link/ownership checks are
/// `lstat`-then-open, not `openat`-from-a-held-directory-handle. A same-user
/// process racing the path could therefore make us read a different file — but
/// that process can already read this one, so the race does not widen the trust
/// boundary this store claims. The checks are here to stop *mistakes* (a stale
/// link, a copied directory, a wrong owner), which is what actually happens.
public struct FileSecretStore: Sendable {
    public enum StoreError: LocalizedError, Sendable {
        case invalidName(String)
        case emptyValue
        case tooLarge(Int)
        case unsafeDirectory(String)
        case unsafeFile(String)
        case invalidUTF8(String)
        case cannotCreate(String)

        public var errorDescription: String? {
            switch self {
            case .invalidName(let name):
                return "非法的凭据名：\"\(name)\"（只允许 A-Z a-z 0-9 . _ -，1...96 字符，"
                    + "不得以 . 结尾，不得是 . / .. 或 Windows 设备名）"
            case .emptyValue:
                return "凭据值为空"
            case .tooLarge(let bytes):
                return "凭据值超过上限（\(bytes) 字节）"
            case .unsafeDirectory(let path):
                return "凭据目录不安全（须是当前用户拥有、组与其他用户不可访问的真实目录）：\(path)"
            case .unsafeFile(let path):
                return "凭据文件不安全（须是当前用户拥有的普通文件、链接数为 1）：\(path)"
            case .invalidUTF8(let path):
                return "凭据文件不是有效的 UTF-8 文本：\(path)"
            case .cannotCreate(let path):
                return "无法创建凭据文件：\(path)"
            }
        }
    }

    public static let maximumBytes = 64 * 1024

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// `<managed root>/secrets`. The root follows `VERICARRY_HOME` like every other
    /// managed location, so a test or a portable install never writes the
    /// invoking user's real secrets.
    public static func defaultStore(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> FileSecretStore {
        FileSecretStore(
            directory: ManagedPaths.managedRoot(env: environment)
                .appendingPathComponent("secrets", isDirectory: true))
    }

    /// `nil` for "no such secret"; an empty stored value is also `nil`, because a
    /// zero-length secret is not a credential.
    public func read(_ name: String) throws -> String? {
        let url = try fileURL(for: name)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        try verifyFile(url)
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        guard data.count <= Self.maximumBytes else { throw StoreError.tooLarge(data.count) }
        guard let text = String(data: data, encoding: .utf8) else {
            throw StoreError.invalidUTF8(url.path)
        }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// Writes a sibling temporary file that is `0600` from the moment it exists,
    /// flushes it, then renames it over the target.
    ///
    /// Not a truncate-in-place: a crash during that leaves a *short prefix* of the
    /// key, which reads back as a valid-looking credential. The rename leaves
    /// either the old file or the new one, never a fragment. Not a plain atomic
    /// replace either: that hands the file a fresh inode with the process umask,
    /// which would silently publish a `0600` secret as `0644`.
    ///
    /// Two processes saving the same name race on the rename and the last one
    /// wins. No lock file: rotating one credential from two terminals at once is
    /// an operator mistake, and a lock would be a second owner of this file's
    /// lifecycle for a case that does not happen.
    public func save(_ value: String, as name: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw StoreError.emptyValue }
        let data = Data(trimmed.utf8)
        guard data.count <= Self.maximumBytes else {
            throw StoreError.tooLarge(data.count)
        }
        let url = try fileURL(for: name)
        try createDirectory()
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: url.path) {
            // A file that is not plainly ours is not overwritten: the
            // alternative is writing a key into a path somebody else controls.
            try verifyFile(url)
        }

        let temporary = directory.appendingPathComponent(
            ".incoming-\(UUID().uuidString)", isDirectory: false)
        guard fileManager.createFile(
            atPath: temporary.path, contents: data,
            attributes: [.posixPermissions: 0o600]),
            let handle = FileHandle(forWritingAtPath: temporary.path)
        else { throw StoreError.cannotCreate(temporary.path) }
        defer { try? fileManager.removeItem(at: temporary) }
        do {
            handle.synchronizeFile()
            try handle.close()
        } catch {
            throw StoreError.cannotCreate(temporary.path)
        }
        #if !os(Windows)
        let mode = (try? fileManager.attributesOfItem(atPath: temporary.path))?[
            .posixPermissions] as? Int
        guard let mode, mode & 0o077 == 0 else {
            throw StoreError.unsafeFile(temporary.path)
        }
        #endif

        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
        try fileManager.moveItem(at: temporary, to: url)
    }

    public func delete(_ name: String) throws {
        let url = try fileURL(for: name)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        // Unlinking a link would remove the link, not the file it names, so this
        // is not a "follow"; it is still refused so an unexpected link is looked
        // at rather than quietly deleted.
        try verifyFile(url)
        try FileManager.default.removeItem(at: url)
    }

    /// Names only, sorted. Never values: this is what a diagnostic prints.
    public func names() throws -> [String] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        try verifyDirectory()
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        return entries.compactMap { url in
            let name = url.lastPathComponent
            guard Self.isValidName(name), (try? verifyFile(url)) != nil else { return nil }
            return name
        }.sorted()
    }

    // MARK: - Paths and names

    /// Names are case-folded before use: Windows and the common macOS volume
    /// format are case-insensitive, so `Provider-A` and `provider-a` would be one
    /// file there and two on Linux. One canonical spelling keeps the three lanes
    /// talking about the same secret.
    private func fileURL(for name: String) throws -> URL {
        let canonical = name.lowercased()
        guard Self.isValidName(canonical) else { throw StoreError.invalidName(name) }
        return directory.appendingPathComponent(canonical, isDirectory: false)
    }

    static func isValidName(_ name: String) -> Bool {
        guard (1...96).contains(name.utf8.count),
              name != ".", name != "..", !name.hasSuffix(".")
        else { return false }
        guard name.utf8.allSatisfy({ byte in
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39: return true  // A-Z a-z 0-9
            case 0x2E, 0x5F, 0x2D: return true                        // . _ -
            default: return false
            }
        }) else { return false }
        return !Self.reservedDeviceNames.contains(name.lowercased())
    }

    /// `CON` and friends are not files on Windows; creating one opens a device.
    private static let reservedDeviceNames: Set<String> = {
        var names: Set<String> = ["con", "prn", "aux", "nul"]
        for index in 1...9 {
            names.insert("com\(index)")
            names.insert("lpt\(index)")
        }
        return names
    }()

    // MARK: - Verification

    private func createDirectory() throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: directory.path) {
            try verifyDirectory()
            return
        }
        try? fileManager.createDirectory(
            at: directory.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try fileManager.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        // Never `chmod` an existing directory into shape: an operator who let
        // something else into `secrets/` gets a refusal, not a quiet repair.
        try verifyDirectory()
    }

    private func verifyDirectory() throws {
        guard !isLink(directory) else { throw StoreError.unsafeDirectory(directory.path) }
        #if os(Windows)
        let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path)
        guard (attributes?[.type] as? FileAttributeType) == .typeDirectory else {
            throw StoreError.unsafeDirectory(directory.path)
        }
        #else
        var info = FileStat()
        guard LibC.lstat(directory.path, &info) == 0 else {
            throw StoreError.unsafeDirectory(directory.path)
        }
        let isDirectory = (info.st_mode & 0o170000) == 0o040000
        let isPrivate = (info.st_mode & 0o077) == 0
        guard isDirectory, isPrivate, LibC.isOwnedByCurrentUser(info) else {
            throw StoreError.unsafeDirectory(directory.path)
        }
        #endif
    }

    private func verifyFile(_ url: URL) throws {
        guard !isLink(url) else { throw StoreError.unsafeFile(url.path) }
        #if os(Windows)
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard (attributes?[.type] as? FileAttributeType) == .typeRegular else {
            throw StoreError.unsafeFile(url.path)
        }
        #else
        var info = FileStat()
        guard LibC.lstat(url.path, &info) == 0 else { throw StoreError.unsafeFile(url.path) }
        let isRegular = (info.st_mode & 0o170000) == 0o100000
        let isPrivate = (info.st_mode & 0o077) == 0
        guard isRegular, info.st_nlink == 1, isPrivate, LibC.isOwnedByCurrentUser(info) else {
            throw StoreError.unsafeFile(url.path)
        }
        #endif
    }

    private func isLink(_ url: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.type] as? FileAttributeType) == .typeSymbolicLink
    }
}
