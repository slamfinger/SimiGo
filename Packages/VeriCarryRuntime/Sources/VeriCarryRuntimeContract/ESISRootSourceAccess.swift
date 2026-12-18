#if os(Windows)
import WinSDK
#endif
import Foundation
import CSQLite

/// Classify filesystem reachability failures as call-scoped unavailable.
/// ENOENT/ENOTDIR (including deletion) are not evidence that a historical source
/// value changed or became invalid. Symlink, root-identity, digest and malformed
/// index failures remain separate refusals.
func sourceFilesystemError(
    path: String, code: Int32, operation: String
) -> ESISDatabase.DatabaseError {
    if LibC.isUnavailable(code) {
        return .sourceReadUnavailable(path: path, code: code)
    }
    return .sql("\(operation): \(LibC.errorMessage(code))")
}

/// Root source access: no-follow file reads, descriptor/identity checks, the
/// filesystem error classification and locator adoption. Split verbatim from
/// ESISIndexSearch.swift along its existing sections; no logic change.

extension ESISDatabase {
    struct NoFollowFileRead {
        let data: Data?
        let size: Int64
        let modificationDate: Date?
        let modificationNanoseconds: Int64
        let changeTimeNanoseconds: Int64
        /// Duplicated only for a detached snapshot whose path may be renamed
        /// before the final commit revalidation.
        let descriptorForFinalCheck: Int32?
        /// True when this read already saw metadata churn and re-verified its
        /// bytes, so the snapshot is the version its descriptor held.
        var detachedSnapshot: Bool = false
        let device: Int64
        let inode: UInt64
        /// True when `data` is the last `tailBytes` of a file that exceeded
        /// the whole-file cap. The digest then covers (size, tail), so an
        /// append still changes it.
        var isTail: Bool = false
    }

    /// The tail index discards its first possibly partial line identically
    /// during settlement and later source revalidation.
    static func indexedTailData(_ rawData: Data) -> Data {
        guard let firstBreak = rawData.firstIndex(of: 0x0A) else { return rawData }
        return rawData[rawData.index(after: firstBreak)...]
    }

    func canonicalDirectoryPath(atPath path: String) throws -> String {
        guard let resolved = LibC.realpath(path) else {
            throw sourceFilesystemError(
                path: path, code: LibC.lastErrorCode, operation: "canonicalDirectoryPath")
        }
        return URL(fileURLWithPath: resolved, isDirectory: true)
            .standardizedFileURL.path
    }

    func openDirectoryNoFollow(atPath path: String) throws -> Int32 {
        let canonicalPath = try canonicalDirectoryPath(atPath: path)
        guard LibC.pathsEqual(canonicalPath, URL(fileURLWithPath: path, isDirectory: true)
            .standardizedFileURL.path) else {
            throw DatabaseError.sql(
                "openDirectoryNoFollow: registered directory path now resolves elsewhere")
        }

        // macOS temporary roots can traverse APFS firmlink/alias components
        // which are canonicalized by realpath but are not all traversable via
        // a strict component-by-component O_NOFOLLOW walk. Resolve once, then
        // bind the opened directory descriptor to the exact lstat identity of
        // that canonical leaf. Descendant paths remain component-wise no-follow.
        var pathInfo = FileStat()
        let statResult = canonicalPath.withCString { LibC.lstat($0, &pathInfo) }
        guard statResult == 0 else {
            throw sourceFilesystemError(
                path: canonicalPath, code: LibC.lastErrorCode, operation: "openDirectoryNoFollow lstat")
        }
        guard (pathInfo.st_mode & LibC.fileTypeMask) == LibC.directoryMode else {
            throw DatabaseError.sql("openDirectoryNoFollow: canonical root is not a directory")
        }
        let descriptor = canonicalPath.withCString {
            LibC.open($0, LibC.openDirectoryFlags)
        }
        guard descriptor >= 0 else {
            throw sourceFilesystemError(
                path: canonicalPath, code: LibC.lastErrorCode, operation: "openDirectoryNoFollow open")
        }
        var openedInfo = FileStat()
        guard LibC.fstat(descriptor, &openedInfo) == 0 else {
            let code = LibC.lastErrorCode
            LibC.close(descriptor)
            throw sourceFilesystemError(
                path: canonicalPath, code: code, operation: "openDirectoryNoFollow fstat")
        }
        guard (openedInfo.st_mode & LibC.fileTypeMask) == LibC.directoryMode,
              openedInfo.st_dev == pathInfo.st_dev,
              openedInfo.st_ino == pathInfo.st_ino else {
            LibC.close(descriptor)
            throw DatabaseError.sql("openDirectoryNoFollow: canonical root identity changed")
        }
        return descriptor
    }

    func verifyRootDescriptorName(_ descriptor: Int32, path: String) throws {
        var opened = FileStat()
        guard LibC.fstat(descriptor, &opened) == 0 else {
            throw sourceFilesystemError(
                path: path, code: LibC.lastErrorCode, operation: "verifyRootDescriptorName fstat")
        }
        var current = FileStat()
        let result = path.withCString { LibC.lstat($0, &current) }
        guard result == 0 else {
            throw sourceFilesystemError(
                path: path, code: LibC.lastErrorCode, operation: "verifyRootDescriptorName lstat")
        }
        guard (current.st_mode & LibC.fileTypeMask) == LibC.directoryMode,
              opened.st_dev == current.st_dev,
              opened.st_ino == current.st_ino else {
            throw DatabaseError.sql(
                "verifyRootDescriptorName: root path changed during capture")
        }
    }

    /// Reads only the first 512 bytes of a source and reports a NUL byte.
    ///
    /// Used for files above `fileByteCap`, where the settled bytes are a tail
    /// window: the whole-file UTF-8 test never runs for those, so without this a
    /// 90 MB PDF settles as a text source whose tail is then re-read and
    /// byte-scanned on every turn. A read failure here degrades to "not proven
    /// binary" rather than failing the settle: the sniff is an optimisation of
    /// the text test, never a new authority over the source.
    func headLooksBinary(
        rootDirectoryFD: Int32, relativePath: String
    ) -> Bool {
        guard let data = readRootFileHead(
            rootDirectoryFD: rootDirectoryFD, relativePath: relativePath, count: 512),
            !data.isEmpty
        else { return false }
        return data.withUnsafeBytes { buffer in
            // Glibc's `memchr` takes a non-optional pointer; Darwin's is optional.
            guard let base = buffer.baseAddress else { return false }
            return memchr(base, 0, buffer.count) != nil
        }
    }

    /// First `count` bytes of a source, read through the pinned root descriptor.
    ///
    /// Deliberately not `readRootFileNoFollow`: that helper answers "which bytes
    /// do we index" and returns `data: nil` for a file above `maximumBytes` when
    /// no tail is requested — exactly the case this sniff exists for. Using it
    /// here silently made the head sniff a no-op for every file above the cap.
    /// This read carries no digest, no window and no verification; the settle
    /// path owns those. A failure returns nil and the caller keeps its previous
    /// judgement rather than turning a sniff into an authority.
    private func readRootFileHead(
        rootDirectoryFD: Int32, relativePath: String, count: Int
    ) -> Data? {
        guard count > 0 else { return nil }
        let components = relativePath.split(
            separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { return nil }
        var parentFD = LibC.dup(rootDirectoryFD)
        guard parentFD >= 0 else { return nil }
        for component in components.dropLast() {
            let next = String(component).withCString {
                LibC.openat(
                    parentFD, $0, LibC.openDirectoryFlags)
            }
            LibC.close(parentFD)
            guard next >= 0 else { return nil }
            parentFD = next
        }
        let leaf = String(components[components.count - 1])
        let fileFD = leaf.withCString {
            LibC.openat(
                parentFD, $0, LibC.openFileFlags)
        }
        LibC.close(parentFD)
        guard fileFD >= 0 else { return nil }
        defer { LibC.close(fileFD) }
        var buffer = [UInt8](repeating: 0, count: count)
        let amount = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return LibC.pread(fileFD, base, count, 0)
        }
        guard amount > 0 else { return nil }
        return Data(buffer.prefix(amount))
    }

    func readRootFileNoFollow(
        rootDirectoryFD: Int32,
        relativePath: String,
        maximumBytes: Int?,
        tailBytes: Int? = nil,
        maximumTotalBytesRead: Int = Int.max,
        retainDescriptorForFinalCheck: Bool = false
    ) throws -> NoFollowFileRead {
        if let maximumBytes, maximumBytes < 0 {
            throw DatabaseError.sql("readRootFileNoFollow: negative byte limit")
        }
        guard maximumTotalBytesRead >= 0 else {
            throw DatabaseError.sql("readRootFileNoFollow: negative aggregate byte limit")
        }
        let components = relativePath.split(
            separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw DatabaseError.sql("readRootFileNoFollow: invalid relative path")
        }

        var parentFD = LibC.dup(rootDirectoryFD)
        guard parentFD >= 0 else {
            throw DatabaseError.sql(
                "readRootFileNoFollow: dup failed: \(LibC.errorMessage(LibC.lastErrorCode))")
        }
        for component in components.dropLast() {
            let next = String(component).withCString {
                LibC.openat(
                    parentFD, $0,
                    LibC.openDirectoryFlags)
            }
            guard next >= 0 else {
                let code = LibC.lastErrorCode
                LibC.close(parentFD)
                throw sourceFilesystemError(
                    path: relativePath, code: code,
                    operation: "readRootFileNoFollow parent openat")
            }
            LibC.close(parentFD)
            parentFD = next
        }

        let leaf = String(components[components.count - 1])
        let fileFD = leaf.withCString {
            LibC.openat(
                parentFD, $0,
                LibC.openFileFlags)
        }
        let openError = LibC.lastErrorCode
        LibC.close(parentFD)
        guard fileFD >= 0 else {
            throw sourceFilesystemError(
                path: relativePath, code: openError,
                operation: "readRootFileNoFollow: leaf is unavailable or symlinked")
        }
        defer { LibC.close(fileFD) }

        var initial = FileStat()
        guard LibC.fstat(fileFD, &initial) == 0 else {
            throw sourceFilesystemError(
                path: relativePath, code: LibC.lastErrorCode, operation: "readRootFileNoFollow fstat")
        }
        guard (initial.st_mode & LibC.fileTypeMask) == LibC.regularFileMode, initial.st_size >= 0 else {
            throw DatabaseError.sql("readRootFileNoFollow: source is not a regular file")
        }
        let device = Int64(initial.st_dev)
        let inode = UInt64(initial.st_ino)
        let modificationDate = Date(
            timeIntervalSince1970: Double(initial.modificationTime.tv_sec)
                + Double(initial.modificationTime.tv_nsec) / 1_000_000_000)
        let initialSize = Int64(initial.st_size)
        let modificationNanoseconds =
            Int64(initial.modificationTime.tv_sec) * 1_000_000_000
            + Int64(initial.modificationTime.tv_nsec)
        func changeTime(_ info: FileStat) -> Int64 {
            Int64(info.changeTime.tv_sec) * 1_000_000_000
                + Int64(info.changeTime.tv_nsec)
        }
        var verifiedChangeTimeNanoseconds = changeTime(initial)
        var detachedSnapshot = false

        func rereadWindow(
            from offset: FileOffset, byteCount: Int) throws -> Data? {
            var fresh = Data()
            fresh.reserveCapacity(byteCount)
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while fresh.count < byteCount {
                let requestCount = min(buffer.count, byteCount - fresh.count)
                let amount = buffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return LibC.pread(fileFD, base, requestCount, offset + FileOffset(fresh.count))
                }
                if amount < 0 && LibC.isInterrupted(LibC.lastErrorCode) { continue }
                if amount < 0 {
                    throw sourceFilesystemError(
                        path: relativePath, code: LibC.lastErrorCode,
                        operation: "readRootFileNoFollow reread")
                }
                guard amount > 0 else { return nil }
                fresh.append(contentsOf: buffer.prefix(amount))
            }
            return fresh
        }

        func verifyUnchanged(
            recheck readBytes: Data? = nil,
            windowStart: FileOffset = 0) throws {
            // Transitional, not a contract: valid only while settlement reads disk;
            // it guards that this read's bytes are not concurrently rewritten, not
            // whether the value is still trustworthy. Once content is in the object
            // store and deps compare by content, drop verifyUnchanged/rereadWindow.
            if let hook = beforeRootFileVerificationForTesting {
                beforeRootFileVerificationForTesting = nil
                hook()
            }
            var finalInfo = FileStat()
            guard LibC.fstat(fileFD, &finalInfo) == 0 else {
                throw sourceFilesystemError(
                    path: relativePath, code: LibC.lastErrorCode,
                    operation: "readRootFileNoFollow final fstat")
            }
            guard finalInfo.st_dev == initial.st_dev,
                  finalInfo.st_ino == initial.st_ino,
                  finalInfo.st_size == initial.st_size,
                  finalInfo.modificationTime.tv_sec == initial.modificationTime.tv_sec,
                  finalInfo.modificationTime.tv_nsec == initial.modificationTime.tv_nsec else {
                throw DatabaseError.sourceChangedWhileBeingRead(path: relativePath)
            }
            let ctOK = finalInfo.changeTime.tv_sec == initial.changeTime.tv_sec
                && finalInfo.changeTime.tv_nsec == initial.changeTime.tv_nsec
            if ctOK {
                verifiedChangeTimeNanoseconds = changeTime(finalInfo)
                return
            }
            detachedSnapshot = true
            // ctime moves for metadata too — rename, link, chmod — so a bare
            // ctime change cannot tell a same-size rewrite (mtime restored) from
            // an untouched file whose inode was merely renamed. Decide on bytes:
            // re-read this exact window and require the content we indexed, then
            // require ctime to have held across that re-read.
            guard let readBytes, let fresh = try rereadWindow(
                from: windowStart, byteCount: readBytes.count), fresh == readBytes else {
                throw DatabaseError.sourceChangedWhileBeingRead(path: relativePath)
            }
            var afterReread = FileStat()
            guard LibC.fstat(fileFD, &afterReread) == 0 else {
                throw sourceFilesystemError(
                    path: relativePath, code: LibC.lastErrorCode,
                    operation: "readRootFileNoFollow post-reread fstat")
            }
            guard afterReread.changeTime.tv_sec == finalInfo.changeTime.tv_sec,
                  afterReread.changeTime.tv_nsec == finalInfo.changeTime.tv_nsec else {
                throw DatabaseError.sourceChangedWhileBeingRead(path: relativePath)
            }
            verifiedChangeTimeNanoseconds = changeTime(afterReread)
        }

        func descriptorForFinalCheck() throws -> Int32? {
            guard retainDescriptorForFinalCheck, detachedSnapshot else { return nil }
            let descriptor = LibC.dup(fileFD)
            guard descriptor >= 0 else {
                throw DatabaseError.sql(
                    "readRootFileNoFollow: duplicate final-check descriptor failed: "
                        + LibC.errorMessage(LibC.lastErrorCode))
            }
            return descriptor
        }

        if let maximumBytes, initialSize > Int64(maximumBytes) {
            // Append-only logs (agent session transcripts) grow past any cap;
            // the last window still answers "what was said recently", and the
            // ledger keeps its own full-size + digest bookkeeping. Callers that
            // do not ask for a tail window index the file without its bytes.
            guard let tailBytes, tailBytes > 0 else {
                try verifyUnchanged()
                return NoFollowFileRead(
                    data: nil, size: initialSize,
                    modificationDate: modificationDate,
                    modificationNanoseconds: modificationNanoseconds,
                    changeTimeNanoseconds: verifiedChangeTimeNanoseconds,
                    descriptorForFinalCheck: try descriptorForFinalCheck(),
                    detachedSnapshot: detachedSnapshot, device: device, inode: inode)
            }
            let expectedByteCount = Int(min(initialSize, Int64(tailBytes)))
            guard expectedByteCount <= maximumTotalBytesRead else {
                throw DatabaseError.sql(
                    "settleWorkRootContents: maxTotalBytesRead exceeded (\(maximumTotalBytesRead))")
            }
            let start = initialSize - Int64(expectedByteCount)
            guard LibC.lseek(fileFD, FileOffset(start), LibC.seekSet) == FileOffset(start) else {
                throw sourceFilesystemError(
                    path: relativePath, code: LibC.lastErrorCode, operation: "readRootFileNoFollow seek")
            }
            var tail = Data()
            tail.reserveCapacity(expectedByteCount)
            var tailBuffer = [UInt8](repeating: 0, count: 64 * 1024)
            while tail.count < expectedByteCount {
                let requestCount = min(tailBuffer.count, expectedByteCount - tail.count)
                let amount = tailBuffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return LibC.read(fileFD, base, requestCount)
                }
                if amount < 0 && LibC.isInterrupted(LibC.lastErrorCode) { continue }
                guard amount >= 0 else {
                    throw sourceFilesystemError(
                        path: relativePath, code: LibC.lastErrorCode, operation: "readRootFileNoFollow tail read")
                }
                if amount == 0 {
                    try verifyUnchanged()
                    throw DatabaseError.sql(
                        "readRootFileNoFollow: short or inconsistent tail read")
                }
                tail.append(contentsOf: tailBuffer.prefix(amount))
            }
            try verifyUnchanged(recheck: tail, windowStart: FileOffset(start))
            guard tail.count == expectedByteCount else {
                throw DatabaseError.sql(
                    "readRootFileNoFollow: short or inconsistent tail read")
            }
            return NoFollowFileRead(
                data: tail, size: initialSize,
                modificationDate: modificationDate,
                modificationNanoseconds: modificationNanoseconds,
                changeTimeNanoseconds: verifiedChangeTimeNanoseconds,
                descriptorForFinalCheck: try descriptorForFinalCheck(),
                detachedSnapshot: detachedSnapshot, device: device, inode: inode,
                isTail: true)
        }
        guard initialSize <= Int64(maximumTotalBytesRead) else {
            throw DatabaseError.sql(
                "settleWorkRootContents: maxTotalBytesRead exceeded (\(maximumTotalBytesRead))")
        }

        // Read exactly the size observed by fstat. Reading until EOF can consume
        // unbounded extra bytes if a file grows concurrently; the final fstat
        // rejects that mutation after at most the budgeted initial size is read.
        let expectedByteCount = Int(initialSize)
        var data = Data()
        data.reserveCapacity(expectedByteCount)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count < expectedByteCount {
            let requestCount = min(buffer.count, expectedByteCount - data.count)
            let amount = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return LibC.read(fileFD, base, requestCount)
            }
            if amount < 0 && LibC.isInterrupted(LibC.lastErrorCode) { continue }
            guard amount >= 0 else {
                throw sourceFilesystemError(
                    path: relativePath, code: LibC.lastErrorCode, operation: "readRootFileNoFollow read")
            }
            if amount == 0 {
                try verifyUnchanged()
                throw DatabaseError.sql("readRootFileNoFollow: short or inconsistent file read")
            }
            data.append(contentsOf: buffer.prefix(amount))
        }
        try verifyUnchanged(recheck: data)
        guard Int64(data.count) == initialSize else {
            throw DatabaseError.sql("readRootFileNoFollow: short or inconsistent file read")
        }
        return NoFollowFileRead(
            data: data, size: initialSize,
            modificationDate: modificationDate,
            modificationNanoseconds: modificationNanoseconds,
            changeTimeNanoseconds: verifiedChangeTimeNanoseconds,
            descriptorForFinalCheck: try descriptorForFinalCheck(),
            detachedSnapshot: detachedSnapshot, device: device, inode: inode)
    }

    /// Component-aligned relative path. The enumerator can hand back a
    /// canonicalized path (`/private/var/...`) while the caller supplied
    /// `/var/...`; string-prefix matching would silently skip every file.
    func relativePath(of file: URL, under root: URL) -> String {
        let rootParts = Array(root.pathComponents.dropFirst())
        let fileParts = Array(file.pathComponents.dropFirst())
        guard !rootParts.isEmpty, fileParts.count >= rootParts.count else {
            return rootParts.isEmpty ? fileParts.joined(separator: "/") : ""
        }
        for start in 0...(fileParts.count - rootParts.count)
        where Array(fileParts[start..<(start + rootParts.count)]) == rootParts {
            return fileParts[(start + rootParts.count)...].joined(separator: "/")
        }
        return ""
    }
}

extension ESISDatabase {
    func rootLocatorPath(_ rootID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT display_name FROM roots
        WHERE root_id=? AND locator_type='path';
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0)
        else { return nil }
        let path = String(cString: c)
        return path.isEmpty ? nil : URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// Persistent directory identity is the POSIX (device, inode) pair:
    /// inode numbers are only unique within one filesystem. Inode 0 remains
    /// unsupported for persistent identity, but the pair still pins one capture.
    static func directoryIdentity(atPath path: String) throws -> RootDirectoryIdentity {
        var info = FileStat()
        let result = path.withCString { LibC.lstat($0, &info) }
        guard result == 0 else {
            throw sourceFilesystemError(
                path: path, code: LibC.lastErrorCode, operation: "directoryIdentity")
        }
        guard (info.st_mode & LibC.fileTypeMask) == LibC.directoryMode else {
            throw DatabaseError.sql("directoryIdentity: not a directory: \(path)")
        }
        return RootDirectoryIdentity(device: Int64(info.st_dev), inode: Int64(info.st_ino))
    }

    /// Compatibility helper for callers that only need to know whether an inode
    /// is available. Persistent root checks must use directoryIdentity instead.
    static func directoryINode(atPath path: String) throws -> Int64? {
        let identity = try directoryIdentity(atPath: path)
        return identity.inode == 0 ? nil : identity.inode
    }

    func rootDirectoryIdentity(atPath path: String) throws -> RootDirectoryIdentity {
        if let probe = rootDirectoryIdentityProbeForTesting {
            return try probe(path)
        }
        return try Self.directoryIdentity(atPath: path)
    }

    /// Records or compares the device/inode pair of the root's directory. true means
    /// "same path, different directory". The first sighting is recorded; this is what
    /// separates the three mount shapes described in README.
    @discardableResult
    func noteLocatorIdentity(rootID: String, path: String) throws -> Bool {
        let current = try rootDirectoryIdentity(atPath: path)

        let storedDevice: Int64?
        let storedInode: Int64?
        let identityUnverified: Bool
        do {
            let stmt = try prepare("""
                SELECT locator_device, locator_inode, locator_identity_unverified
                  FROM roots WHERE root_id=?;
                """)
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, rootID)
            guard try stepRowOrDone(stmt) else {
                throw DatabaseError.sql("noteLocatorIdentity: unknown root \(rootID)")
            }
            storedDevice = sqlite3_column_type(stmt, 0) != SQLITE_NULL
                ? sqlite3_column_int64(stmt, 0) : nil
            storedInode = sqlite3_column_type(stmt, 1) != SQLITE_NULL
                ? sqlite3_column_int64(stmt, 1) : nil
            identityUnverified = sqlite3_column_int(stmt, 2) != 0
        }

        // Migration v39 marks every legacy row whose pair cannot be proven.
        // Keep its inventory isolated until a user explicitly adopts this path.
        if identityUnverified { return true }

        if current.inode == 0 {
            // Device + inode 0 is not unique within one filesystem. A new root
            // without a persistent inode cannot safely acquire an inventory.
            if storedDevice != nil || storedInode != nil { return true }
            throw DatabaseError.sql(
                "noteLocatorIdentity: filesystem does not provide a persistent directory inode")
        }
        guard let storedInode else {
            guard storedDevice == nil else {
                throw DatabaseError.sql("noteLocatorIdentity: incomplete persisted root identity")
            }
            try execBinding("""
            UPDATE roots SET locator_device=?, locator_inode=? WHERE root_id=?;
            """) { stmt in
                try bind(stmt, 1, current.device)
                try bind(stmt, 2, current.inode)
                try bind(stmt, 3, rootID)
            }
            return false
        }
        // A legacy row that could not be upgraded during migration has no
        // trustworthy device baseline. Do not silently infer it during a scan.
        guard let storedDevice else { return true }
        return storedDevice != current.device || storedInode != current.inode
    }

    /// Human confirms same dir, only remounted: adopt the current device/inode pair.
    public func adoptRootLocatorIdentity(rootID: String) throws {
        guard let path = try rootLocatorPath(rootID) else {
            throw DatabaseError.sql(
                "adoptRootLocatorIdentity: no directory behind \(rootID)")
        }
        let identity = try rootDirectoryIdentity(atPath: path)
        guard identity.inode != 0 else {
            throw DatabaseError.sql(
                "adoptRootLocatorIdentity: filesystem does not provide a persistent inode")
        }
        try execBinding("""
        UPDATE roots
           SET locator_device=?, locator_inode=?, locator_identity_unverified=0
         WHERE root_id=?;
        """) { stmt in
            try bind(stmt, 1, identity.device)
            try bind(stmt, 2, identity.inode)
            try bind(stmt, 3, rootID)
        }
    }

    /// Audit rows from automatic adoption land in the append-only index (same
    /// mechanism as failure audit, no new table, no migration): identity =
    /// `root-identity-adoption:<root_id>`, append-only, read back verbatim via
    /// `resolveIndexIdentity` + `readObject`.
    public static let rootIdentityAdoptionIndexPrefix = "root-identity-adoption:"
    public static let rootIdentityAdoptionSchema = "root-identity-adoption-v1"

    public static func rootIdentityAdoptionIdentity(rootID: String) -> String {
        rootIdentityAdoptionIndexPrefix + rootID
    }

    /// Content digest proves identity: automatic adoption, plus an audit row.
    ///
    /// The measure is more direct than device/inode: the settled bytes themselves.
    /// Every index-only row is read back from the registered locator and compared
    /// against the settled digest with the retrieval measure (tail window included);
    /// all must match. Carried-object/body fast paths are skipped; no rows, no adoption.
    ///
    /// Adoption and audit share one transaction: no audit, no adoption — better to
    /// degrade than leave an identity change nobody knows about. Any proof failure
    /// degrades only this root and does not throw; a real carrier fault is then also
    /// reported as stale here, but the strict path still records it, not silent.
    ///
    /// Boundary: redirection is not an identity gap. A registered path replaced by a
    /// symlink to elsewhere is still refused loudly, neither degraded nor adopted; a
    /// missing directory throws `sourceGone`, which the caller collects as stale.
    ///
    /// Complexity: on proof failure, every index-only row of the root re-runs the
    /// proof (it stops at the first mismatch), worst case O(n·k). In the targeted
    /// volume-swap/migration scenario proof succeeds, the flag clears once, and this
    /// path is not reached.
    func adoptRootIDIfContentSame(rootID: String) throws -> Bool {
        guard let locator = try rootLocatorPath(rootID) else { return false }
        // Reuse `openDirectoryNoFollow`'s first guard — after realpath the path must
        // still equal the registered path — to tell redirection from identity gap.
        let probeFD = try openDirectoryNoFollow(atPath: locator)
        LibC.close(probeFD)
        var proved = 0
        var unproved = false
        try forEachSettledFileRow(rootIDs: [rootID]) { row in
            guard !unproved else { return }
            guard (row.objectID ?? "").isEmpty, row.legacy.isEmpty else { return }
            do {
                if let hook = beforeRootIdentityProofForTesting {
                    beforeRootIdentityProofForTesting = nil
                    try hook()
                }
                _ = try searchableFileText(row, provingRootIdentity: true)
                proved += 1
            } catch {
                if error is CancellationError { throw error }
                if let databaseError = error as? DatabaseError,
                   case .executionFailure = databaseError {
                    throw databaseError
                }
                unproved = true
            }
        }
        guard proved > 0, !unproved else { return false }
        let event: [String: Any] = [
            "schema_version": Self.rootIdentityAdoptionSchema,
            "root_id": rootID,
            "reason": "settled content digests prove the same root",
            "proved_index_only_files": proved,
            "recorded_at": SnapshotContract.timestamp(Date()),
        ]
        do {
            try transaction {
                try adoptRootLocatorIdentity(rootID: rootID)
                let objectID = try ensureObject(
                    try JSONSerialization.data(
                        withJSONObject: event,
                        options: [.sortedKeys, .withoutEscapingSlashes]))
                _ = try appendIndexEntryTx(
                    identity: Self.rootIdentityAdoptionIdentity(rootID: rootID),
                    objectID: objectID)
            }
        } catch {
            if error is CancellationError { throw error }
            if let databaseError = error as? DatabaseError,
               case .executionFailure = databaseError {
                throw databaseError
            }
            return false
        }
        return true
    }
}
