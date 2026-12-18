import Foundation
import CSQLite

extension ESISDatabase {
    // MARK: - External root / file index

    public func upsertRoot(rootID: String, category: String, displayName: String?,
                           locatorType: String?, status: String) throws {
        let now = Self.stamp( Date())
        try execBinding("""
        INSERT INTO roots(root_id, category, display_name, locator_type, status, created_at, last_scanned_at)
        VALUES(?,?,?,?,?,?,NULL)
        ON CONFLICT(root_id) DO UPDATE SET
            category=excluded.category,
            display_name=COALESCE(excluded.display_name, display_name),
            locator_type=COALESCE(excluded.locator_type, locator_type),
            status=excluded.status;
        """) { stmt in
            try bind(stmt, 1, rootID)
            try bind(stmt, 2, category)
            try bind(stmt, 3, displayName)
            try bind(stmt, 4, locatorType)
            try bind(stmt, 5, status)
            try bind(stmt, 6, now)
        }
    }

    /// Record that a root has just been fully scanned. Kept separate from
    /// `upsertRoot` so metadata refreshes never claim a scan that did not run.
    public func markRootScanned(_ rootID: String, status: String = "present") throws {
        try execBinding("""
        UPDATE roots SET status=?, last_scanned_at=? WHERE root_id=?;
        """) { stmt in
            try bind(stmt, 1, status)
            try bind(stmt, 2, Self.stamp(Date()))
            try bind(stmt, 3, rootID)
        }
    }

    /// Index one external file by root + relative path. Ensures the parent root
    /// exists (FK), then UPSERTs on UNIQUE(root_id, relative_path). Idempotent.
    public func indexExternalFile(rootID: String, category: String = "work",
                                  relativePath: String, kind: String?, size: Int64?,
                                  modifiedAt: String?, contentDigest: String?,
                                  status: String = "present") throws {
        try upsertRoot(rootID: rootID, category: category, displayName: nil,
                       locatorType: "path", status: status)
        let now = Self.stamp( Date())
        try execBinding("""
        INSERT INTO external_files(root_id, relative_path, kind, size, modified_at, content_digest, indexed_at, last_seen_at, status)
        VALUES(?,?,?,?,?,?,?,?,?)
        ON CONFLICT(root_id, relative_path) DO UPDATE SET
            kind=excluded.kind, size=excluded.size, modified_at=excluded.modified_at,
            content_digest=excluded.content_digest, last_seen_at=excluded.last_seen_at, status=excluded.status;
        """) { stmt in
            try bind(stmt, 1, rootID)
            try bind(stmt, 2, relativePath)
            try bind(stmt, 3, kind)
            try bind(stmt, 4, size)
            try bind(stmt, 5, modifiedAt)
            try bind(stmt, 6, contentDigest)
            try bind(stmt, 7, now)
            try bind(stmt, 8, now)
            try bind(stmt, 9, status)
        }
    }

    /// Directory import (reconcile): one row per (directory, name); title from name.
    ///
    /// Every file on disk gets a row, binaries too (empty content); files that vanish
    /// are marked `missing`, **not deleted** — a lost source never edits history.
    /// Human-edited titles are never overwritten: a title is a display name only.
    ///
    /// Idempotent: re-import refreshes only size / modified / last_seen_at.
    @discardableResult
    public func importDirectoryNames(
        rootID: String, rootURL: URL, maxDepth: Int = 64,
        maxObservedFiles: Int = 4_096, maxVisitedEntries: Int = 16_384
    ) throws -> DirectoryNameImportReport {
        let root = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let scanRootIdentity = try rootDirectoryIdentity(atPath: root.path)
        let entries = try Self.manifestWalk(
            root: root, maxDepth: maxDepth, skipping: nil,
            maxObservedFiles: maxObservedFiles, maxVisitedEntries: maxVisitedEntries)
        if try rootDirectoryIdentity(atPath: root.path) != scanRootIdentity {
            throw DatabaseError.sql(
                "importDirectoryNames: root directory changed during enumeration")
        }
        let mainStems = Self.mainStemsByDirectory(entries)
        let stamp = Self.manifestFormatter()

        return try transactionResult {
            if try rootDirectoryIdentity(atPath: root.path) != scanRootIdentity {
                throw DatabaseError.sql(
                    "importDirectoryNames: root directory changed before inventory commit")
            }
            // Root ID is a stable locator identity, not a reusable bucket for
            // whichever directory the caller selected most recently.
            let rootRecord: (locatorType: String, displayName: String)?
            do {
                let probe = try prepare("""
                SELECT locator_type, display_name FROM roots WHERE root_id=?;
                """)
                defer { sqlite3_finalize(probe) }
                try bind(probe, 1, rootID)
                if try stepRowOrDone(probe) {
                    let locatorType = sqlite3_column_text(probe, 0)
                        .map { String(cString: $0) } ?? ""
                    let displayName = sqlite3_column_text(probe, 1)
                        .map { String(cString: $0) } ?? ""
                    rootRecord = (locatorType, displayName)
                } else {
                    rootRecord = nil
                }
            }
            if let rootRecord {
                guard rootRecord.locatorType == "path", !rootRecord.displayName.isEmpty else {
                    throw DatabaseError.sql(
                        "importDirectoryNames: root \(rootID) has no path locator")
                }
                let registeredPath = URL(fileURLWithPath: rootRecord.displayName)
                    .resolvingSymlinksInPath().standardizedFileURL.path
                guard registeredPath == root.path else {
                    throw DatabaseError.sql(
                        "importDirectoryNames: registered root locator changed for \(rootID)")
                }
            } else {
                try upsertRoot(rootID: rootID, category: "work", displayName: root.path,
                               locatorType: "path", status: "registered")
            }
            // Adding the directory also fixes the space's identity. An existing space is left
            // untouched: re-import only rechecks path and file name, so human-edited titles survive.
            try ensureSpaceForRoot(rootID: rootID, folderName: root.lastPathComponent)
            // A path may resolve to another directory (mount replaced, bind mount, volume
            // change): manifest cannot prove old file is gone; must not mark missing.
            let identityChanged = try noteLocatorIdentity(
                rootID: rootID, path: root.path)
            guard !identityChanged else {
                throw DatabaseError.sql(
                    "importDirectoryNames: root directory identity changed; "
                        + "adoptRootLocatorIdentity must be called before importing")
            }

            var known: [String: String] = [:]
            let select = try prepare(
                "SELECT relative_path, COALESCE(title,'') FROM external_files WHERE root_id=?;")
            defer { sqlite3_finalize(select) }
            try bind(select, 1, rootID)
            while try stepRowOrDone(select) {
                let path = sqlite3_column_text(select, 0).map { String(cString: $0) } ?? ""
                let title = sqlite3_column_text(select, 1).map { String(cString: $0) } ?? ""
                known[path] = title
            }

            var inserted = 0
            var refreshed = 0
            for (relative, url) in entries {
                let directory = (relative as NSString).deletingLastPathComponent
                let (derived, _) = Self.manifestTitle(
                    ofFile: url.lastPathComponent, mainStem: mainStems[directory])
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                let size = (attributes[.size] as? NSNumber)?.int64Value
                let modified = (attributes[.modificationDate] as? Date)
                    .map { stamp.string(from: $0) }
                let previous = known.removeValue(forKey: relative)
                let title = (previous?.isEmpty == false) ? previous! : derived
                let now = Self.stamp(Date())
                try execBinding("""
                INSERT INTO external_files(root_id, relative_path, kind, size, modified_at,
                    content_digest, indexed_at, last_seen_at, status, title, title_source)
                VALUES(?,?,NULL,?,?,NULL,?,?,'present',?,'filename')
                ON CONFLICT(root_id, relative_path) DO UPDATE SET
                    size=excluded.size, modified_at=excluded.modified_at,
                    last_seen_at=excluded.last_seen_at, status='present',
                    title=excluded.title;
                """) { stmt in
                    try bind(stmt, 1, rootID)
                    try bind(stmt, 2, relative)
                    try bind(stmt, 3, size)
                    try bind(stmt, 4, modified)
                    try bind(stmt, 5, now)
                    try bind(stmt, 6, now)
                    try bind(stmt, 7, title)
                }
                if previous == nil { inserted += 1 } else { refreshed += 1 }
            }

            // A directory inventory is an agent tool result, not proof that an
            // unseen path was deleted. Absence does not mutate source identity,
            // status, dependencies, or carried history.

            if try rootDirectoryIdentity(atPath: root.path) != scanRootIdentity {
                throw DatabaseError.sql(
                    "importDirectoryNames: root directory changed during inventory commit")
            }
            return DirectoryNameImportReport(
                files: entries.count, inserted: inserted, refreshed: refreshed,
                missing: 0)
        }
    }

    /// First import creates the space: title = folder name, marked placeholder
    /// ('filename'). Existing space is untouched; re-import only rechecks path.
    private func ensureSpaceForRoot(rootID: String, folderName: String) throws {
        guard !folderName.isEmpty else { return }
        let probe = try prepare("SELECT space_id FROM roots WHERE root_id=?;")
        try bind(probe, 1, rootID)
        let found = try stepRowOrDone(probe)
        let alreadySet = found && sqlite3_column_type(probe, 0) != SQLITE_NULL
        sqlite3_finalize(probe)
        guard found, !alreadySet else { return }
        let space = try createSpace(
            title: folderName, kind: "directory", titleSource: "filename")
        try setRootSpace(rootID: rootID, spaceID: space.spaceID)
    }

    /// A human title edit changes only the display name, not the unique key
    /// (root_id + relative_path). Re-import does not overwrite an edited title.
    public func updateExternalFileTitle(
        rootID: String, relativePath: String, title: String
    ) throws {
        try execBinding("""
        UPDATE external_files SET title=?, title_source='human'
         WHERE root_id=? AND relative_path=?;
        """) { stmt in
            try bind(stmt, 1, title)
            try bind(stmt, 2, rootID)
            try bind(stmt, 3, relativePath)
        }
    }

    /// Reads a row's title for recheck.
    public func externalFileTitle(rootID: String, relativePath: String) throws -> String? {
        let stmt = try prepare(
            "SELECT title FROM external_files WHERE root_id=? AND relative_path=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        try bind(stmt, 2, relativePath)
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: c)
    }

    /// Index an agent session, referencing its source root by id only.
    public func indexAgentSession(sessionID: String, adapterID: String?,
                                  sourceRootID: String?, metadataDigest: String?,
                                  syncStatus: String = "indexed") throws {
        let now = Self.stamp( Date())
        try execBinding("""
        INSERT INTO agent_sessions(session_id, adapter_id, source_root_id, metadata_digest, sync_status, created_at)
        VALUES(?,?,?,?,?,?)
        ON CONFLICT(session_id) DO UPDATE SET
            adapter_id=excluded.adapter_id, source_root_id=excluded.source_root_id,
            metadata_digest=excluded.metadata_digest, sync_status=excluded.sync_status;
        """) { stmt in
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, adapterID)
            try bind(stmt, 3, sourceRootID)
            try bind(stmt, 4, metadataDigest)
            try bind(stmt, 5, syncStatus)
            try bind(stmt, 6, now)
        }
    }

    public struct ExternalFileRow: Equatable {
        public let rootID: String
        public let relativePath: String
        public let status: String
    }

    /// Step a SELECT and collect the first three TEXT columns as rows (index reads
    /// only; used for verification and reporting).
    public func listExternalFiles(rootID: String? = nil) throws -> [ExternalFileRow] {
        let sql = rootID == nil
            ? "SELECT root_id, relative_path, status FROM external_files ORDER BY root_id, relative_path;"
            : "SELECT root_id, relative_path, status FROM external_files WHERE root_id='" + rootID!.replacingOccurrences(of: "'", with: "''") + "' ORDER BY relative_path;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var rows: [ExternalFileRow] = []
        while try stepRowOrDone(stmt) {
            func col(_ i: Int32) -> String {
                guard let c = sqlite3_column_text(stmt, i) else { return "" }
                return String(cString: c)
            }
            rows.append(ExternalFileRow(rootID: col(0), relativePath: col(1), status: col(2)))
        }
        return rows
    }
}
