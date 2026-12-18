#if os(Windows)
import WinSDK
#endif
import Foundation
import CSQLite

/// Demand-driven information retrieval (execute_demand semantics): canonical
/// demand input, execution, content hits, settled-file search and index-only
/// source data. Split verbatim from ESISIndexSearch.swift along its existing
/// sections; no logic change.

extension ESISDatabase {
    // MARK: - Demand-driven information retrieval (execute_demand semantics)

    public struct DemandRetrieval: Equatable, Sendable {
        public let demandID: String
        public let reused: Bool
        public let hits: [ContentHit]
        public let resultSHA256: String
        public let status: String
    }

    /// The canonical input basis of a demand: the query plus every settled
    /// file-content digest under the requested roots, in `root/path=sha` form,
    /// ordered by `(root_id, relative_path)`. One helper serves both the
    /// retrieval demand (`executeInformationDemand`) and settlement consumption,
    /// so both compare the SAME input basis. Passing nil or an empty root list
    /// means every registered root.
    public struct CanonicalDemandInput: Equatable, Sendable {
        public struct Entry: Equatable, Sendable {
            public let rootID: String
            public let relativePath: String
            public let contentSHA256: String
            public let objectID: String?

            public init(rootID: String, relativePath: String,
                        contentSHA256: String, objectID: String?) {
                self.rootID = rootID
                self.relativePath = relativePath
                self.contentSHA256 = contentSHA256
                self.objectID = objectID
            }
        }

        public let query: String
        public let rootIDs: [String]
        public let entries: [Entry]
        public let canonical: String
        public let digest: String

        public init(query: String, rootIDs: [String], entries: [Entry],
                    canonical: String, digest: String) {
            self.query = query
            self.rootIDs = rootIDs
            self.entries = entries
            self.canonical = canonical
            self.digest = digest
        }
    }

    /// Caller owns any transaction; the query reads the current settled content
    /// index, so a consumption computing this inside `BEGIN IMMEDIATE` cannot
    /// race a content settlement (which also opens a write transaction).
    public func canonicalDemandInput(
        query: String, rootIDs: [String]? = nil
    ) throws -> CanonicalDemandInput {
        var sql = "SELECT root_id, relative_path, content_sha256, object_id FROM file_contents"
        var bound: [String] = []
        if let rootIDs, !rootIDs.isEmpty {
            bound = Array(Set(rootIDs)).sorted()
            sql += " WHERE root_id IN ("
                + Array(repeating: "?", count: bound.count).joined(separator: ",") + ")"
        }
        sql += " ORDER BY root_id, relative_path;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (index, root) in bound.enumerated() {
            try bind(stmt, Int32(index + 1), root)
        }
        let reserved = "\u{001E}"
        guard !query.contains(reserved) else {
            throw DatabaseError.sql("canonicalDemandInput: query contains reserved U+001E")
        }
        if let rootIDs, rootIDs.contains(where: { $0.contains(reserved) }) {
            throw DatabaseError.sql("canonicalDemandInput: root scope contains reserved U+001E")
        }

        var digests: [String] = []
        var roots: [String] = []
        var entries: [CanonicalDemandInput.Entry] = []
        while try stepRowOrDone(stmt) {
            func col(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            let root = col(0)
            let path = col(1)
            let sha = col(2)
            guard !root.contains(reserved), !path.contains(reserved) else {
                throw DatabaseError.sql(
                    "canonicalDemandInput: source root/path contains reserved U+001E")
            }
            digests.append("\(root)/\(path)=\(sha)")
            if !roots.contains(root) { roots.append(root) }
            let objectID = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : col(3)
            entries.append(.init(rootID: root, relativePath: path,
                                 contentSHA256: sha, objectID: objectID))
        }

        // Preserve the historical byte-for-byte basis for ordinary components.
        // The legacy grammar is not injective when a component contains one of
        // its separators (query '|', entry ';', field '=' or root/path '/').
        let needsStructuredEncoding =
            query.contains(where: { "|;=".contains($0) }) ||
            entries.contains { entry in
                entry.rootID.contains(where: { "|;=/".contains($0) }) ||
                    entry.relativePath.contains(where: { "|;=".contains($0) })
            }
        let canonical: String
        if needsStructuredEncoding {
            let structured: [String: Any] = [
                "version": 2,
                "query": query,
                "entries": entries.map { entry in
                    [
                        "root_id": entry.rootID,
                        "relative_path": entry.relativePath,
                        "content_sha256": entry.contentSHA256,
                    ]
                },
            ]
            canonical = "\u{001E}vericarry-demand-input-v2:" + (try Self.canonicalJSON(structured))
        } else {
            canonical = query + "|" + digests.joined(separator: ";")
        }
        return CanonicalDemandInput(
            query: query, rootIDs: roots, entries: entries,
            canonical: canonical,
            digest: NativeSHA256.hexDigest(Data(canonical.utf8)))
    }

    /// Legacy demand resolution. No production caller remains: the live path is
    /// `InformationLoop.resolve`, which adds the source bindings this
    /// function does not write. Kept because the tests and the stored-basis
    /// format (see `invalidateRetrievalSettlesTx`) still refer to
    /// it; do not wire new callers to it.
    ///
    /// Execute one information demand: demand_id = SHA256(query + registered roots
    /// + canonical concat of all settled content digests). Same demand with a valid
    /// settlement → return the settled result directly (**no recomputation**; ES₁
    /// settled relations are legally reused by ES₂). Any input digest change → new
    /// demand, recompute, write a new settlement, mark the old invalidated. Each
    /// result item is digest-bound; a deterministic consumer creates no content.
    ///
    /// "Old settlement invalidated" means invalidated by source change, not
    /// latest-wins cleanup. `invalidateRetrievalSettlesTx` /
    /// `markSettlesInvalidTx`. Same-query settlements coexist; none
    /// is promoted (`ConflictingSettlementTests`); no same-query invalidation UPDATE.
    public func executeInformationDemand(
        query: String, rootID: String? = nil, limit: Int = 200
    ) throws -> DemandRetrieval {
        // The input basis, cache check, result scan and publication must observe
        // one database revision. BEGIN IMMEDIATE also prevents a competing root
        // settlement from changing file_contents between these stages.
        return try transactionResult {
            // 1) Input digest: query + relevant roots' settled digests (canonical)
            let canonicalInput = try canonicalDemandInput(
                query: query, rootIDs: rootID.map { [$0] })
            // Candidate addresses must resolve; a missing one is an error. But a
            // candidate is not a dependency: a demand's canonical input is the whole
            // root file list (~700 candidates); writing each as a dependency edge
            // makes 99% of 184k edges candidate lists, not referenced information.
            for entry in canonicalInput.entries where entry.objectID == nil {
                // Index-only settlement: the address is the identity record's
                // metadata object, not a copy of the entity bytes.
                let identity = "file:\(entry.rootID)/\(entry.relativePath)"
                guard try latestIndexObjectID(identity: identity) != nil else {
                    throw DatabaseError.sql(
                        "executeInformationDemand: missing metadata object address for \(identity)")
                }
            }
            let canonical = canonicalInput.canonical
            // The result limit and filename-index matches both change the
            // persisted hit set, so they are part of retrieval identity.
            let effectiveLimit = max(0, limit)
            let filenameHits = try fileNameHits(
                query: query, rootID: rootID, limit: effectiveLimit)
            let demandBasis = try Self.canonicalJSON([
                "canonical_input": canonical,
                "root_scope": rootID.map { $0 as Any } ?? NSNull(),
                "result_limit": effectiveLimit,
                "filename_hits": filenameHits.map {
                    ["root_id": $0.rootID, "relative_path": $0.relativePath]
                },
            ])
            let demandID = NativeSHA256.hexDigest(Data(demandBasis.utf8))
            let roots = canonicalInput.rootIDs

            // Validate locator-backed bytes before considering a cached result:
            // settled database rows can be unchanged while physical files move.
            var currentHits = try searchSettledContent(
                query: query, rootID: rootID, limit: effectiveLimit,
                strictSourceValidation: true)
            if currentHits.isEmpty { currentHits = filenameHits }

            // 2) Reuse check: same demand and valid settlement → read settled object
            let settled = try prepare("""
            SELECT result_object_id, result_sha256, result_json FROM retrieval_settlements
            WHERE demand_id=? AND status='valid';
            """)
            try bind(settled, 1, demandID)
            let settledRC = sqlite3_step(settled)
            if settledRC == SQLITE_ROW {
                func col(_ i: Int32) -> String {
                    sqlite3_column_text(settled, i).map { String(cString: $0) } ?? ""
                }
                let objectID = col(0)
                let storedSHA = col(1)
                let legacyJSON = col(2)
                sqlite3_finalize(settled)

                let data: Data?
                if !objectID.isEmpty {
                    do {
                        if let hook = beforeDemandCacheObjectReadForTesting {
                            beforeDemandCacheObjectReadForTesting = nil
                            try hook(objectID)
                        }
                        data = try readObject(objectID)
                    } catch let error as DatabaseError {
                        // A missing or byte/address-mismatched cache object is a
                        // cache miss. A SQLite execution failure is a carrier
                        // failure and must not be hidden by recomputation.
                        guard case .sql = error else { throw error }
                        data = nil
                    }
                } else {
                    data = Data(legacyJSON.utf8)
                }
                if let data,
                    NativeSHA256.hexDigest(data) == storedSHA,
                    let rows = try? JSONDecoder().decode([ContentHit].self, from: data),
                    rows == currentHits
                {
                    return DemandRetrieval(
                        demandID: demandID, reused: true, hits: rows,
                        resultSHA256: storedSHA, status: "reused")
                }
            } else {
                sqlite3_finalize(settled)
                guard settledRC == SQLITE_DONE else {
                    throw Self.sqliteFailure(handle, resultCode: settledRC)
                }
            }

            // 3) Recompute: one DB snapshot; validate each locator, then retrieve
            let hits = currentHits
            let resultData = try JSONEncoder().encode(hits)
            let resultSHA = NativeSHA256.hexDigest(resultData)

            // 4) Results to object store; settlement keeps refs; index logs demand id
            let objectID = try ensureObject(resultData)
            // No latest-wins sweep: a statement here must not invalidate every
            // other retrieval settlement carrying the same query text. Mutually
            // exclusive settlements all remain retrievable and none is promoted
            // to "the answer" (ConflictingSettlementTests). Staleness is this
            // row's own business: invalidate only when a source it cited changes,
            // through invalidateRetrievalSettlesTx /
            // markSettlesInvalidTx.
            try execBinding("""
            INSERT INTO retrieval_settlements(
                demand_id, query, root_ids, root_ids_json, inputs_digest,
                result_sha256, result_json, hit_count, status, settled_at, result_object_id)
            VALUES(?,?,?,?,?,?,'',?,?,?,?)
            ON CONFLICT(demand_id) DO UPDATE SET
                query=excluded.query, root_ids=excluded.root_ids,
                root_ids_json=excluded.root_ids_json, inputs_digest=excluded.inputs_digest,
                result_sha256=excluded.result_sha256, result_json='',
                hit_count=excluded.hit_count, status='valid',
                settled_at=excluded.settled_at, result_object_id=excluded.result_object_id;
            """) { stmt in
                try bind(stmt, 1, demandID)
                try bind(stmt, 2, query)
                try bind(stmt, 3, roots.joined(separator: ","))
                try bind(stmt, 4, try Self.canonicalJSON(Array(Set(roots)).sorted()))
                try bind(stmt, 5, demandBasis)
                try bind(stmt, 6, resultSHA)
                try bind(stmt, 7, Int64(hits.count))
                try bind(stmt, 8, "valid")
                try bind(stmt, 9, Self.stamp(Date()))
                try bind(stmt, 10, objectID)
            }
            _ = try appendIndexEntryTx(
                identity: "demand:\(demandID)", objectID: objectID)

            return DemandRetrieval(
                demandID: demandID, reused: false, hits: hits,
                resultSHA256: resultSHA, status: "settled")
        }
    }

    /// Deterministic consumer for filename/path hits (part of the demand result).
    private func fileNameHits(query: String, rootID: String?, limit: Int) throws -> [ContentHit] {
        guard limit > 0 else { return [] }
        var sql = """
        SELECT root_id, relative_path FROM external_files
        WHERE relative_path LIKE ? AND COALESCE(status,'present')='present'
        """
        if rootID != nil { sql += " AND root_id=" + Self.sqlQuotedLiteral(rootID!) }
        sql += " ORDER BY relative_path LIMIT \(limit);"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, "%" + query + "%")
        guard limit > 0 else { return [] }
        var hits: [ContentHit] = []
        while hits.count < limit {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                func col(_ i: Int32) -> String {
                    guard let c = sqlite3_column_text(stmt, i) else { return "" }
                    return String(cString: c)
                }
                hits.append(ContentHit(
                    rootID: col(0), relativePath: col(1), lineNo: 0,
                    lineText: col(1)))
                continue
            }
            guard rc == SQLITE_DONE else {
                throw Self.sqliteFailure(handle, resultCode: rc)
            }
            return hits
        }
        // The SQL query has the same LIMIT, so reaching this count is a
        // deliberate bounded completion rather than a partial error result.
        return hits
    }

    public struct ContentHit: Equatable, Sendable, Codable {
        public let rootID: String
        public let relativePath: String
        public let lineNo: Int
        public let lineText: String
    }

    /// Information topology retrieval: keyword hits on the settled file index
    /// (row level). Index stores only locator + digest, so text is read from the
    /// root locator and the settlement digest is verified each time: changed disk
    /// without resettlement → no hit; ES resettles; IS stores/verifies only.
    public func searchSettledContent(query: String, rootID: String? = nil, limit: Int = 200)
        throws -> [ContentHit]
    {
        // Non-strict form: currently a test/query entry point only —
        // production demand settlement takes the strict overload below.
        // Historical content whose source is unavailable is skipped for this
        // call; a readable source whose digest changed is also skipped, but
        // remains separately classified by InformationLoop.
        try searchSettledContent(
            query: query, rootID: rootID, limit: limit,
            strictSourceValidation: false)
    }

    private func searchSettledContent(
        query: String, rootID: String?, limit: Int,
        strictSourceValidation: Bool
    ) throws -> [ContentHit] {
        guard !query.isEmpty, limit > 0 else { return [] }
        let rows = try settledFileRows(rootID: rootID)
        var hits: [ContentHit] = []
        for row in rows {
            let body: String
            do {
                body = try searchableFileText(row)
            } catch let error as DatabaseError {
                if !strictSourceValidation {
                    switch error {
                    case .staleExternalSource, .sourceUnavailable:
                        continue
                    default:
                        break
                    }
                }
                throw error
            }
            for (idx, line) in body.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where line.localizedCaseInsensitiveContains(query) {
                hits.append(ContentHit(
                    rootID: row.rootID, relativePath: row.relativePath,
                    lineNo: idx + 1, lineText: String(line.prefix(200))))
                if hits.count >= limit { return hits }
            }
        }
        return hits
    }

    struct SettledFileRow {
        let rootID: String
        let relativePath: String
        let digest: String
        let objectID: String?
        let legacy: Data
        let indexedSize: Int64?
    }

    func settledFileRows(rootID: String?) throws -> [SettledFileRow] {
        try settledFileRows(rootIDs: rootID.map { [$0] })
    }

    /// Compatibility collection API. InformationLoop uses the row callback below
    /// so a root with many settled files does not retain every legacy BLOB at once.
    func settledFileRows(rootIDs: [String]?) throws -> [SettledFileRow] {
        var rows: [SettledFileRow] = []
        try forEachSettledFileRow(rootIDs: rootIDs) { rows.append($0) }
        return rows
    }

    /// Visit one settled file row at a time. An empty or nil scope retains the
    /// historical all-roots behavior; non-empty scopes are pushed into SQLite.
    func forEachSettledFileRow(
        rootIDs: [String]?, _ body: (SettledFileRow) throws -> Void
    ) throws {
        let scopedRootIDs = Array(Set(rootIDs ?? [])).sorted()
        var sql = """
        SELECT f.root_id, f.relative_path, f.content_sha256, f.object_id, f.content, e.size
        FROM file_contents f
        LEFT JOIN external_files e
          ON e.root_id=f.root_id AND e.relative_path=f.relative_path
        """
        if !scopedRootIDs.isEmpty {
            let placeholders = Array(repeating: "?", count: scopedRootIDs.count)
                .joined(separator: ",")
            sql += " WHERE f.root_id IN (\(placeholders))"
        }
        sql += " ORDER BY f.root_id COLLATE BINARY, f.relative_path COLLATE BINARY;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (index, rootID) in scopedRootIDs.enumerated() {
            try bind(stmt, Int32(index + 1), rootID)
        }
        while true {
            try checkInfoScanCancellation()
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                func text(_ i: Int32) -> String? {
                    sqlite3_column_text(stmt, i).map { String(cString: $0) }
                }
                let bytes = Int(sqlite3_column_bytes(stmt, 4))
                let legacy = sqlite3_column_blob(stmt, 4).map { Data(bytes: $0, count: bytes) } ?? Data()
                let indexedSize: Int64? = sqlite3_column_type(stmt, 5) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(stmt, 5)
                try body(SettledFileRow(
                    rootID: text(0) ?? "", relativePath: text(1) ?? "",
                    digest: text(2) ?? "", objectID: text(3),
                    legacy: legacy, indexedSize: indexedSize))
                continue
            }
            guard rc == SQLITE_DONE else {
                throw Self.sqliteFailure(handle, resultCode: rc)
            }
            return
        }
    }

    /// Resolve and verify every settled text row. Missing, unreadable or changed
    /// index-only sources are errors, not ordinary no-match results: silently
    /// skipping one would let a partial retrieval be persisted under a full basis.
    ///
    /// One root's identity gap is the exception: self-prove content first, else
    /// `.staleExternalSource`—one doubtful point must not break whole-index retrieval.
    /// The two callers of the shared index-only source reader, and the only
    /// places they deliberately differ: retrieval surfaces a vanished source as
    /// a stale marker (and owns the self-proving loop that may re-pin to the
    /// directory's current identity and adopt an unusable locator when the
    /// content proves it is the same root), while the content query answers a
    /// vanished or unlocatable source with nil.
    enum IndexOnlySourceContext {
        case retrieval(provingRootIdentity: Bool)
        case contentQuery

        var label: String {
            switch self {
            case .retrieval: return "searchableFileText"
            case .contentQuery: return "carriedFileContent"
            }
        }
    }

    /// Scan-scoped memo for the self-proving adoption loop. A root whose
    /// settled bytes cannot prove its identity fails the same way for every
    /// one of its files: re-running the proof per file re-reads the same
    /// prefix bytes only to reach the same refusal. Allow one attempt per root
    /// per retrieval scan; a failed root stays fail-closed (stale markers, no
    /// adoption, no audit row) and the next scan retries fresh. Callers that
    /// pass nil keep per-file behavior.
    final class RootAdoptionScanMemo {
        var unprovable: Set<String> = []
    }

    /// The shared spine of the two index-only live-source reads: pin the
    /// registered root identity (or, in the self-proving loop, the directory's
    /// current identity), prove the opened directory is the same directory we
    /// checked, validate the index-only metadata contract (locator / sha256 /
    /// size), then read the tail window or the bounded full file and verify the
    /// framed digest. Returns nil only under `.contentQuery` for a vanished or
    /// unlocatable source; every mismatch throws. The directory fd is opened,
    /// re-verified (verifyRootDescriptorName) and closed inside.
    func indexOnlySourceData(
        rootID: String, relativePath: String, digest: String,
        indexedSize: Int64?, context: IndexOnlySourceContext,
        adoptionMemo: RootAdoptionScanMemo? = nil
    ) throws -> Data? {
        let label = context.label
        func stale() -> DatabaseError {
            .staleExternalSource(rootID: rootID, relativePath: relativePath)
        }
        guard let locator = try rootLocatorPath(rootID) else {
            if case .contentQuery = context { return nil }
            throw DatabaseError.sourceUnavailable(
                rootID: rootID, relativePath: relativePath)
        }
        guard !relativePath.isEmpty,
            !relativePath.split(separator: "/").contains("..")
        else {
            if case .contentQuery = context { return nil }
            throw DatabaseError.sql(
                "\(label): invalid relative path for \(rootID)/\(relativePath)")
        }
        func isContentQuery(_ context: IndexOnlySourceContext) -> Bool {
            if case .contentQuery = context { return true }
            return false
        }
        func mapGone<T>(_ body: () throws -> T) throws -> T {
            do {
                return try body()
            } catch ESISDatabase.DatabaseError.sourceGone {
                throw DatabaseError.sourceUnavailable(
                    rootID: rootID, relativePath: relativePath)
            } catch ESISDatabase.DatabaseError.sourceReadUnavailable {
                throw DatabaseError.sourceUnavailable(
                    rootID: rootID, relativePath: relativePath)
            }
        }
        // Index-only bytes still live at a path. Pin that path to the registered
        // root identity before opening it, then prove the opened descriptor is
        // the same directory we checked.
        //
        // A pin failure must not mean the whole library is unsearchable. The flag is
        // justified: device+inode change after a volume swap or migration, so
        // fail-closed is correct. The unjustified part is granularity: content proves
        // itself first; if unprovable, only this root leaves this retrieval and the
        // rest proceed; the strict path still throws stale, never a partial baseline.
        let snapshot: RootLocatorSnapshot
        switch context {
        case .retrieval(let provingRootIdentity):
            if provingRootIdentity {
                // Self-proof needs the directory's current true identity, not the
                // recorded pair: static lstat, not a probe-overridable instance method.
                let identity = try mapGone { try Self.directoryIdentity(atPath: locator) }
                snapshot = RootLocatorSnapshot(
                    path: URL(fileURLWithPath: locator, isDirectory: true)
                        .standardizedFileURL.path,
                    device: identity.device, inode: UInt64(bitPattern: identity.inode))
            } else {
                do {
                    snapshot = try mapGone { try rootLocatorSnapshot(rootID: rootID) }
                } catch let error as DatabaseError {
                    guard case .rootLocatorUnusable = error else { throw error }
                    if let memo = adoptionMemo, memo.unprovable.contains(rootID) {
                        throw DatabaseError.staleExternalSource(
                            rootID: rootID, relativePath: relativePath)
                    }
                    guard try mapGone({
                        try adoptRootIDIfContentSame(rootID: rootID)
                    }) else {
                        adoptionMemo?.unprovable.insert(rootID)
                        throw DatabaseError.staleExternalSource(
                            rootID: rootID, relativePath: relativePath)
                    }
                    snapshot = try mapGone { try rootLocatorSnapshot(rootID: rootID) }
                }
            }
        case .contentQuery:
            do {
                snapshot = try rootLocatorSnapshot(rootID: rootID)
            } catch let error as DatabaseError {
                switch error {
                case .sourceGone, .sourceReadUnavailable:
                    return nil
                default:
                    throw error
                }
            }
        }
        guard snapshot.path == URL(fileURLWithPath: locator, isDirectory: true)
                .standardizedFileURL.path else {
            throw DatabaseError.sql(
                "\(label): registered root path now resolves elsewhere")
        }
        let rootDirectoryFD: Int32
        do {
            rootDirectoryFD = try openDirectoryNoFollow(atPath: locator)
        } catch let error as DatabaseError {
            if isContentQuery(context) {
                switch error {
                case .sourceGone, .sourceReadUnavailable: return nil
                default: throw error
                }
            }
            switch error {
            case .sourceGone, .sourceReadUnavailable:
                throw DatabaseError.sourceUnavailable(
                    rootID: rootID, relativePath: relativePath)
            default:
                throw error
            }
        }
        defer { LibC.close(rootDirectoryFD) }
        var openedRoot = FileStat()
        guard LibC.fstat(rootDirectoryFD, &openedRoot) == 0 else {
            throw DatabaseError.sourceUnavailable(
                rootID: rootID, relativePath: relativePath)
        }
        guard Int64(openedRoot.st_dev) == snapshot.device,
              UInt64(openedRoot.st_ino) == snapshot.inode else {
            throw DatabaseError.sql(
                "\(label): opened root does not match its registered identity")
        }

        // Index-only metadata is itself a content-addressed object. It records
        // whether the settled digest covers the whole file or a tail window and
        // the exact raw window size needed to reproduce that digest.
        let identity = "file:\(rootID)/\(relativePath)"
        func readSource(
            maximumBytes: Int?, tailBytes: Int? = nil,
            maximumTotalBytesRead: Int
        ) throws -> NoFollowFileRead? {
            do {
                return try readRootFileNoFollow(
                    rootDirectoryFD: rootDirectoryFD,
                    relativePath: relativePath,
                    maximumBytes: maximumBytes,
                    tailBytes: tailBytes,
                    maximumTotalBytesRead: maximumTotalBytesRead)
            } catch let error as DatabaseError {
                if isContentQuery(context) {
                    switch error {
                    case .sourceGone, .sourceReadUnavailable: return nil
                    default: throw error
                    }
                }
                switch error {
                case .sourceGone, .sourceReadUnavailable:
                    throw DatabaseError.sourceUnavailable(
                        rootID: rootID, relativePath: relativePath)
                default:
                    throw error
                }
            }
        }
        guard let metadataObjectID = try latestIndexObjectID(identity: identity),
              !metadataObjectID.isEmpty else {
            throw DatabaseError.sql(
                "\(label): missing index-only metadata for \(rootID)/\(relativePath)")
        }
        let metadataData = try readObject(metadataObjectID)
        guard let metadata = try JSONSerialization.jsonObject(with: metadataData)
                as? [String: Any],
              let metadataLocator = metadata["locator"] as? String,
              let metadataDigest = metadata["sha256"] as? String,
              let metadataSize = metadata["size"] as? Int64,
              metadataSize >= 0 else {
            throw DatabaseError.sql(
                "\(label): malformed index-only metadata for \(rootID)/\(relativePath)")
        }
        guard metadataLocator == identity, metadataDigest == digest,
              indexedSize == nil || indexedSize == metadataSize else {
            throw stale()
        }

        if metadata["is_tail"] as? Bool == true {
            let maximumTailReadBytes = 64 * 1024 * 1024
            guard let tailWindowBytes = metadata["tail_bytes"] as? Int,
                  tailWindowBytes > 0, tailWindowBytes <= maximumTailReadBytes,
                  metadataSize > 0, metadataSize <= Int64(Int.max) else {
                throw stale()
            }
            guard let read = try readSource(
                maximumBytes: tailWindowBytes - 1,
                tailBytes: tailWindowBytes,
                // Force the bounded tail path based on the read window, not
                // the original full source size. If the source shrank but is
                // still larger than the tail budget, a size-based threshold
                // would try to read the whole changed file and throw a generic
                // budget error instead of classifying it as stale.
                maximumTotalBytesRead: tailWindowBytes) else {
                return nil
            }
            guard read.isTail, read.size == metadataSize, let rawTail = read.data else {
                throw stale()
            }
            let indexedData = Self.indexedTailData(rawTail)
            let framed = NativeSHA256.hexDigest(
                Data("tail:\(metadataSize):".utf8) + indexedData)
            guard framed == digest else {
                throw stale()
            }
            do {
                try verifyRootDescriptorName(rootDirectoryFD, path: locator)
            } catch let error as DatabaseError {
                if isContentQuery(context) {
                    switch error {
                    case .sourceGone, .sourceReadUnavailable: return nil
                    default: throw error
                    }
                }
                switch error {
                case .sourceGone, .sourceReadUnavailable:
                    throw DatabaseError.sourceUnavailable(
                        rootID: rootID, relativePath: relativePath)
                default:
                    throw error
                }
            }
            return indexedData
        }

        // Full-file index-only revalidation is bounded independently of the
        // caller's custom scan limits; larger sources require a tail marker.
        let maximumFullReadBytes = 64 * 1024 * 1024
        guard metadataSize <= Int64(maximumFullReadBytes) else {
            throw stale()
        }
        guard let read = try readSource(
            maximumBytes: Int(metadataSize),
            maximumTotalBytesRead: maximumFullReadBytes) else { return nil }
        guard !read.isTail, read.size == metadataSize, let data = read.data,
              NativeSHA256.hexDigest(data) == digest else {
            throw stale()
        }
        do {
            try verifyRootDescriptorName(rootDirectoryFD, path: locator)
        } catch let error as DatabaseError {
            if isContentQuery(context) {
                switch error {
                case .sourceGone, .sourceReadUnavailable: return nil
                default: throw error
                }
            }
            switch error {
            case .sourceGone, .sourceReadUnavailable:
                throw DatabaseError.sourceUnavailable(
                    rootID: rootID, relativePath: relativePath)
            default:
                throw error
            }
        }
        return data
    }

    func searchableFileText(
        _ row: SettledFileRow, adoptionMemo: RootAdoptionScanMemo? = nil
    ) throws -> String {
        try searchableFileText(row, provingRootIdentity: false, adoptionMemo: adoptionMemo)
    }

    /// `provingRootIdentity` is true only in the self-proof path below: registered
    /// identity is not yet adopted, so pinning must fail and should fail — the proof
    /// is "still these bytes", not "still this mount point". Otherwise both paths
    /// share one byte-for-byte measure; there is no second digest framework.
    func searchableFileText(
        _ row: SettledFileRow, provingRootIdentity: Bool,
        adoptionMemo: RootAdoptionScanMemo? = nil
    ) throws -> String {
        if let objectID = row.objectID, !objectID.isEmpty {
            let data = try readObject(objectID)
            if NativeSHA256.hexDigest(data) == row.digest {
                return String(decoding: data, as: UTF8.self)
            }
            // A carried tail is stored as the indexed text window, while its
            // content digest is framed with the full source size. Verify that
            // representation instead of comparing it to a whole-file digest.
            if let indexedSize = row.indexedSize, indexedSize >= 0,
               NativeSHA256.hexDigest(Data("tail:\(indexedSize):".utf8) + data) == row.digest {
                return String(decoding: data, as: UTF8.self)
            }
            throw DatabaseError.sql(
                "searchableFileText: carried object digest mismatch for \(row.rootID)/\(row.relativePath)")
        }
        if !row.legacy.isEmpty {
            if NativeSHA256.hexDigest(row.legacy) == row.digest {
                return String(decoding: row.legacy, as: UTF8.self)
            }
            if let indexedSize = row.indexedSize, indexedSize >= 0,
               NativeSHA256.hexDigest(Data("tail:\(indexedSize):".utf8) + row.legacy) == row.digest {
                return String(decoding: row.legacy, as: UTF8.self)
            }
            throw DatabaseError.sql(
                "searchableFileText: legacy content digest mismatch for \(row.rootID)/\(row.relativePath)")
        }
        guard let data = try indexOnlySourceData(
            rootID: row.rootID, relativePath: row.relativePath,
            digest: row.digest, indexedSize: row.indexedSize,
            context: .retrieval(provingRootIdentity: provingRootIdentity),
            adoptionMemo: adoptionMemo)
        else {
            // .retrieval never answers nil; the compiler needs this branch.
            throw DatabaseError.staleExternalSource(
                rootID: row.rootID, relativePath: row.relativePath)
        }
        return String(decoding: data, as: UTF8.self)
    }
}
