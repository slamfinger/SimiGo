#if os(Windows)
import WinSDK
#endif
import Foundation
import CSQLite

/// Working directory content settlement: what each root now holds, the delta
/// against the last settlement, and the registered-root reconcile pass. Split
/// verbatim from ESISIndexSearch.swift along its existing sections; no logic
/// change.

extension ESISDatabase {
    // MARK: - Working directory content settlement (ES/IS: index results persisted; Δ reused)

    public struct ContentSettleReport: Equatable, Sendable {
        public let scanned: Int
        public let reused: Int
        public let settled: Int
        public let skippedBinaryOrLarge: Int
        public let changed: Int
        /// Legacy report field. Directory-scan absence is not deletion evidence,
        /// so this counter stays zero; unavailability is reported by an actual read.
        public let removed: Int
        public let invalidatedSettlements: Int
        public let objectsCreated: Int
        public let deduplicated: Int
        public let bytesAddressed: Int
        /// True when the pass built only a physical index (locator/digest/size)
        /// and did not copy entity bytes into the object store.
        public let indexOnly: Bool
        /// Bytes read from the filesystem to compute digests / validate text.
        /// These are read-only; `bytesAddressed` stays the copy measure.
        public let entityBytesRead: Int
        /// The path still exists but answers with a different directory inode:
        /// a mount was replaced, a bind mount appeared, or the volume changed.
        /// Nothing was removed or invalidated on this pass — the inventory was
        /// not trusted as evidence of absence.
        public let locatorIdentityChanged: Bool
    }

    private struct FileContentState {
        let digest: String
        let objectID: String?
    }

    private struct PendingSettlement {
        let relativePath: String
        let url: URL
        let data: Data
        let digest: String
        let size: Int64
        let modified: String?
        /// The source's own timestamp for this version. This is the world clock
        /// the interval is expressed in; `recorded_at` is when ES saw it.
        let modifiedDate: Date?
        let previous: FileContentState?
        /// Raw bytes read for a tail-window digest, before dropping a partial line.
        let tailWindowBytes: Int?
    }

    /// Settle a root: SHA-256 each file, store content by address (identical bytes
    /// once); `file_contents` keeps only identity/digest refs. Index and stable-source
    /// deps append ledger records; history is never overwritten. New bytes form a
    /// new revision; an absent path is not a deletion, revokes no ref, invalidates
    /// no dependency. Text test: valid UTF-8 and ≤ fileByteCap.
    /// Root-wide guards default to 16,384 visited entries, 4,096 regular files,
    /// and 64 MiB of bytes read. The aggregate read cap also bounds Data retained
    /// in pending settlements.
    @discardableResult
    public func settleWorkRootContents(
        rootID: String, rootURL: URL, category: String = "work",
        fileByteCap: Int = 1 << 20, tailBytes: Int = 256 << 10, maxDepth: Int = 4,
        maxObservedFiles: Int = 4_096,
        maxVisitedEntries: Int = 16_384,
        maxTotalBytesRead: Int = 64 * 1024 * 1024,
        carryText: Bool = true
    ) throws -> ContentSettleReport {
        // Serialize the baseline snapshot, filesystem observation and all index
        // mutations. Otherwise two overlapping scans can commit in reverse order
        // and let an older observation overwrite a newer settlement.
        var sourceRetryCount = 0
        var revalidationRejected = false
        while true {
            do {
                revalidationRejected = false
                return try transactionResult {
        let fm = FileManager.default
        guard fileByteCap >= 0, tailBytes >= 0, maxDepth > 0,
              maxObservedFiles >= 0, maxObservedFiles < Int.max,
              maxVisitedEntries >= 0, maxTotalBytesRead >= 0 else {
            throw DatabaseError.sql("settleWorkRootContents: invalid scan limits")
        }
        let inventoryRowLimit = Int64(maxObservedFiles) + 1
        let requestedRootPath = try canonicalDirectoryPath(atPath: rootURL.path)
        let requestedRoot = URL(fileURLWithPath: requestedRootPath, isDirectory: true)
        let scanRoot: URL
        if let registeredPath = try rootLocatorPath(rootID) {
            let registeredRoot = URL(fileURLWithPath: registeredPath).standardizedFileURL
            guard registeredRoot.path == requestedRoot.path else {
                throw DatabaseError.sql(
                    "settleWorkRootContents: registered root locator changed for \(rootID)")
            }
            scanRoot = registeredRoot
        } else {
            scanRoot = requestedRoot
        }
        let rootDirectoryFD = try openDirectoryNoFollow(atPath: scanRoot.path)
        defer { LibC.close(rootDirectoryFD) }
        // file_contents references roots, so the root must exist before any
        // content row is written (new roots start here, not in the index pass).
        // Recording the absolute path here is what makes the locator evidence
        // durable: later metadata-only upserts must not erase it.
        try upsertRoot(rootID: rootID, category: category,
                       displayName: scanRoot.path,
                       locatorType: "path", status: "present")
        // Same path, new directory: replaced mount, bind mount, or swapped volume
        // looks like this. Missing files is not a deletion; no cleanup step runs.
        let locatorIdentityChanged = try noteLocatorIdentity(
            rootID: rootID, path: scanRoot.path)
        if locatorIdentityChanged {
            // The caller must explicitly adopt this physical directory with
            // adoptRootLocatorIdentity before any bytes can be settled under
            // the existing root ID. Merely suppressing removals is insufficient:
            // a same-relative-path file could otherwise overwrite the old
            // digest and invalidate the old root's dependent settlements.
            return ContentSettleReport(
                scanned: 0, reused: 0, settled: 0,
                skippedBinaryOrLarge: 0, changed: 0, removed: 0,
                invalidatedSettlements: 0, objectsCreated: 0,
                deduplicated: 0, bytesAddressed: 0,
                indexOnly: !carryText, entityBytesRead: 0,
                locatorIdentityChanged: true)
        }
        var previous: [String: FileContentState] = [:]
        let prevStmt = try prepare("""
        SELECT relative_path, content_sha256, object_id FROM file_contents
        WHERE root_id=? ORDER BY relative_path LIMIT ?;
        """)
        defer { sqlite3_finalize(prevStmt) }
try bind(prevStmt, 1, rootID)
        try bind(prevStmt, 2, inventoryRowLimit)
        while try stepRowOrDone(prevStmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(prevStmt, i).map { String(cString: $0) } ?? ""
            }
            previous[text(0)] = FileContentState(
                digest: text(1),
                objectID: sqlite3_column_type(prevStmt, 2) == SQLITE_NULL ? nil : text(2))
        }
        guard previous.count <= maxObservedFiles else {
            throw DatabaseError.sql(
                "settleWorkRootContents: prior file_contents inventory exceeds maxObservedFiles (\(maxObservedFiles))")
        }

        // Files absent from a directory enumeration are not observed values.
        // Keep the existing index projection and carried information unchanged;
        // availability is resolved only when a consumer actually opens the source.

        var scanned = 0, reused = 0, skipped = 0
        var visitedEntries = 0
        var entityBytesRead = 0
        var pending: [PendingSettlement] = []
        var indexedFiles: [(
            rel: String, url: URL, size: Int64, modified: String?, digest: String?,
            device: Int64, inode: UInt64,
            modificationNanoseconds: Int64, changeTimeNanoseconds: Int64,
            descriptorForFinalCheck: Int32?
        )] = []
        defer {
            for file in indexedFiles {
                if let descriptor = file.descriptorForFinalCheck {
                    LibC.close(descriptor)
                }
            }
        }
        // Detached snapshots need their original inode held through the final
        // check so rename/hard-link churn can be distinguished from later writes.
        // Keep this small enough for macOS processes with conservative FD limits.
        let maximumDetachedFinalCheckDescriptors = 64
        var retainedDetachedFinalCheckDescriptors = 0
        let modifiedFormatter = ISO8601DateFormatter()

        var nonTextPaths = Set<String>()
        var enumerationFailure: (path: String, message: String)?
        guard let enumerator = fm.enumerator(
            at: scanRoot,
            includingPropertiesForKeys: [
                .isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
            ],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { url, error in
                if enumerationFailure == nil {
                    enumerationFailure = (url.path, error.localizedDescription)
                }
                // A skipped subtree would make the observed path set incomplete.
                return false
            })
        else {
            // Enumerating an unreadable root must not look like "every file was
            // deleted" — that would strand the carried content behind a mass
            // invalidation. Refuse and leave the previous settlement intact.
            throw DatabaseError.sql(
                "settleWorkRootContents: cannot enumerate root \(rootID)")
        }
        while let file = enumerator.nextObject() as? URL {
            visitedEntries += 1
            guard visitedEntries <= maxVisitedEntries else {
                throw DatabaseError.sql(
                    "settleWorkRootContents: maxVisitedEntries exceeded (\(maxVisitedEntries))")
            }
            var enumeratedInfo = FileStat()
            let lstatResult = file.path.withCString { LibC.lstat($0, &enumeratedInfo) }
            guard lstatResult == 0 else {
                throw DatabaseError.sql(
                    "settleWorkRootContents: cannot inspect \(file.path): \(LibC.errorMessage(LibC.lastErrorCode))")
            }
            let relative = relativePath(of: file, under: scanRoot)
            let fileType = enumeratedInfo.st_mode & LibC.fileTypeMask
            if fileType == LibC.directoryMode {
                if !relative.isEmpty,
                   relative.split(separator: "/").count >= maxDepth {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard !relative.isEmpty,
                  relative.split(separator: "/").count <= maxDepth else { continue }
            guard fileType == LibC.regularFileMode else {
                throw DatabaseError.sql(
                    "settleWorkRootContents: refuses symbolic or non-regular source \(relative)")
            }
            guard scanned < maxObservedFiles else {
                throw DatabaseError.sql(
                    "settleWorkRootContents: maxObservedFiles exceeded (\(maxObservedFiles))")
            }
            let enumeratedSize = Int64(enumeratedInfo.st_size)
            guard enumeratedSize >= 0 else {
                throw DatabaseError.sql(
                    "settleWorkRootContents: negative source size for \(relative)")
            }
            let remainingBytes = maxTotalBytesRead - entityBytesRead
            if enumeratedSize <= Int64(fileByteCap) {
                guard enumeratedSize <= Int64(remainingBytes) else {
                    throw DatabaseError.sql(
                        "settleWorkRootContents: maxTotalBytesRead exceeded (\(maxTotalBytesRead))")
                }
            }

            // Every component is opened relative to the pinned root FD; no
            // symlink can redirect either an intermediate directory or the leaf.
            // The helper also checks the opened file's fstat size against the
            // remaining aggregate budget, not only this earlier lstat snapshot.
            let canRetainDetachedDescriptor =
                retainedDetachedFinalCheckDescriptors < maximumDetachedFinalCheckDescriptors
            let read = try readRootFileNoFollow(
                rootDirectoryFD: rootDirectoryFD,
                relativePath: relative,
                maximumBytes: fileByteCap,
                tailBytes: tailBytes,
                maximumTotalBytesRead: remainingBytes,
                retainDescriptorForFinalCheck: canRetainDetachedDescriptor)
            guard !read.detachedSnapshot || read.descriptorForFinalCheck != nil else {
                throw DatabaseError.sql(
                    "settleWorkRootContents: detached snapshot descriptor budget exceeded "
                        + "(\(maximumDetachedFinalCheckDescriptors))")
            }
            if read.descriptorForFinalCheck != nil {
                retainedDetachedFinalCheckDescriptors += 1
            }
            var finalCheckDescriptor = read.descriptorForFinalCheck
            defer {
                if let descriptor = finalCheckDescriptor {
                    LibC.close(descriptor)
                }
            }
            guard read.device == Int64(enumeratedInfo.st_dev),
                  read.inode == UInt64(enumeratedInfo.st_ino) else {
                throw DatabaseError.sql(
                    "settleWorkRootContents: source changed during scan: \(relative)")
            }

            scanned += 1
            let size = read.size
            let modified = read.modificationDate.map {
                modifiedFormatter.string(from: $0)
            }
            guard let data = read.data else {
                skipped += 1
                indexedFiles.append((
                    relative, file, size, modified, nil,
                    read.device, read.inode,
                    read.modificationNanoseconds, read.changeTimeNanoseconds,
                    finalCheckDescriptor))
                finalCheckDescriptor = nil
                continue
            }

            // A tail window is not the whole document: bind the digest to the
            // file's size so an append always reads as a change, and so a tail
            // digest can never collide with a whole-file digest of the same
            // bytes.
            let indexedData = read.isTail ? Self.indexedTailData(data) : data
            let digest = read.isTail
                ? NativeSHA256.hexDigest(Data("tail:\(size):".utf8) + indexedData)
                : NativeSHA256.hexDigest(indexedData)
            let nextEntityBytesRead = entityBytesRead.addingReportingOverflow(data.count)
            guard !nextEntityBytesRead.overflow,
                  nextEntityBytesRead.partialValue <= maxTotalBytesRead else {
                throw DatabaseError.sql(
                    "settleWorkRootContents: maxTotalBytesRead exceeded (\(maxTotalBytesRead))")
            }
            entityBytesRead = nextEntityBytesRead.partialValue
            indexedFiles.append((
                relative, file, size, modified, digest,
                read.device, read.inode,
                read.modificationNanoseconds, read.changeTimeNanoseconds,
                finalCheckDescriptor))
            finalCheckDescriptor = nil
            // Above `fileByteCap` the settled bytes are a tail window, so the
            // whole-file UTF-8 test below never runs and a binary file would
            // settle as prose. Sniff the head instead: a NUL byte in the first
            // 512 bytes is not text, and rejecting it here avoids treating and
            // re-scanning a large binary as a text source on every turn.
            if read.isTail, headLooksBinary(
                rootDirectoryFD: rootDirectoryFD, relativePath: relative) {
                nonTextPaths.insert(relative)
                skipped += 1
                continue
            }
            guard String(data: indexedData, encoding: .utf8) != nil else {
                // A tail window may begin mid-codepoint even when the complete
                // file is valid UTF-8. Only a full-file read establishes non-text.
                if !read.isTail { nonTextPaths.insert(relative) }
                skipped += 1
                continue
            }
            if let old = previous[relative], old.digest == digest,
                carryText ? old.objectID != nil : old.objectID == nil
            {
                reused += 1
                continue
            }
            pending.append(PendingSettlement(
                relativePath: relative, url: file, data: indexedData, digest: digest,
                size: size, modified: modified, modifiedDate: read.modificationDate,
                previous: previous[relative],
                tailWindowBytes: read.isTail ? data.count : nil))
        }

        // Enumeration errors can occur after some descendants were yielded.
        // Abort before computing removals or opening the settlement transaction.
        if let failure = enumerationFailure {
            throw DatabaseError.sql(
                "settleWorkRootContents: cannot enumerate \(failure.path): \(failure.message)")
        }

        // Enumeration uses the canonical path while file reads use the pinned
        // descriptor. If that path was replaced after the initial identity
        // check, an empty successor directory could otherwise look like every
        // old file disappeared. Verify the path still names the pinned root
        // before interpreting the observed set as an inventory.
        let afterEnumerationHook = afterRootEnumerationForTesting
        afterRootEnumerationForTesting = nil
        afterEnumerationHook?()
        try verifyRootDescriptorName(rootDirectoryFD, path: scanRoot.path)

        // Absence from an inventory cannot establish ENOENT at the consumption
        // point and cannot establish a content change. A new path is not inferred
        // to be a rename of an old dependency; the agent must explicitly associate
        // it through the move API. Preserve old path projections and settlement
        // history until such an observation/association is made.
        let removed = 0
        var invalidated = Set<String>()
        var created = 0, deduplicated = 0, bytesAddressed = 0
        let now = Self.stamp(Date())

        // Refresh the mutable path projection before assigning or resolving
        // stable source identities. The dependency id itself is never a path.
        for file in indexedFiles {
            try indexExternalFile(
                rootID: rootID, category: category,
                relativePath: file.rel,
                kind: file.url.pathExtension.isEmpty ? nil : file.url.pathExtension,
                size: file.size, modifiedAt: file.modified,
                contentDigest: file.digest)
            guard let digest = file.digest else { continue }
            let sourceDependencyID = try ensureExtSourceDepTx(
                rootID: rootID, relativePath: file.rel)
            // The index-only value address is an immutable carrier object holding
            // the exact digest observed from the file. It works for text and binary
            // files alike without copying entity bytes into IS.
            let digestAddress = try ensureObject(Data(digest.utf8))
            _ = try recordExtSourceContentObsTx(
                dependencyID: sourceDependencyID, rootID: rootID,
                relativePath: file.rel, contentAddress: digestAddress,
                sourceDigest: digest,
                reason: previous[file.rel] == nil ? "content-settle" : "content-update",
                // The world-clock intervals compare numeric stamps; the display
                // ISO string is not CAST-comparable.
                sourceTime: file.modified.flatMap {
                    modifiedFormatter.date(from: $0)
                }.map(Self.stamp))
            if nonTextPaths.contains(file.rel) {
                invalidated.formUnion(try markAllSourceItemsAbsentTx(
                    dependencyID: sourceDependencyID,
                    reason: "source-became-non-text"))
            }
        }

            for item in pending {
                if let old = item.previous {
                    invalidated.formUnion(try affectedClosure(
                        rootID: rootID, relativePath: item.relativePath))
                    try invalidateRetrievalSettlesTx(
                        rootID: rootID, relativePath: item.relativePath,
                        oldDigest: old.digest)
                }
                // Index-only mode stores a locator/digest/size record, never the
                // entity bytes. The object appended to the carrier ledger is that
                // metadata record, so the physical file stays the single copy of
                // its own content. carryText keeps the explicit carrier mode.
                let identity = "file:\(rootID)/\(item.relativePath)"
                let indexObject: (id: String, created: Bool)
                if carryText {
                    indexObject = try ensureObjectWithStatus(item.data)
                    bytesAddressed += item.data.count
                } else {
                    var metadata: [String: Any] = [
                        "locator": identity,
                        "sha256": item.digest,
                        "size": item.size,
                        "is_tail": item.tailWindowBytes != nil,
                    ]
                    if let tailWindowBytes = item.tailWindowBytes {
                        metadata["tail_bytes"] = tailWindowBytes
                    }
                    if let modified = item.modified { metadata["modified"] = modified }
                    let encoded = try JSONSerialization.data(
                        withJSONObject: metadata,
                        options: [.sortedKeys, .withoutEscapingSlashes])
                    indexObject = try ensureObjectWithStatus(encoded)
                }
                if indexObject.created { created += 1 } else { deduplicated += 1 }
                try execBinding("""
                INSERT INTO file_contents(
                    root_id, relative_path, content_sha256, content, settled_at, object_id)
                VALUES(?,?,?,'',?,?)
                ON CONFLICT(root_id, relative_path) DO UPDATE SET
                    content_sha256=excluded.content_sha256, content='',
                    settled_at=excluded.settled_at, object_id=excluded.object_id;
                """) { stmt in
                    try bind(stmt, 1, rootID)
                    try bind(stmt, 2, item.relativePath)
                    try bind(stmt, 3, item.digest)
                    try bind(stmt, 4, now)
                    if carryText {
                        try bind(stmt, 5, indexObject.id)
                    } else {
                        try bindNull(stmt, 5)
                    }
                }
                try execBinding("""
                INSERT INTO information_items(
                    item_id, kind, locator, source_version, source_payload_sha256, state, updated_at)
                VALUES(?,?,?,?,?,'AVAILABLE',?)
                ON CONFLICT(item_id) DO UPDATE SET
                    source_version=excluded.source_version,
                    source_payload_sha256=excluded.source_payload_sha256,
                    state='AVAILABLE', updated_at=excluded.updated_at;
                """) { stmt in
                    try bind(stmt, 1, identity)
                    try bind(stmt, 2, "file")
                    try bind(stmt, 3, item.url.path)
                    try bind(stmt, 4, item.modified ?? item.digest)
                    try bind(stmt, 5, item.digest)
                    try bind(stmt, 6, now)
                }
                _ = try appendIndexEntryTx(
                    identity: identity, objectID: indexObject.id)

            }
            try markSettlesInvalidTx(
                Array(invalidated), cause: "source-changed:\(rootID)")
            try markRootScanned(rootID)

            // Recheck after all source reads and writes, not only after
            // enumeration. A path replacement or same-inode rewrite in the
            // reconciliation window must roll back the inventory publication.
            let beforeCommitHook = beforeRootScanCommitForTesting
            beforeRootScanCommitForTesting = nil
            beforeCommitHook?()
            // Ordinary reads are reopened relative to the pinned root and compared
            // through ctime as well as identity/size/mtime. A same-size rewrite can
            // restore mtime, but cannot restore the inode's ctime.
            //
            // If metadata churn happened during the original read (rename/link),
            // the original descriptor is retained until this boundary. That lets
            // us accept the already byte-verified detached snapshot without
            // following its old path, while still detecting a later rewrite or
            // unlink of the same inode.
            for file in indexedFiles {
                if let descriptor = file.descriptorForFinalCheck {
                    var currentInfo = FileStat()
                    guard LibC.fstat(descriptor, &currentInfo) == 0 else {
                        throw DatabaseError.sql(
                            "settleWorkRootContents: final descriptor fstat failed: "
                                + LibC.errorMessage(LibC.lastErrorCode))
                    }
                    let currentMTime =
                        Int64(currentInfo.modificationTime.tv_sec) * 1_000_000_000
                        + Int64(currentInfo.modificationTime.tv_nsec)
                    let currentCTime =
                        Int64(currentInfo.changeTime.tv_sec) * 1_000_000_000
                        + Int64(currentInfo.changeTime.tv_nsec)
                    guard Int64(currentInfo.st_dev) == file.device,
                          UInt64(currentInfo.st_ino) == file.inode,
                          Int64(currentInfo.st_size) == file.size,
                          currentMTime == file.modificationNanoseconds,
                          currentCTime == file.changeTimeNanoseconds else {
                        revalidationRejected = true
                        throw DatabaseError.sourceChangedWhileBeingRead(path: file.rel)
                    }
                } else {
                    let current = try readRootFileNoFollow(
                        rootDirectoryFD: rootDirectoryFD,
                        relativePath: file.rel,
                        maximumBytes: 0,
                        tailBytes: nil,
                        maximumTotalBytesRead: 0)
                    guard current.device == file.device,
                          current.inode == file.inode,
                          current.size == file.size,
                          current.modificationNanoseconds == file.modificationNanoseconds,
                          current.changeTimeNanoseconds == file.changeTimeNanoseconds else {
                        revalidationRejected = true
                        throw DatabaseError.sourceChangedWhileBeingRead(path: file.rel)
                    }
                }
            }
            try verifyRootDescriptorName(rootDirectoryFD, path: scanRoot.path)

        return ContentSettleReport(
            scanned: scanned, reused: reused, settled: pending.count,
            skippedBinaryOrLarge: skipped,
            changed: pending.filter { $0.previous != nil }.count,
            removed: removed, invalidatedSettlements: invalidated.count,
            objectsCreated: created, deduplicated: deduplicated,
            bytesAddressed: bytesAddressed,
            indexOnly: !carryText, entityBytesRead: entityBytesRead,
            locatorIdentityChanged: locatorIdentityChanged)
                }
            } catch let error as DatabaseError {
                // Only a rejected pre-commit revalidation earns the single
                // retry. A read whose own verification failed is reported as
                // it stands; it must not get a second chance to look settled.
                guard sourceRetryCount == 0, revalidationRejected else { throw error }
                switch error {
                case .sourceChangedWhileBeingRead(_), .sourceGone(_):
                    // The first snapshot was overtaken while being read.
                    // Roll it back and retry against the bytes currently reachable.
                    // Only an observed changed value is published as a revision;
                    // an old path that disappeared remains a transient unavailable
                    // source rather than an inferred deletion.
                    sourceRetryCount += 1
                default:
                    throw error
                }
            }
        }
    }
}

extension ESISDatabase {
    public struct RootReconcileReport: Equatable, Sendable {
        public let rootCount: Int
        public let settledRoots: Int
        public let freshRoots: Int
        public let missingRoots: Int
        /// Registered before the locator was retained and therefore not
        /// re-scannable until registered again. Not a scan failure.
        public let unlocatableRoots: Int
        public let failedRoots: Int
        public let scanned: Int
        public let reused: Int
        public let changed: Int
        public let removed: Int
        public let invalidatedSettlements: Int
    }

    /// Scan budget for one registered root: the file cap (4,096) times the
    /// per-file tail window (256 KB). Used by reconcile and by launch bootstrap
    /// instead of a conservative 64 MiB single-settlement ceiling, which real
    /// desktop roots exceed by orders of magnitude.
    public static let rootScanReadBudget = 4_096 * (256 << 10)

    /// Re-index roots that are reachable at this call. An unlocatable or
    /// inaccessible root is counted in this call's report only: no root status,
    /// file status, dependency, or settlement validity is changed. Directory
    /// absence cannot establish a source value change. `minAgeSeconds` skips
    /// roots that were scanned recently, which bounds launch-time work.
    ///
    /// `carryText` defaults to index-only: the product keeps a locator + digest
    /// per file and never copies entity bytes into the store.
    @discardableResult
    public func reconcileRegisteredRoots(
        category: String = "work", minAgeSeconds: TimeInterval = 0,
        carryText: Bool = false,
        maxTotalBytesRead: Int = ESISDatabase.rootScanReadBudget
    ) throws -> RootReconcileReport {
        let fm = FileManager.default
        let stmt = try prepare("""
        SELECT root_id, display_name, last_scanned_at FROM roots
        WHERE category=? ORDER BY root_id;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, category)
        var rows: [(id: String, path: String?, scanned: String?)] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            rows.append((text(0) ?? "", text(1), text(2)))
        }
        try reset(stmt)

        var settledRoots = 0, freshRoots = 0, missingRoots = 0, failedRoots = 0
        var unlocatableRoots = 0
        var scanned = 0, reused = 0, changed = 0, removed = 0, invalidated = 0
        let now = Date()

        for row in rows {
            guard let path = row.path, !path.isEmpty else {
                unlocatableRoots += 1
                continue
            }
            if minAgeSeconds > 0, let scannedAt = row.scanned.flatMap(parseISO8601),
                now.timeIntervalSince(scannedAt) < minAgeSeconds
            {
                freshRoots += 1
                continue
            }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                // Unavailable is a per-call observation only. Preserve the
                // registered root and every dependent historical value.
                missingRoots += 1
                continue
            }
            do {
                let result = try settleWorkRootContents(
                    rootID: row.id, rootURL: URL(fileURLWithPath: path),
                    category: category,
                    maxTotalBytesRead: maxTotalBytesRead,
                    carryText: carryText)
                settledRoots += 1
                scanned += result.scanned
                reused += result.reused
                changed += result.changed
                removed += result.removed
                invalidated += result.invalidatedSettlements
            } catch {
                if error is CancellationError { throw error }
                if let databaseError = error as? DatabaseError,
                   case .executionFailure = databaseError {
                    throw databaseError
                }
                failedRoots += 1
            }
        }

        return RootReconcileReport(
            rootCount: rows.count, settledRoots: settledRoots,
            freshRoots: freshRoots, missingRoots: missingRoots,
            unlocatableRoots: unlocatableRoots,
            failedRoots: failedRoots, scanned: scanned, reused: reused,
            changed: changed, removed: removed,
            invalidatedSettlements: invalidated)
    }
}
