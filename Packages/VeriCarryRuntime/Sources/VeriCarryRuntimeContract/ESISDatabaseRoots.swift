import Foundation
import CSQLite

extension ESISDatabase {
    // MARK: - External roots / work-file / agent-session indexing
    //
    // The database stores INDEXES and metadata only — NEVER the external file
    /// Remove a registered root and invalidate every result whose source scope
    /// included it. Bindings deliberately have no FK to external_files: they are
    /// historical provenance, so deleting the index rows alone would orphan the
    /// file IDs and make later changes under a re-registered root invisible to
    /// affectedClosure. Invalidate the dependency closure before the FK cascades.
    /// Remove a registered locator without invalidating the information whose
    /// historical source was inside it. A root removal is not evidence that a
    /// pinned value changed; the result remains valid and the source dependency
    /// remains in IS. Append detach snapshots before the inventory cascade so a
    /// human can still see the last known locations.
    public func removeRoot(rootID: String) throws {
        try transaction {
            let rootExists: Bool
            do {
                let root = try prepare("SELECT 1 FROM roots WHERE root_id=?;")
                defer { sqlite3_finalize(root) }
                try bind(root, 1, rootID)
                rootExists = try stepRowOrDone(root)
            }
            guard rootExists else { return }

            let locationStmt = try prepare("""
            SELECT l.dependency_id, l.root_id, l.relative_path, l.content_digest
              FROM external_source_location_events l
              JOIN (
                  SELECT root_id, relative_path, MAX(event_id) AS event_id
                    FROM external_source_location_events
                   WHERE root_id=? GROUP BY root_id, relative_path
              ) latest ON latest.event_id=l.event_id
             WHERE l.action='attach';
            """)
            defer { sqlite3_finalize(locationStmt) }
            try bind(locationStmt, 1, rootID)
            var currentLocations: [(dependencyID: String, rootID: String,
                                    relativePath: String, contentDigest: String?)] = []
            while try stepRowOrDone(locationStmt) {
                currentLocations.append((
                    sqlite3_column_text(locationStmt, 0).map { String(cString: $0) } ?? "",
                    sqlite3_column_text(locationStmt, 1).map { String(cString: $0) } ?? "",
                    sqlite3_column_text(locationStmt, 2).map { String(cString: $0) } ?? "",
                    sqlite3_column_text(locationStmt, 3).map { String(cString: $0) }))
            }
            for location in currentLocations {
                try appendExtSourceLocEventTx(
                    dependencyID: location.dependencyID,
                    rootID: location.rootID,
                    relativePath: location.relativePath,
                    contentDigest: location.contentDigest,
                    action: "detach", reason: "root-removed")
            }

            // The root FK may reject removal when an agent session still refers
            // to it. The enclosing transaction then rolls back the detach rows.
            try execBinding("DELETE FROM roots WHERE root_id = ?;") { stmt in
                try bind(stmt, 1, rootID)
            }
        }
    }

    /// Read the new JSON scope from its dedicated column; fall back to the
    /// historical comma-joined column only when that column is NULL. Empty scope
    /// means all roots, preserving the existing retrieval contract.
    static func retrievalScopeIncludesRoot(
        legacyStoredRootIDs: String, jsonStoredRootIDs: String?, rootID: String
    ) -> Bool {
        if let jsonStoredRootIDs {
            guard let data = jsonStoredRootIDs.data(using: .utf8),
                  let roots = try? JSONDecoder().decode([String].self, from: data) else {
                // A malformed explicit JSON scope cannot be trusted; fail closed.
                return true
            }
            return roots.isEmpty || roots.contains(rootID)
        }
        return retrievalScopeIncludesRoot(legacyStoredRootIDs, rootID: rootID)
    }

    /// Legacy values are comma-joined strings. Exact membership is safe for
    /// ordinary IDs. For delimiter-bearing targets, match the contiguous token
    /// sequence conservatively because old boundaries cannot be reconstructed.
    static func retrievalScopeIncludesRoot(
        _ storedRootIDs: String, rootID: String
    ) -> Bool {
        guard !storedRootIDs.isEmpty else { return true }
        let legacyIDs = storedRootIDs
            .split(separator: ",", omittingEmptySubsequences: false)
            .map(String.init)
        if legacyIDs.contains(rootID) { return true }
        let targetParts = rootID
            .split(separator: ",", omittingEmptySubsequences: false)
            .map(String.init)
        guard targetParts.count > 1, legacyIDs.count >= targetParts.count else {
            return false
        }
        for start in 0...(legacyIDs.count - targetParts.count) {
            if Array(legacyIDs[start..<(start + targetParts.count)]) == targetParts {
                return true
            }
        }
        return false
    }

    public struct RootRow: Equatable, Sendable {
        public let rootID: String
        public let category: String
        public let displayName: String?
        public let locatorType: String?
        public let status: String
    }

    /// List registered external roots (optionally one category), read-only.
    /// Same index-read pattern as ``listExternalFiles(rootID:)``.
    public func listRoots(category: String? = nil) throws -> [RootRow] {
        let sql = category == nil
            ? "SELECT root_id, category, display_name, locator_type, status FROM roots ORDER BY root_id;"
            : "SELECT root_id, category, display_name, locator_type, status FROM roots WHERE category="
                + Self.sqlQuotedLiteral(category!) + " ORDER BY root_id;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var rows: [RootRow] = []
        while try stepRowOrDone(stmt) {
            func col(_ i: Int32) -> String {
                guard let c = sqlite3_column_text(stmt, i) else { return "" }
                return String(cString: c)
            }
            rows.append(RootRow(
                rootID: col(0), category: col(1), displayName: col(2),
                locatorType: col(3), status: col(4)))
        }
        return rows
    }

    public struct RootLocatorSnapshot: Equatable, Sendable {
        public let path: String
        public let device: Int64
        public let inode: UInt64
    }

    public struct RootFileSnapshot: Equatable, Sendable {
        public let relativePath: String
        public let data: Data
        public let size: Int64
        public let modificationDate: Date?
        public let statIdentity: SnapshotContract.StatIdentity
    }

    /// Read-only root identity check for callers that must not bypass the
    /// explicit adoption path. A root is capturable only after its persistent
    /// device/inode pair has been established and any legacy identity gap adopted.
    /// Filesystems reporting inode 0 cannot provide a stable directory identity
    /// and are refused; device + zero is not unique within a filesystem.
    public func rootLocatorSnapshot(rootID: String) throws -> RootLocatorSnapshot {
        guard let registeredPath = try rootLocatorPath(rootID) else {
            throw DatabaseError.rootLocatorUnusable(
                rootID: rootID,
                detail: "rootLocatorSnapshot: no path locator for \(rootID)")
        }
        let canonicalPath = try canonicalDirectoryPath(atPath: registeredPath)
        let current = try rootDirectoryIdentity(atPath: canonicalPath)

        let stmt = try prepare("""
        SELECT locator_device, locator_inode, locator_identity_unverified
          FROM roots WHERE root_id=? AND locator_type='path';
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        guard try stepRowOrDone(stmt) else {
            throw DatabaseError.sql("rootLocatorSnapshot: unknown root \(rootID)")
        }
        let registeredDevice: Int64? = sqlite3_column_type(stmt, 0) == SQLITE_NULL
            ? nil : sqlite3_column_int64(stmt, 0)
        let registeredInode: Int64? = sqlite3_column_type(stmt, 1) == SQLITE_NULL
            ? nil : sqlite3_column_int64(stmt, 1)
        let identityUnverified = sqlite3_column_int(stmt, 2) != 0
        guard !identityUnverified else {
            throw DatabaseError.rootLocatorUnusable(
                rootID: rootID,
                detail: "rootLocatorSnapshot: legacy root identity is unverified; "
                    + "explicit adoption is required")
        }
        guard current.inode != 0 else {
            throw DatabaseError.rootLocatorUnusable(
                rootID: rootID,
                detail: "rootLocatorSnapshot: filesystem does not provide a "
                    + "persistent directory inode")
        }
        guard let registeredDevice, let registeredInode else {
            throw DatabaseError.rootLocatorUnusable(
                rootID: rootID,
                detail: "rootLocatorSnapshot: root identity is not established or is "
                    + "incomplete; settle or adopt it first")
        }
        guard registeredDevice == current.device, registeredInode == current.inode else {
            throw DatabaseError.rootLocatorUnusable(
                rootID: rootID,
                detail: "rootLocatorSnapshot: root device/inode identity changed; "
                    + "explicit adoption is required")
        }

        return RootLocatorSnapshot(
            path: canonicalPath, device: current.device,
            inode: UInt64(bitPattern: current.inode))
    }

    /// Read a bounded set of regular files through a pinned root descriptor.
    /// The expected snapshot is captured before path enumeration; both the
    /// opened descriptor and the path at the end must still identify that root.
    public func captureRootFiles(
        rootID: String,
        expected: RootLocatorSnapshot,
        relativePaths: [String],
        maximumFiles: Int,
        maximumBytesPerFile: Int,
        maximumTotalBytesRead: Int
    ) throws -> [RootFileSnapshot] {
        guard maximumFiles >= 0, maximumBytesPerFile >= 0,
              maximumTotalBytesRead >= 0 else {
            throw DatabaseError.sql("captureRootFiles: negative resource limit")
        }
        guard relativePaths.count <= maximumFiles else {
            throw DatabaseError.sql("captureRootFiles: maximum file count exceeded")
        }
        guard Set(relativePaths).count == relativePaths.count else {
            throw DatabaseError.sql("captureRootFiles: duplicate relative path")
        }
        let current = try rootLocatorSnapshot(rootID: rootID)
        guard current == expected else {
            throw DatabaseError.sql("captureRootFiles: root changed during enumeration")
        }

        let rootFD = try openDirectoryNoFollow(atPath: expected.path)
        defer { LibC.close(rootFD) }
        var openedInfo = FileStat()
        guard LibC.fstat(rootFD, &openedInfo) == 0,
              Int64(openedInfo.st_dev) == expected.device,
              UInt64(openedInfo.st_ino) == expected.inode else {
            throw DatabaseError.sql("captureRootFiles: opened root differs from captured identity")
        }

        var totalBytesRead = 0
        var snapshots: [RootFileSnapshot] = []
        snapshots.reserveCapacity(relativePaths.count)
        for relativePath in relativePaths.sorted() {
            try Task.checkCancellation()
            let remaining = maximumTotalBytesRead - totalBytesRead
            let read = try readRootFileNoFollow(
                rootDirectoryFD: rootFD,
                relativePath: relativePath,
                maximumBytes: maximumBytesPerFile,
                maximumTotalBytesRead: remaining)
            guard let data = read.data else {
                // A file larger than the per-file policy is deliberately not
                // embedded, matching the IS scanner's text-capture policy.
                continue
            }
            guard data.count <= remaining else {
                throw DatabaseError.sql("captureRootFiles: aggregate byte budget exceeded")
            }
            totalBytesRead += data.count
            snapshots.append(RootFileSnapshot(
                relativePath: relativePath, data: data, size: read.size,
                modificationDate: read.modificationDate,
                statIdentity: SnapshotContract.StatIdentity(
                    device: String(read.device),
                    inode: String(read.inode),
                    modificationNanoseconds: String(read.modificationNanoseconds))))
        }
        try verifyRootDescriptorStillNamed(rootFD, path: expected.path)
        return snapshots
    }
}
