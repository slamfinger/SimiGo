import Darwin
import Foundation
import SQLite3

/// Carrier tables hold history, not mutable state. Triggers stop ordinary
/// UPDATE/DELETE; the authorizer additionally denies ALTER/DROP and any
/// UPDATE/DELETE that would remain after a trigger is dropped, so the
/// append-only guarantee does not depend on a trigger still being present.
private let simigoCarrierProtectedTables: Set<String> = [
    "is_objects",
    "is_index_entries",
    "is_dependency_entries",
    "topic_chains",
    "topic_aliases",
    "topic_segments",
    "topic_events",
    "topic_deltas",
    "topic_assignments",
]

private func simigoCarrierAuthorizer(
    _ userData: UnsafeMutableRawPointer?,
    _ action: Int32,
    _ arg1: UnsafePointer<CChar>?,
    _ arg2: UnsafePointer<CChar>?,
    _ dbName: UnsafePointer<CChar>?,
    _ trigger: UnsafePointer<CChar>?
) -> Int32 {
    let table: String?
    switch action {
    case SQLITE_ALTER_TABLE:
        // arg1 is the database name, arg2 the table name.
        table = arg2.map { String(cString: $0) }
    case SQLITE_DROP_TABLE, SQLITE_UPDATE, SQLITE_DELETE:
        // arg1 is the table name.
        table = arg1.map { String(cString: $0) }
    default:
        return SQLITE_OK
    }
    guard let table, simigoCarrierProtectedTables.contains(table) else {
        return SQLITE_OK
    }
    return SQLITE_DENY
}

/// Authoritative ES/IS persistence for SimiGo, backed by the system SQLite3.
///
/// Execution State is the continuation authority. Information Space is the
/// information side of the same system: source-derived content, computation
/// results, and settled reusable results, carried by this database so a later
/// execution period can verify and reuse them.
///
/// Carrier invariants (v8):
///   * content-addressed objects: `object_id = SHA256(bytes)`, written once,
///     verified on read;
///   * append-only identities (`is_index_entries`) and dependency revisions
///     (`is_dependency_entries`);
///   * source/version/digest, settlement validity, and dependency state;
///   * fail-closed migration: an unreadable database is never recreated.
///
/// External work files and model weights are still referenced by
/// `root_id + relative path`; the carrier stores settled information objects,
/// not a filesystem mirror. It stores and verifies; it does not interpret
/// semantics or decide continuation.
///
/// All schema creation and migration run inside explicit transactions; opening a
/// file that is not a valid database fails closed rather than silently
/// recreating it.
public final class ESISDatabase {

    public enum DatabaseError: Error, Equatable {
        case cannotOpen(String)
        case notADatabase(String)
        case sql(String)
        /// The registered locator has changed since its last settled digest.
        case staleExternalSource(rootID: String, relativePath: String)
        /// The source cannot be reached at this call. This is transient and
        /// never causes a dependency revision or settlement-validity transition.
        case sourceUnavailable(rootID: String, relativePath: String)
        /// POSIX read/open failures that mean the source cannot be reached now.
        /// The index-only reader maps these to the per-call sourceUnavailable result.
        case sourceReadUnavailable(path: String, code: Int32)
        /// Legacy internal spelling retained for compatibility with older readers.
        /// Current errno classification treats ENOENT/ENOTDIR as call-scoped
        /// sourceReadUnavailable, not as a persistent deletion or validity event.
        case sourceGone(path: String)
        /// A descriptor's bytes or read-stability metadata changed during a read.
        /// Callers that can safely replay the complete read may retry a bounded number of times.
        case sourceChangedWhileBeingRead(path: String)
        /// The source messages for a turn changed after a digest job captured them.
        /// The caller must discard that generated digest and requeue the current source.
        case staleTurnDigestSource(sessionID: String, turnIndex: Int)
        /// The locator for this root is currently unavailable: identity flags not adopted, device/inode changed,
        /// file system cannot provide a persistent inode, or no path locator at all.
        ///
        /// It is **single-point suspicion, not storage failure** — so the retrieval side can accordingly downgrade this root
        /// to "do not participate in this retrieval", while other roots proceed normally (R-17①); the write/scan side
        /// still propagates errors, fail-closed direction unchanged. SQLite-layer errors do not take this path —
        /// those are storage failures and must not be masked by downgrade.
        case rootLocatorUnusable(rootID: String, detail: String)
        case contractVersionMismatch(String)
        case migrationMismatch(String)
        case invalidExecutionLifecycle(String)
        /// SQLite API execution failure. Preserves primary and extended result
        /// codes (including BUSY/LOCKED, I/O, and extended constraint codes) so
        /// callers can classify without parsing localized message strings.
        case executionFailure(primary: Int32, extended: Int32, message: String)

        /// Payload-bearing spelling for logs. `localizedDescription` bridges this enum
        /// to `"DatabaseError error N"` and drops every associated value, so a
        /// post-mortem cannot tell which statement failed or with what result codes.
        /// That spelling is the only thing the turn's failure line carries.
        public var diagnostic: String {
            switch self {
            case .cannotOpen(let detail): "cannotOpen: \(detail)"
            case .notADatabase(let detail): "notADatabase: \(detail)"
            case .sql(let detail): "sql: \(detail)"
            case .staleExternalSource(let rootID, let path):
                "staleExternalSource: \(rootID)/\(path)"
            case .sourceUnavailable(let rootID, let path):
                "sourceUnavailable: \(rootID)/\(path)"
            case .sourceReadUnavailable(let path, let code):
                "sourceReadUnavailable: \(path) errno=\(code)"
            case .sourceGone(let path): "sourceGone: \(path)"
            case .sourceChangedWhileBeingRead(let path):
                "sourceChangedWhileBeingRead: \(path)"
            case .staleTurnDigestSource(let sessionID, let turnIndex):
                "staleTurnDigestSource: \(sessionID)#\(turnIndex)"
            case .rootLocatorUnusable(let rootID, let detail):
                "rootLocatorUnusable: \(rootID) \(detail)"
            case .contractVersionMismatch(let detail):
                "contractVersionMismatch: \(detail)"
            case .migrationMismatch(let detail): "migrationMismatch: \(detail)"
            case .invalidExecutionLifecycle(let detail):
                "invalidExecutionLifecycle: \(detail)"
            case .executionFailure(let primary, let extended, let message):
                "executionFailure(\(primary)/\(extended)): \(message)"
            }
        }
    }

    struct RootDirectoryIdentity: Equatable, Sendable {
        let device: Int64
        let inode: Int64
    }

    /// All first-party local Agent clients share one durable owner namespace.
    public static let ownerNamespace = "owner"

    private static let validExecutionLifecycles: Set<String> = ["active", "saved", "restored", "discarded"]

    private static func isValidExecutionLifecycle(_ value: String) -> Bool {
        validExecutionLifecycles.contains(value)
    }

    let handle: OpaquePointer
    private let url: URL
    private let readOnly: Bool
    private let closeLock = NSLock()
    private var handleIsClosed = false
    private var handleIsRetired = false
    /// `ensureRoomSchema` has already run on this connection. See that function's comments.
    private var roomSchemaReady = false

    /// One-shot hook that mutates the root file between the identity proof and the
    /// content verification, so the same-inode read path can be exercised.
    var beforeRootFileVerificationForTesting: (() -> Void)?
    /// Inject a carrier failure at the root-identity content-proof boundary.
    var beforeRootIdentityProofForTesting: (() throws -> Void)?
    /// Inject a carrier failure while validating a cached demand result.
    var beforeDemandCacheObjectReadForTesting: ((String) throws -> Void)?
    /// Replace the path after enumeration but before removal reconciliation.
    var afterRootEnumerationForTesting: (() -> Void)?
    /// Replace the root after all scan reads but immediately before transaction commit.
    var beforeRootScanCommitForTesting: (() -> Void)?
    // Deterministic barrier for the room-rebuild read/replace concurrency test.
    var beforeRoomRebuildWriteForTesting: (() -> Void)?
    /// Pause after a retry batch has been fetched but before one row is processed.
    var beforeSpaceAssignmentRetryAttemptForTesting: ((String, Int) -> Void)?
    /// Interleave correction after assignment fails but before retry intent is recorded.
    var beforeSpaceAssignmentFailureRecordForTesting: ((String, Int) -> Void)?
    /// Fail the next assignment INSERT while applying its first parameter binding.
    var beforeSpaceAssignmentInsertBindingsForTesting: (() -> Void)?
    /// Deterministic failure injection for room-axis error propagation tests.
    var beforeSpaceAxisLookupForTesting: ((String) throws -> Void)?
    var beforeMergeSpaceAbsorbedCountForTesting: (() throws -> Void)?
    /// One-shot barrier that parks a read between validity check and answer, so the
    /// answered-demand race can be exercised.
    var beforeAnsweredDemandTransactionForTesting: (() -> Void)?
    /// Simulate a same-inode/different-device root replacement without mounting a test volume.
    var rootDirectoryIdentityProbeForTesting: ((String) throws -> RootDirectoryIdentity)?
    /// Cancels the current task at the next InformationLoop SQLite row boundary.
    var beforeInformationScanRowForTesting: (() -> Void)?
    /// Install a deterministic SQLite authorizer failure immediately before rollback.
    var beforeRollbackForTesting: ((OpaquePointer) -> Void)?

    /// NOFOLLOW must judge the leaf, not the symlink aliases macOS uses for
    /// /var and /tmp, so resolve the parent only and keep the original leaf.
    private static func canonicalLeafPath(for url: URL) -> String {
        let parent = url.deletingLastPathComponent()
        guard let resolved = parent.path.withCString({ Darwin.realpath($0, nil) }) else {
            return url.path
        }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent(url.lastPathComponent).path
    }

    /// How often `integrity_check` runs over the whole database when opening an existing store.
    ///
    /// `integrity_check` must walk every page of the store. A 700 MB live database
    /// takes 1.9 s per check; with per-request connection opening, each conversation round
    /// incurs `db=1719ms` (`[PERF] prepare` reading). Default remains `.everyOpen`: contract tests
    /// pin "lock contention at open must be visible" on this behavior. Production processes explicitly select
    /// `.memoized` — the same full check runs at most once per TTL per store path; other
    /// opens still perform a page-1 probe (`sqlite_master`), so non-database files still fail immediately.
    public enum OpenIntegrityPolicy: Sendable, Equatable {
        case everyOpen
        case memoized(ttl: TimeInterval)
    }

    private final class OpenIntegrityMemo: @unchecked Sendable {
        private let lock = NSLock()
        private var verifiedAt: [String: Date] = [:]

        func isFresh(_ path: String, ttl: TimeInterval, now: Date = Date()) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard let at = verifiedAt[path] else { return false }
            return now.timeIntervalSince(at) < ttl
        }

        func record(_ path: String, now: Date = Date()) {
            lock.lock()
            defer { lock.unlock() }
            verifiedAt[path] = now
        }
    }

    private static let openIntegrityMemo = OpenIntegrityMemo()
    /// Set once at product process start; the default preserves the per-open full check contract tests rely on.
    public static var openIntegrityPolicy: OpenIntegrityPolicy = .everyOpen

    /// Open (and optionally create) the database at `url`, applying PRAGMAs.
    ///
    /// `busyTimeoutMS` exists only for testing: contract tests need to produce genuine SQLITE_BUSY (lock held by
    /// another connection); a default of 5000 would make each test case wait five seconds for nothing. The production path always uses the default.
    public init(
        url: URL, createIfNeeded: Bool = true, readOnly: Bool = false,
        busyTimeoutMS: Int32 = 5000
    ) throws {
        self.url = url
        self.readOnly = readOnly
        guard !(readOnly && createIfNeeded) else {
            throw DatabaseError.cannotOpen("read-only open cannot create a database")
        }
        // First-run ordering: ensure the parent directory exists before opening.
        // sqlite3_open does NOT create intermediate directories.
        if createIfNeeded {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        // NOFOLLOW judges the database leaf, not macOS aliases such as /var and
        // /tmp. Resolve the parent only and keep the original leaf name.
        let accessFlag = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        var flags: Int32 = accessFlag | SQLITE_OPEN_NOFOLLOW
        if createIfNeeded { flags |= SQLITE_OPEN_CREATE }
        let leafPath = Self.canonicalLeafPath(for: url)
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(leafPath, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let db { sqlite3_close_v2(db) }
            throw DatabaseError.cannotOpen(msg)
        }
        self.handle = db
        // Install the busy handler before the first contended statement:
        // opening a WAL database whose last connection just closed triggers
        // recovery, and a concurrent opener contends on that recovery.
        try rawExec( "PRAGMA busy_timeout = \(busyTimeoutMS);")
        // Fail closed if an existing file is not a usable database. integrity_check
        // is read-only and preserves execution failures separately from corruption.
        // Under `.memoized` a recent full verdict is reused (see OpenIntegrityPolicy);
        // the cheap page-1 probe still runs so a non-database never opens.
        if Self.shouldRunFullIntegrityCheck(atPath: leafPath) {
            switch Self.integrityOutcome(handle) {
            case .ok:
                break
            case .corrupted(let detail):
                throw DatabaseError.notADatabase(
                    "integrity_check failed for \(url.lastPathComponent): \(detail)")
            case .executionError(let primary, let extended, let message):
                throw DatabaseError.executionFailure(
                    primary: primary, extended: extended, message: message)
            }
            Self.openIntegrityMemo.record(leafPath)
        } else {
            try Self.probeSchemaReadable(handle, url: url)
        }
        if readOnly {
            // Diagnostics must not switch journal mode or write the store.
            try rawExec( "PRAGMA foreign_keys = ON;")
            try rawExec( "PRAGMA query_only = ON;")
        } else {
            try Self.applyPragmas(handle)
        }
        Self.installCarrierAuthorizer(handle)
    }

    /// Explicit close and deinitialization share one serialized, one-shot close.
    /// Keep the handle retryable if SQLite reports that closing did not succeed.
    private func closeHandleIfNeeded() {
        closeLock.lock()
        defer { closeLock.unlock() }
        guard !handleIsClosed else { return }
        if sqlite3_close_v2(handle) == SQLITE_OK {
            handleIsClosed = true
        }
    }

    private func ensureHandleOpen() throws {
        closeLock.lock()
        let unavailable = handleIsClosed || handleIsRetired
        closeLock.unlock()
        guard !unavailable else {
            throw DatabaseError.sql("database connection is closed")
        }
    }

    /// A failed rollback makes the transaction state unknowable to callers.
    /// Mark the connection unusable before attempting close; deinit can retry
    /// sqlite3_close_v2 if SQLite still has outstanding statements.
    private func retireHandleAfterRollbackFailure() {
        closeLock.lock()
        defer { closeLock.unlock() }
        handleIsRetired = true
        guard !handleIsClosed else { return }
        if sqlite3_close_v2(handle) == SQLITE_OK {
            handleIsClosed = true
        }
    }

    public func close() { closeHandleIfNeeded() }
    deinit { closeHandleIfNeeded() }

    public static func probeWritable(
        at url: URL, busyTimeoutMS: Int32 = 250
    ) -> (ok: Bool, detail: String) {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
        let openResult = sqlite3_open_v2(canonicalLeafPath(for: url), &db, flags, nil)
        guard openResult == SQLITE_OK, let db else {
            let detail = db.map { String(cString: sqlite3_errmsg($0)) }
                ?? "SQLite open failed with code \(openResult)"
            if let db { sqlite3_close_v2(db) }
            return (false, "write probe open failed: \(detail)")
        }
        defer { sqlite3_close_v2(db) }

        if sqlite3_db_readonly(db, "main") != 0 {
            return (false, "database is read-only")
        }
        _ = sqlite3_busy_timeout(db, busyTimeoutMS)
        do {
            try rawExec(db, "BEGIN IMMEDIATE;")
            try rawExec(db, "ROLLBACK;")
            return (true, "write lock acquired and rolled back")
        } catch {
            return (false, "write lock probe failed: \(error)")
        }
    }

    private static func applyPragmas(_ db: OpaquePointer) throws {
        for sql in [
            "PRAGMA foreign_keys = ON;",
            "PRAGMA journal_mode = WAL;",
            "PRAGMA synchronous = FULL;"
        ] { try rawExec(db, sql) }
    }

    private static func installCarrierAuthorizer(_ db: OpaquePointer) {
        // Failure here is not fatal: the SQL triggers remain the primary guard.
        _ = sqlite3_set_authorizer(db, simigoCarrierAuthorizer, nil)
    }

    static func rawExec(_ db: OpaquePointer, _ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            let m = err.map { String(cString: $0) } ?? "code \(rc)"
            sqlite3_free(err)
            throw sqliteFailure(db, resultCode: rc, message: m)
        }
    }

    static func sqliteFailure(
        _ db: OpaquePointer, resultCode: Int32? = nil, message: String? = nil
    ) -> DatabaseError {
        let reportedExtended = sqlite3_extended_errcode(db)
        let reportedCode = resultCode ?? reportedExtended
        let primary = reportedCode & 0xff
        let extended = reportedExtended == SQLITE_OK ? reportedCode : reportedExtended
        let detail = message ?? String(cString: sqlite3_errmsg(db))
        return .executionFailure(primary: primary, extended: extended, message: detail)
    }

    private enum IntegrityOutcome {
        case ok
        /// Diagnostic rows: the file is not a database, or integrity_check
        /// reported problems — the corruption path.
        case corrupted(String)
        /// The statement could not execute (e.g. SQLITE_BUSY /
        /// SQLITE_LOCKED). An execution condition, never a corruption
        /// verdict; the SQLite result codes travel with it.
        case executionError(primary: Int32, extended: Int32, message: String)
    }

    private static func shouldRunFullIntegrityCheck(atPath path: String) -> Bool {
        switch openIntegrityPolicy {
        case .everyOpen:
            return true
        case .memoized(let ttl):
            return !openIntegrityMemo.isFresh(path, ttl: ttl)
        }
    }

    /// Page-1 probe: a file that is not a database fails here, without waiting for a business statement
    /// to hit it. The cost is one schema read, not a whole-database traversal.
    private static func probeSchemaReadable(_ db: OpaquePointer, url: URL) throws {
        var stmt: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(db, "SELECT count(*) FROM sqlite_master;", -1, &stmt, nil)
        guard prepareRC == SQLITE_OK else {
            let primary = sqlite3_errcode(db)
            let message = String(cString: sqlite3_errmsg(db))
            if primary == SQLITE_NOTADB || primary == SQLITE_CORRUPT {
                throw DatabaseError.notADatabase(
                    "not a readable database for \(url.lastPathComponent): \(message)")
            }
            throw DatabaseError.executionFailure(
                primary: primary, extended: sqlite3_extended_errcode(db), message: message)
        }
        defer { sqlite3_finalize(stmt) }
        let stepRC = sqlite3_step(stmt)
        guard stepRC == SQLITE_ROW || stepRC == SQLITE_DONE else {
            let primary = sqlite3_errcode(db)
            let message = String(cString: sqlite3_errmsg(db))
            if primary == SQLITE_NOTADB || primary == SQLITE_CORRUPT {
                throw DatabaseError.notADatabase(
                    "not a readable database for \(url.lastPathComponent): \(message)")
            }
            throw DatabaseError.executionFailure(
                primary: primary, extended: sqlite3_extended_errcode(db), message: message)
        }
    }

    private static func integrityOutcome(_ db: OpaquePointer) -> IntegrityOutcome {
        var stmt: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(db, "PRAGMA integrity_check;", -1, &stmt, nil)
        guard prepareRC == SQLITE_OK else {
            let primary = sqlite3_errcode(db)
            let message = String(cString: sqlite3_errmsg(db))
            if primary == SQLITE_NOTADB {
                return .corrupted(message)
            }
            return .executionError(
                primary: primary, extended: sqlite3_extended_errcode(db), message: message)
        }
        defer { sqlite3_finalize(stmt) }
        var messages: [String] = []
        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_ROW {
                messages.append(
                    sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "")
                continue
            }
            if stepRC == SQLITE_DONE { break }

            let primary = sqlite3_errcode(db)
            let message = String(cString: sqlite3_errmsg(db))
            if primary == SQLITE_NOTADB {
                return .corrupted(message)
            }
            return .executionError(
                primary: primary, extended: sqlite3_extended_errcode(db), message: message)
        }
        guard !messages.isEmpty else {
            return .corrupted("integrity_check returned no rows")
        }
        return messages == ["ok"] ? .ok : .corrupted(messages.joined(separator: "\n"))
    }

    /// Corruption is a negative integrity verdict; an SQLite execution failure
    /// is not. Preserve the latter's result codes through this throwing API so
    /// callers never mistake BUSY/LOCKED/I/O conditions for damaged storage.
    public func integrityCheck() throws -> Bool {
        try ensureHandleOpen()
        switch Self.integrityOutcome(handle) {
        case .ok:
            return true
        case .corrupted(_):
            return false
        case .executionError(let primary, let extended, let message):
            throw DatabaseError.executionFailure(
                primary: primary, extended: extended, message: message)
        }
    }

    // MARK: - Migrations

    /// Highest applied schema version, or 0 if none.
    public func schemaVersion() throws -> Int {
        // Only a missing migration table identifies a fresh database. A prepare
        // or step error on an existing schema must never downgrade it to v0.
        do {
            let table = try prepare("""
            SELECT 1 FROM sqlite_master
            WHERE type='table' AND name='schema_migrations' LIMIT 1;
            """)
            defer { sqlite3_finalize(table) }
            guard try stepRowOrDone(table) else { return 0 }
        }

        let stmt = try prepare("SELECT MAX(version) FROM schema_migrations;")
        defer { sqlite3_finalize(stmt) }
        guard try stepRowOrDone(stmt) else {
            throw DatabaseError.sql("schemaVersion: MAX(version) returned no row")
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private static let v1 = """
    CREATE TABLE schema_migrations(version INTEGER PRIMARY KEY, applied_at TEXT NOT NULL, checksum TEXT);
    CREATE TABLE roots(root_id TEXT PRIMARY KEY, category TEXT NOT NULL, display_name TEXT,
                       locator_type TEXT, status TEXT NOT NULL DEFAULT 'present',
                       created_at TEXT, last_scanned_at TEXT);
    CREATE TABLE external_files(file_id INTEGER PRIMARY KEY AUTOINCREMENT,
                       root_id TEXT NOT NULL REFERENCES roots(root_id) ON DELETE CASCADE,
                       relative_path TEXT NOT NULL, kind TEXT, size INTEGER, modified_at TEXT,
                       content_digest TEXT, indexed_at TEXT, last_seen_at TEXT, status TEXT,
                       UNIQUE(root_id, relative_path));
    CREATE TABLE agent_sessions(session_id TEXT PRIMARY KEY, adapter_id TEXT,
                       source_root_id TEXT REFERENCES roots(root_id), parent_session_id TEXT,
                       source_cursor TEXT, metadata_digest TEXT, sync_status TEXT, created_at TEXT);
    CREATE TABLE execution_states(state_id TEXT PRIMARY KEY, parent_id TEXT, model_identity TEXT,
                       position INTEGER, continuation_id TEXT, anchor TEXT, lifecycle TEXT, created_at TEXT);
    CREATE TABLE settlements(settlement_id TEXT PRIMARY KEY, state_id TEXT REFERENCES execution_states(state_id),
                       schema_version TEXT, payload BLOB, payload_digest TEXT, signature TEXT,
                       contract_version TEXT, settled_at TEXT, validation_status TEXT);
    CREATE TABLE settlement_bindings(binding_id INTEGER PRIMARY KEY AUTOINCREMENT,
                       settlement_id TEXT REFERENCES settlements(settlement_id) ON DELETE CASCADE,
                       name TEXT, value_digest TEXT, source_root_id TEXT, source_file_id INTEGER);
    CREATE TABLE dependency_edges(edge_id INTEGER PRIMARY KEY AUTOINCREMENT,
                       from_settlement TEXT, to_settlement TEXT, kind TEXT);
    CREATE TABLE migration_receipts(receipt_id INTEGER PRIMARY KEY AUTOINCREMENT,
                       source_kind TEXT, source_digest TEXT, result TEXT,
                       rows_imported INTEGER, completed_at TEXT);
    CREATE TABLE install_receipts(receipt_id INTEGER PRIMARY KEY AUTOINCREMENT,
                       step_id TEXT, recipe_id TEXT, revision TEXT, output_digest TEXT,
                       status TEXT, started_at TEXT, finished_at TEXT, error_class TEXT);
    CREATE TABLE bootstrap_runs(run_id INTEGER PRIMARY KEY AUTOINCREMENT,
                       step_id TEXT, status TEXT, fingerprint TEXT, detail TEXT, at TEXT);
    """

    /// v2 is purely additive: it lets the live execution graph (ES) round-trip
    /// through SQLite as the authoritative read/write store, without touching the
    /// settlement (IS) tables owned by the native gate. checkpoint state_id carries
    /// no FK so reconciling states can never cascade into settlements.
    private static let v2 = """
    ALTER TABLE execution_states ADD COLUMN next_input TEXT;
    ALTER TABLE execution_states ADD COLUMN prefix_json TEXT;
    ALTER TABLE execution_states ADD COLUMN checkpoint_ids_json TEXT;
    CREATE TABLE checkpoints(checkpoint_id TEXT PRIMARY KEY, state_id TEXT, model_identity TEXT,
                       position INTEGER, continuation_id TEXT, next_input TEXT, anchor TEXT,
                       prefix_json TEXT, created_at TEXT, checksum TEXT);
    """

    /// v3 is purely additive: it gives each settlement a per-row validity flag so
    /// the Information Space can express LOCAL dynamic invalidation. When an
    /// external work file (or its transitive dependency closure) changes, only the
    /// affected settlements flip to 'invalid'; unrelated valid results are kept.
    /// It never rewrites a settlement payload and stores no external file bytes —
    /// validity is metadata only, distinct from the native gate's validation_status.
    private static let v3 = """
    ALTER TABLE settlements ADD COLUMN validity TEXT NOT NULL DEFAULT 'valid';
    ALTER TABLE settlements ADD COLUMN invalidated_at TEXT;
    CREATE INDEX idx_settlements_validity ON settlements(validity);
    """

    /// v8 is the Information-Space physical carrier adopted from the Lab
    /// database-carrier replication design. It adds the content-addressed object
    /// store, append-only identity index, and dependency revision ledger, then
    /// links each existing IS table to an object instead of keeping inline bytes.
    /// The legacy inline columns stay (NOT NULL) but become empty for addressed
    /// rows, so old readers fail closed rather than silently reading stale
    /// copies.
    private static let v8Tables = """
    CREATE TABLE IF NOT EXISTS is_objects(
        object_id TEXT PRIMARY KEY,
        byte_size INTEGER NOT NULL,
        content BLOB NOT NULL,
        created_order INTEGER NOT NULL UNIQUE,
        created_at TEXT NOT NULL,
        CHECK(length(object_id)=64),
        CHECK(object_id=lower(object_id)),
        CHECK(byte_size>=0),
        CHECK(byte_size=length(content)),
        CHECK(created_order>0)
    );
    CREATE TABLE IF NOT EXISTS is_index_entries(
        append_order INTEGER PRIMARY KEY AUTOINCREMENT,
        srs_identity TEXT NOT NULL,
        record_object TEXT NOT NULL REFERENCES is_objects(object_id),
        recorded_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS is_dependency_entries(
        append_order INTEGER PRIMARY KEY AUTOINCREMENT,
        dependency_id TEXT NOT NULL,
        content_address TEXT NOT NULL REFERENCES is_objects(object_id),
        revision INTEGER NOT NULL CHECK(revision>0),
        reason TEXT NOT NULL,
        recorded_at TEXT NOT NULL
    );
    CREATE TRIGGER IF NOT EXISTS is_objects_append_only_update
        BEFORE UPDATE ON is_objects BEGIN
            SELECT RAISE(ABORT, 'is_objects is write-once');
        END;
    CREATE TRIGGER IF NOT EXISTS is_objects_append_only_delete
        BEFORE DELETE ON is_objects BEGIN
            SELECT RAISE(ABORT, 'is_objects is write-once');
        END;
    CREATE TRIGGER IF NOT EXISTS is_index_entries_append_only_update
        BEFORE UPDATE ON is_index_entries BEGIN
            SELECT RAISE(ABORT, 'is_index_entries is append-only');
        END;
    CREATE TRIGGER IF NOT EXISTS is_index_entries_append_only_delete
        BEFORE DELETE ON is_index_entries BEGIN
            SELECT RAISE(ABORT, 'is_index_entries is append-only');
        END;
    CREATE TRIGGER IF NOT EXISTS is_dependency_entries_append_only_update
        BEFORE UPDATE ON is_dependency_entries BEGIN
            SELECT RAISE(ABORT, 'is_dependency_entries is append-only');
        END;
    CREATE TRIGGER IF NOT EXISTS is_dependency_entries_append_only_delete
        BEFORE DELETE ON is_dependency_entries BEGIN
            SELECT RAISE(ABORT, 'is_dependency_entries is append-only');
        END;
    """

    /// Columns that attach existing IS rows to objects. Guarded individually so
    /// re-running v8 after a partial repair never tries to add them twice.
    private static let v8Columns: [(table: String, column: String, sql: String)] = [
        ("file_contents", "object_id",
         "ALTER TABLE file_contents ADD COLUMN object_id TEXT REFERENCES is_objects(object_id);"),
        ("chat_messages", "content_object_id",
         "ALTER TABLE chat_messages ADD COLUMN content_object_id TEXT REFERENCES is_objects(object_id);"),
        ("retrieval_settlements", "result_object_id",
         "ALTER TABLE retrieval_settlements ADD COLUMN result_object_id TEXT REFERENCES is_objects(object_id);"),
        ("settlements", "payload_object_id",
         "ALTER TABLE settlements ADD COLUMN payload_object_id TEXT REFERENCES is_objects(object_id);"),
    ]

    private static let v8Indexes = """
    CREATE INDEX IF NOT EXISTS idx_is_objects_created ON is_objects(created_order);
    CREATE INDEX IF NOT EXISTS idx_is_index_identity ON is_index_entries(srs_identity, append_order);
    CREATE INDEX IF NOT EXISTS idx_is_dependency_current
        ON is_dependency_entries(dependency_id, append_order);
    CREATE INDEX IF NOT EXISTS idx_file_contents_object ON file_contents(object_id);
    CREATE INDEX IF NOT EXISTS idx_chat_messages_object ON chat_messages(content_object_id);
    CREATE INDEX IF NOT EXISTS idx_retrieval_settlements_object ON retrieval_settlements(result_object_id);
    CREATE INDEX IF NOT EXISTS idx_settlements_object ON settlements(payload_object_id);
    """

    /// Rebuildable search projection. The objects remain authoritative in
    /// \`is_objects\`; only payloads referenced by settlements, summaries, or
    /// retrieval settlements are included in trigram postings.
    private static let settledObjectFTSSchemaV43 = """
    DROP TRIGGER IF EXISTS is_objects_fts_ai;
    DROP TRIGGER IF EXISTS is_fts_settlements_ai;
    DROP TRIGGER IF EXISTS is_fts_settlements_au;
    DROP TRIGGER IF EXISTS is_fts_summaries_ai;
    DROP TRIGGER IF EXISTS is_fts_retrieval_ai;
    DROP TRIGGER IF EXISTS is_fts_retrieval_au;
    DROP TABLE IF EXISTS is_objects_fts;
    DROP TABLE IF EXISTS is_search_indexed;
    CREATE VIRTUAL TABLE is_objects_fts USING fts5(
        content,
        content='is_objects',
        content_rowid='rowid',
        tokenize='trigram'
    );
    CREATE TABLE is_search_indexed(
        object_rowid INTEGER PRIMARY KEY,
        object_id TEXT NOT NULL
    );
    INSERT INTO is_objects_fts(rowid, content)
    SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
    WHERE o.object_id IN (
        SELECT payload_object_id FROM settlements
         WHERE payload_object_id IS NOT NULL
        UNION SELECT summary_object_id FROM settlement_summaries
        UNION SELECT result_object_id FROM retrieval_settlements
         WHERE result_object_id IS NOT NULL
    );
    INSERT INTO is_search_indexed(object_rowid, object_id)
    SELECT rowid, object_id FROM is_objects
    WHERE object_id IN (
        SELECT payload_object_id FROM settlements
         WHERE payload_object_id IS NOT NULL
        UNION SELECT summary_object_id FROM settlement_summaries
        UNION SELECT result_object_id FROM retrieval_settlements
         WHERE result_object_id IS NOT NULL
    );
    CREATE TRIGGER IF NOT EXISTS is_fts_settlements_ai
    AFTER INSERT ON settlements BEGIN
        INSERT INTO is_objects_fts(rowid, content)
        SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
         WHERE o.object_id = new.payload_object_id
           AND NOT EXISTS (SELECT 1 FROM is_search_indexed s WHERE s.object_rowid = o.rowid);
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.payload_object_id;
    END;
    CREATE TRIGGER IF NOT EXISTS is_fts_settlements_au
    AFTER UPDATE OF payload_object_id ON settlements BEGIN
        INSERT INTO is_objects_fts(rowid, content)
        SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
         WHERE o.object_id = new.payload_object_id
           AND NOT EXISTS (SELECT 1 FROM is_search_indexed s WHERE s.object_rowid = o.rowid);
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.payload_object_id;
    END;
    CREATE TRIGGER IF NOT EXISTS is_fts_summaries_ai
    AFTER INSERT ON settlement_summaries BEGIN
        INSERT INTO is_objects_fts(rowid, content)
        SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
         WHERE o.object_id = new.summary_object_id
           AND NOT EXISTS (SELECT 1 FROM is_search_indexed s WHERE s.object_rowid = o.rowid);
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.summary_object_id;
    END;
    CREATE TRIGGER IF NOT EXISTS is_fts_retrieval_ai
    AFTER INSERT ON retrieval_settlements BEGIN
        INSERT INTO is_objects_fts(rowid, content)
        SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
         WHERE o.object_id = new.result_object_id
           AND NOT EXISTS (SELECT 1 FROM is_search_indexed s WHERE s.object_rowid = o.rowid);
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.result_object_id;
    END;
    CREATE TRIGGER IF NOT EXISTS is_fts_retrieval_au
    AFTER UPDATE OF result_object_id ON retrieval_settlements BEGIN
        INSERT INTO is_objects_fts(rowid, content)
        SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
         WHERE o.object_id = new.result_object_id
           AND NOT EXISTS (SELECT 1 FROM is_search_indexed s WHERE s.object_rowid = o.rowid);
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.result_object_id;
    END;
    """;

    /// Project judgments are included in the search projection.
    ///
    /// Judgments (brief / contract / status / window …) are also information; once written into project_notes,
    /// they must be findable via is_search. Only the projection is registered here;
    /// the objects and judgments themselves are not rewritten. Existing entries are backfilled once;
    /// new entries are automatically registered by triggers — registration must not depend on callers remembering to do it.
    private static let projectNoteSearchProjectionV59 = """
    INSERT INTO is_objects_fts(rowid, content)
    SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
    JOIN project_notes p ON p.object_id = o.object_id
    WHERE NOT EXISTS (
        SELECT 1 FROM is_search_indexed s WHERE s.object_rowid = o.rowid);
    INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
    SELECT o.rowid, o.object_id FROM is_objects o
    JOIN project_notes p ON p.object_id = o.object_id;
    CREATE TRIGGER IF NOT EXISTS is_fts_notes_ai
    AFTER INSERT ON project_notes BEGIN
        INSERT INTO is_objects_fts(rowid, content)
        SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
         WHERE o.object_id = new.object_id
           AND NOT EXISTS (SELECT 1 FROM is_search_indexed s WHERE s.object_rowid = o.rowid);
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.object_id;
    END;
    """

    /// Bounded external-content source: FTS5 rebuild can only see rows registered
    /// in is_search_indexed. The view makes the projection boundary structural.
    /// Retrieval settlements are search-result echoes and never register here.
    private static let settledObjectFTSSchema = """
    DROP TRIGGER IF EXISTS is_objects_fts_ai;
    DROP TRIGGER IF EXISTS is_fts_search_indexed_ai;
    DROP TRIGGER IF EXISTS is_fts_settlements_ai;
    DROP TRIGGER IF EXISTS is_fts_settlements_au;
    DROP TRIGGER IF EXISTS is_fts_summaries_ai;
    DROP TRIGGER IF EXISTS is_fts_summaries_au;
    DROP TRIGGER IF EXISTS is_fts_retrieval_ai;
    DROP TRIGGER IF EXISTS is_fts_retrieval_au;
    DROP TABLE IF EXISTS is_objects_fts;
    DROP VIEW IF EXISTS is_searchable_objects;
    DROP TABLE IF EXISTS is_search_indexed;

    CREATE TABLE is_search_indexed(
        object_rowid INTEGER PRIMARY KEY,
        object_id TEXT NOT NULL
    );
    INSERT INTO is_search_indexed(object_rowid, object_id)
    SELECT o.rowid, o.object_id FROM is_objects o
    WHERE o.object_id IN (
        SELECT payload_object_id FROM settlements
         WHERE payload_object_id IS NOT NULL
           AND ifnull(validation_status,'') <> 'IS_RETRIEVAL'
        UNION SELECT summary_object_id FROM settlement_summaries
    );

    CREATE VIEW is_searchable_objects AS
    SELECT o.rowid AS object_rowid, CAST(o.content AS TEXT) AS content
    FROM is_search_indexed s
    JOIN is_objects o ON o.rowid = s.object_rowid;

    CREATE VIRTUAL TABLE is_objects_fts USING fts5(
        content,
        content='is_searchable_objects',
        content_rowid='object_rowid',
        tokenize='trigram'
    );
    INSERT INTO is_objects_fts(rowid, content)
    SELECT object_rowid, content FROM is_searchable_objects;

    -- Registering an object is the single event that adds FTS postings.
    -- The map row is present before FTS writes, so the external-content view
    -- can serve it immediately and later rebuilds observe the same projection.
    CREATE TRIGGER IF NOT EXISTS is_fts_search_indexed_ai
    AFTER INSERT ON is_search_indexed BEGIN
        INSERT INTO is_objects_fts(rowid, content)
        SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
         WHERE o.rowid = new.object_rowid;
    END;

    CREATE TRIGGER IF NOT EXISTS is_fts_settlements_ai
    AFTER INSERT ON settlements BEGIN
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.payload_object_id
           AND ifnull(new.validation_status,'') <> 'IS_RETRIEVAL';
    END;
    CREATE TRIGGER IF NOT EXISTS is_fts_settlements_au
    AFTER UPDATE OF payload_object_id ON settlements BEGIN
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.payload_object_id
           AND ifnull(new.validation_status,'') <> 'IS_RETRIEVAL';
    END;
    CREATE TRIGGER IF NOT EXISTS is_fts_summaries_ai
    AFTER INSERT ON settlement_summaries BEGIN
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.summary_object_id;
    END;
    CREATE TRIGGER IF NOT EXISTS is_fts_summaries_au
    AFTER UPDATE OF summary_object_id ON settlement_summaries BEGIN
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.summary_object_id;
    END;

    """;

    /// v9 is the Execution/Information loop itself: an Execution State defines a
    /// demand, the Information Space settles what that demand resolves to, and an
    /// advancement records the child ES that consumed it. The tables are additive;
    /// `retrieval_settlements` gains only the two columns the bridge needs (whether
    /// chat was part of the input, and the bridged settlement id).
    private static let v9 = """
    CREATE TABLE IF NOT EXISTS information_demands(
        demand_id TEXT PRIMARY KEY,
        state_id TEXT,
        session_id TEXT,
        continuation_point TEXT NOT NULL,
        query TEXT NOT NULL,
        required_item_ids_json TEXT NOT NULL,
        pending_obligations_json TEXT NOT NULL,
        continuation_conditions_json TEXT NOT NULL,
        input_digest TEXT NOT NULL,
        retrieval_demand_id TEXT,
        retrieval_settlement_id TEXT,
        state TEXT NOT NULL,
        created_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS information_advancements(
        advancement_id TEXT PRIMARY KEY,
        demand_id TEXT NOT NULL,
        state_id TEXT NOT NULL,
        settlement_id TEXT NOT NULL,
        retrieval_settlement_id TEXT,
        actions_json TEXT NOT NULL,
        result_json TEXT NOT NULL,
        advanced_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS information_items(
        item_id TEXT PRIMARY KEY,
        kind TEXT NOT NULL,
        locator TEXT NOT NULL,
        source_version TEXT NOT NULL,
        source_payload_sha256 TEXT NOT NULL,
        state TEXT NOT NULL,
        updated_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS chat_execution_links(
        session_id TEXT PRIMARY KEY,
        current_state_id TEXT NOT NULL,
        model_identity TEXT NOT NULL,
        updated_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_information_demands_state
        ON information_demands(state_id, created_at);
    CREATE INDEX IF NOT EXISTS idx_information_advancements_demand
        ON information_advancements(demand_id);
    CREATE INDEX IF NOT EXISTS idx_information_items_kind
        ON information_items(kind, state);
    """

    private static let v9Columns: [(table: String, column: String, sql: String)] = [
        ("retrieval_settlements", "include_chat",
         "ALTER TABLE retrieval_settlements ADD COLUMN include_chat INTEGER NOT NULL DEFAULT 0;"),
        ("retrieval_settlements", "bridged_settlement_id",
         "ALTER TABLE retrieval_settlements ADD COLUMN bridged_settlement_id TEXT;"),
    ]

    /// v10 is the post-settlement distillation: every model-produced settlement
    /// gains a bounded, deterministic summary stored as a content-addressed
    /// object, so a later demand can cite a settled conclusion as information
    /// instead of re-reading the files and turns it was derived from. The row is
    /// keyed by settlement and keeps the source payload digest it distilled, so
    /// a summary can never be read as belonging to a different settlement.
    private static let v10 = """
    CREATE TABLE IF NOT EXISTS settlement_summaries(
        settlement_id TEXT PRIMARY KEY,
        session_id TEXT,
        query TEXT NOT NULL,
        summary TEXT NOT NULL,
        summary_sha256 TEXT NOT NULL,
        summary_object_id TEXT NOT NULL,
        source_payload_digest TEXT NOT NULL,
        created_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_settlement_summaries_created
        ON settlement_summaries(created_at, settlement_id);
    """

    /// v11 is STAGE B: a settled result may declare that it can be consumed
    /// verbatim by a later execution state, and every consumption is recorded as
    /// its own row linked to the source it consumed. A settlement without a
    /// declaration is not consumable; a consumption never records KV bindings and
    /// carries `model_calls` as data, not as log text. Derived settlements are
    /// `DERIVED_CONSUMPTION` rows: chainable as a continuation anchor, never
    /// counted as model output.
    private static let v11 = """
    CREATE TABLE IF NOT EXISTS settlement_reuse_contracts(
        settlement_id TEXT PRIMARY KEY,
        contract_id TEXT NOT NULL,
        demand_class TEXT NOT NULL,
        contract_version TEXT NOT NULL,
        query TEXT NOT NULL,
        root_ids_json TEXT NOT NULL,
        canonical_text TEXT NOT NULL,
        canonical_digest TEXT NOT NULL,
        required_identity_json TEXT NOT NULL,
        extract_field TEXT NOT NULL,
        declared_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS settlement_consumptions(
        consumption_id TEXT PRIMARY KEY,
        source_settlement_id TEXT NOT NULL,
        consumer_state_id TEXT NOT NULL,
        consumer_settlement_id TEXT NOT NULL,
        demand_id TEXT NOT NULL,
        contract_id TEXT NOT NULL,
        demand_class TEXT NOT NULL,
        contract_version TEXT NOT NULL,
        canonical_digest TEXT NOT NULL,
        basis_json TEXT NOT NULL,
        model_calls INTEGER NOT NULL CHECK(model_calls=0),
        created_at TEXT NOT NULL,
        UNIQUE(source_settlement_id, consumer_state_id, demand_id)
    );
    CREATE INDEX IF NOT EXISTS idx_settlement_consumptions_source
        ON settlement_consumptions(source_settlement_id);
    CREATE INDEX IF NOT EXISTS idx_settlement_consumptions_consumer
        ON settlement_consumptions(consumer_settlement_id);
    """

    private static let v11SummaryColumns: [(table: String, column: String, sql: String)] = [
        ("settlement_summaries", "derivation_type",
         "ALTER TABLE settlement_summaries ADD COLUMN derivation_type TEXT;"),
        ("settlement_summaries", "provenance_settlement_id",
         "ALTER TABLE settlement_summaries ADD COLUMN provenance_settlement_id TEXT;"),
    ]

    /// v12 is STAGE C's settlement reference to its as-of snapshot: a settlement
    /// may point at the immutable `final` snapshot object written in the same
    /// commit. The column is nullable and never backfilled — NULL means the row
    /// predates snapshot capture and carries no such evidence, which must not be
    /// fabricated. Declared snapshots that never reached P2 stay as orphans by
    /// design: v1 has no TTL and no GC, and a zero reference count is not
    /// deletion authorization.
    private static let v12Columns: [(table: String, column: String, sql: String)] = [
        ("settlements", "input_snapshot_object_id",
         "ALTER TABLE settlements ADD COLUMN input_snapshot_object_id TEXT REFERENCES is_objects(object_id);"),
    ]

    private static let v12Indexes = """
    CREATE INDEX IF NOT EXISTS idx_settlements_input_snapshot
        ON settlements(input_snapshot_object_id);
    """

    /// v13: the managed-continuation idempotency key. Nullable (ordinary and
    /// B-path states carry none) and never backfilled; the partial unique index
    /// makes "one execution per fingerprint" a storage guarantee as well as a
    /// checked precondition, while leaving NULL keys unconstrained.
    private static let v13Columns: [(table: String, column: String, sql: String)] = [
        ("execution_states", "idempotency_key",
         "ALTER TABLE execution_states ADD COLUMN idempotency_key TEXT;"),
    ]

    private static let v13Indexes = """
    CREATE UNIQUE INDEX IF NOT EXISTS idx_execution_states_idempotency
        ON execution_states(idempotency_key) WHERE idempotency_key IS NOT NULL;
    """

    /// v14 is the Stage-1 answer-reuse record: a turn served from an
    /// already-settled answer instead of a model call leaves its own row. The
    /// source settlement is NOT rewritten and no consumer execution state is
    /// invented (a reuse creates none), so `consumer_state_id` stays NULL.
    /// `model_calls=0` is a column, not log text, and `canonical_digest` seals
    /// the exact (scope, user text) key the reuse was decided on.
    private static let v14 = """
    CREATE TABLE IF NOT EXISTS information_reuse_events(
        reuse_id TEXT PRIMARY KEY,
        source_settlement_id TEXT NOT NULL,
        source_state_id TEXT NOT NULL,
        demand_id TEXT NOT NULL,
        session_id TEXT NOT NULL,
        consumer_state_id TEXT,
        canonical_digest TEXT NOT NULL,
        model_calls INTEGER NOT NULL CHECK(model_calls=0),
        reused_at TEXT NOT NULL
    );
    CREATE UNIQUE INDEX IF NOT EXISTS idx_information_reuse_demand
        ON information_reuse_events(demand_id);
    CREATE INDEX IF NOT EXISTS idx_information_reuse_source
        ON information_reuse_events(source_settlement_id);
    """

    /// v15 is turn eligibility for chat retrieval. A user row is written when
    /// the request starts, but it only becomes ordinary semantic memory when
    /// that same turn produces its reply. The default 'committed' covers rows
    /// whose turn already has its reply, and that state is not rewritten.
    private static let v15Columns: [(table: String, column: String, sql: String)] = [
        ("chat_messages", "turn_state",
         "ALTER TABLE chat_messages ADD COLUMN turn_state TEXT NOT NULL DEFAULT 'committed';"),
    ]

    private static let v15Indexes = """
    CREATE INDEX IF NOT EXISTS idx_chat_messages_eligible
        ON chat_messages(session_id, turn_state, id);
    """

    /// v16 is external-source provenance. Information that passed through an
    /// upstream API is kept in the same space as conversation, but its arrival
    /// is not its standing: rows are written `recorded` with the provider and
    /// the request that produced them, and only `verifyExternalTurn` — which
    /// requires that request's own question and answer to both be present —
    /// promotes them to `committed`.
    private static let v16Columns: [(table: String, column: String, sql: String)] = [
        ("chat_messages", "source_kind",
         "ALTER TABLE chat_messages ADD COLUMN source_kind TEXT NOT NULL DEFAULT 'local';"),
        ("chat_messages", "source_provider",
         "ALTER TABLE chat_messages ADD COLUMN source_provider TEXT;"),
        ("chat_messages", "request_id",
         "ALTER TABLE chat_messages ADD COLUMN request_id TEXT;"),
        ("chat_messages", "verified_at",
         "ALTER TABLE chat_messages ADD COLUMN verified_at TEXT;"),
    ]

    private static let v16Indexes = """
    CREATE INDEX IF NOT EXISTS idx_chat_messages_request
        ON chat_messages(session_id, request_id);
    CREATE INDEX IF NOT EXISTS idx_chat_messages_source
        ON chat_messages(source_kind, turn_state, id);
    """

    /// v17 is cross-path settlement idempotency. A source identity is the
    /// producer-declared provenance of one result — type, session, turn,
    /// message, revision. One source revision settles once, and the payload
    /// digest is part of the record so a second path either returns the
    /// existing row or is refused; equal text alone never merges two writes.
    /// A new revision is explicit, links to the settlement it supersedes, and
    /// is never derived from a repeated arrival. The operation key is the
    /// same guarantee for one call that has no provable source identity.
    /// `information_demands.request_identity` keeps a retrieval demand's
    /// lifecycle with the request that raised it: a call without a session has
    /// no shared demand to supersede, while knowledge stays shared.
    private static let v17Tables = """
    CREATE TABLE IF NOT EXISTS settlement_source_identities(
        identity_id TEXT PRIMARY KEY,
        source_type TEXT NOT NULL,
        source_session_id TEXT NOT NULL,
        source_turn_id TEXT NOT NULL,
        source_message_id TEXT NOT NULL,
        source_revision INTEGER NOT NULL CHECK(source_revision>=1),
        payload_digest TEXT NOT NULL,
        settlement_id TEXT NOT NULL UNIQUE REFERENCES settlements(settlement_id),
        previous_settlement_id TEXT REFERENCES settlements(settlement_id),
        created_at TEXT NOT NULL,
        UNIQUE(source_type, source_session_id, source_turn_id, source_message_id, source_revision)
    );
    CREATE INDEX IF NOT EXISTS idx_settlement_source_chain
        ON settlement_source_identities(
            source_type, source_session_id, source_turn_id, source_message_id,
            source_revision DESC);
    CREATE TABLE IF NOT EXISTS settlement_operation_keys(
        operation_key TEXT PRIMARY KEY,
        payload_digest TEXT NOT NULL,
        settlement_id TEXT NOT NULL REFERENCES settlements(settlement_id),
        created_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_settlement_operation_keys_settlement
        ON settlement_operation_keys(settlement_id);
    """

    private static let v17Columns: [(table: String, column: String, sql: String)] = [
        ("information_demands", "request_identity",
         "ALTER TABLE information_demands ADD COLUMN request_identity TEXT;"),
    ]

    private static let v17Indexes = """
    CREATE INDEX IF NOT EXISTS idx_information_demands_request
        ON information_demands(session_id, request_identity, query, state);
    """

    /// v18 binds the tokenizer identity to the ES at begin time. NULL remains
    /// meaningful for legacy/non-MCP states; MCP settlement requires a recorded
    /// begin-time tokenizer and never backfills an unverifiable identity.
    private static let v18Columns: [(table: String, column: String, sql: String)] = [
        ("execution_states", "tokenizer_identity",
         "ALTER TABLE execution_states ADD COLUMN tokenizer_identity TEXT;"),
    ]

    /// v19 distinguishes states owned by the native graph from externally begun
    /// MCP executions. A graph snapshot may reconcile only its own states; it
    /// must not erase an external, unsettled ES that has not entered that graph.
    private static let v19Columns: [(table: String, column: String, sql: String)] = [
        ("execution_states", "graph_managed",
         "ALTER TABLE execution_states ADD COLUMN graph_managed INTEGER NOT NULL DEFAULT 1;"),
    ]

    /// v46: stable logical Agent continuity is independent of a rotating MCP
    /// session. NULL remains the legacy/session-scoped meaning; no historical
    /// session IDs are guessed or merged during migration.
    private static let v46Columns: [(table: String, column: String, sql: String)] = [
        ("execution_states", "continuity_id",
         "ALTER TABLE execution_states ADD COLUMN continuity_id TEXT;"),
        ("information_demands", "continuity_id",
         "ALTER TABLE information_demands ADD COLUMN continuity_id TEXT;"),
    ]

    private static let v46Indexes = """
    CREATE INDEX IF NOT EXISTS idx_execution_states_continuity
        ON execution_states(continuity_id) WHERE continuity_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_information_demands_continuity
        ON information_demands(continuity_id, query, state) WHERE continuity_id IS NOT NULL;
    """

    /// v47: MCP client-wide bearer identity. Only its SHA-256 digest is stored.
    private static let v47Columns: [(table: String, column: String, sql: String)] = [
        ("execution_states", "client_identity_id",
         "ALTER TABLE execution_states ADD COLUMN client_identity_id TEXT;"),
        ("information_demands", "client_identity_id",
         "ALTER TABLE information_demands ADD COLUMN client_identity_id TEXT;"),
    ]
    private static let v47Indexes = """
    CREATE INDEX IF NOT EXISTS idx_execution_states_client_identity
        ON execution_states(client_identity_id) WHERE client_identity_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_information_demands_client_identity
        ON information_demands(client_identity_id, query, state)
        WHERE client_identity_id IS NOT NULL;
    """
    private static let v47Tables = """
    CREATE TABLE IF NOT EXISTS mcp_client_identities(
        client_identity_id TEXT PRIMARY KEY, created_at TEXT NOT NULL, revoked_at TEXT);
    """

    /// Apply pending migrations, each inside its own transaction. Idempotent.
    public func runMigrations() throws {
        if try schemaVersion() < 1 {
            try transaction {
                try rawExec( ESISDatabase.v1)
                try recordMigrationRow(1, "simigo-es-is-v1")
            }
        }
        if try schemaVersion() < 2 {
            try transaction {
                try rawExec( ESISDatabase.v2)
                try recordMigrationRow(2, "simigo-es-is-v2")
            }
        }
        if try schemaVersion() < 3 {
            try transaction {
                try rawExec( ESISDatabase.v3)
                try recordMigrationRow(3, "simigo-es-is-v3")
            }
        }
        if try schemaVersion() < 4 {
            try transaction {
                try rawExec( """
                CREATE TABLE chat_messages(
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    session_id TEXT NOT NULL,
                    role TEXT NOT NULL,
                    content TEXT NOT NULL,
                    model TEXT,
                    content_sha256 TEXT NOT NULL,
                    created_at TEXT NOT NULL
                );
                CREATE INDEX idx_chat_messages_session ON chat_messages(session_id, id);
                """)
                try recordMigrationRow(4, "simigo-chat-persistence-v4")
            }
        }
        if try schemaVersion() < 5 {
            try transaction {
                try rawExec( """
                CREATE TABLE file_contents(
                    root_id TEXT NOT NULL REFERENCES roots(root_id) ON DELETE CASCADE,
                    relative_path TEXT NOT NULL,
                    content_sha256 TEXT NOT NULL,
                    content TEXT NOT NULL,
                    settled_at TEXT NOT NULL,
                    PRIMARY KEY(root_id, relative_path)
                );
                """)
                try recordMigrationRow(5, "simigo-file-content-settle-v5")
            }
        }
        if try schemaVersion() < 6 {
            try transaction {
                try rawExec( """
                CREATE TABLE retrieval_settlements(
                    demand_id TEXT PRIMARY KEY,
                    query TEXT NOT NULL,
                    root_ids TEXT NOT NULL,
                    inputs_digest TEXT NOT NULL,
                    result_sha256 TEXT NOT NULL,
                    result_json TEXT NOT NULL,
                    hit_count INTEGER NOT NULL,
                    status TEXT NOT NULL,
                    settled_at TEXT NOT NULL
                );
                """)
                try recordMigrationRow(6, "simigo-demand-retrieval-settlement-v6")
            }
        }
        // Repair pass: a build shipped with the v4/v5/v6 gates out of order, so
        // MAX(version) moved straight to 6 and skipped the table creation for
        // chat_messages and file_contents. Those databases report v6 while the
        // tables are absent. Re-assert every later table idempotently.
        if try schemaVersion() < 7 {
            try transaction {
                try rawExec( """
                CREATE TABLE IF NOT EXISTS chat_messages(
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    session_id TEXT NOT NULL,
                    role TEXT NOT NULL,
                    content TEXT NOT NULL,
                    model TEXT,
                    content_sha256 TEXT NOT NULL,
                    created_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_chat_messages_session
                    ON chat_messages(session_id, id);
                CREATE TABLE IF NOT EXISTS file_contents(
                    root_id TEXT NOT NULL REFERENCES roots(root_id) ON DELETE CASCADE,
                    relative_path TEXT NOT NULL,
                    content_sha256 TEXT NOT NULL,
                    content TEXT NOT NULL,
                    settled_at TEXT NOT NULL,
                    PRIMARY KEY(root_id, relative_path)
                );
                CREATE TABLE IF NOT EXISTS retrieval_settlements(
                    demand_id TEXT PRIMARY KEY,
                    query TEXT NOT NULL,
                    root_ids TEXT NOT NULL,
                    inputs_digest TEXT NOT NULL,
                    result_sha256 TEXT NOT NULL,
                    result_json TEXT NOT NULL,
                    hit_count INTEGER NOT NULL,
                    status TEXT NOT NULL,
                    settled_at TEXT NOT NULL
                );
                """)
                try recordMigrationRow(7, "simigo-schema-repair-v7")
            }
        }
        if try schemaVersion() < 8 {
            try transaction {
                try rawExec( ESISDatabase.v8Tables)
                for column in ESISDatabase.v8Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v8Indexes)
                try backfillCarrierObjectsV8()
                try recordMigrationRow(8, "simigo-is-carrier-v8")
            }
        }
        if try schemaVersion() < 9 {
            try transaction {
                try rawExec( ESISDatabase.v9)
                for column in ESISDatabase.v9Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try recordMigrationRow(9, "simigo-es-is-loop-v9")
            }
        }
        if try schemaVersion() < 10 {
            try transaction {
                try rawExec( ESISDatabase.v10)
                _ = try backfillSettlementSummariesInTransaction()
                try recordMigrationRow(10, "simigo-settlement-summaries-v10")
            }
        }
        if try schemaVersion() < 11 {
            try transaction {
                try rawExec( ESISDatabase.v11)
                for column in ESISDatabase.v11SummaryColumns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try recordMigrationRow(11, "simigo-settlement-consumption-v11")
            }
        }
        if try schemaVersion() < 12 {
            try transaction {
                for column in ESISDatabase.v12Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v12Indexes)
                try recordMigrationRow(12, "simigo-snapshot-reference-v12")
            }
        }
        if try schemaVersion() < 13 {
            try transaction {
                for column in ESISDatabase.v13Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v13Indexes)
                try recordMigrationRow(13, "simigo-managed-idempotency-v13")
            }
        }
        if try schemaVersion() < 14 {
            try transaction {
                try rawExec( ESISDatabase.v14)
                try recordMigrationRow(14, "simigo-information-reuse-v14")
            }
        }
        if try schemaVersion() < 15 {
            try transaction {
                for column in ESISDatabase.v15Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v15Indexes)
                try recordMigrationRow(15, "simigo-chat-turn-eligibility-v15")
            }
        }
        if try schemaVersion() < 16 {
            try transaction {
                for column in ESISDatabase.v16Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v16Indexes)
                try recordMigrationRow(16, "simigo-external-turn-provenance-v16")
            }
        }
        if try schemaVersion() < 17 {
            try transaction {
                try rawExec( ESISDatabase.v17Tables)
                for column in ESISDatabase.v17Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v17Indexes)
                try recordMigrationRow(17, "simigo-settlement-source-identity-v17")
            }
        }
        if try schemaVersion() < 18 {
            try transaction {
                for column in ESISDatabase.v18Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try recordMigrationRow(18, "simigo-es-tokenizer-identity-v18")
            }
        }
        if try schemaVersion() < 19 {
            try transaction {
                for column in ESISDatabase.v19Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try recordMigrationRow(19, "simigo-es-graph-ownership-v19")
            }
        }
        if try schemaVersion() < 20 {
            try transaction {
                // Historical InformationLoop rows stored an opaque demand hash,
                // so their source paths cannot be identified selectively. Mark
                // those rows for conservative invalidation; v2 rows are explicit.
                try rawExec( """
                UPDATE retrieval_settlements
                SET inputs_digest='legacy-v1:' || inputs_digest
                WHERE inputs_digest NOT LIKE '{%'
                  AND inputs_digest NOT LIKE 'v2:%'
                  AND inputs_digest NOT LIKE 'legacy-v1:%';
                """)
                try recordMigrationRow(20, "simigo-retrieval-input-basis-version-v20")
            }
        }
        if try schemaVersion() < 21 {
            try transaction {
                // v2 added these two columns with `ALTER TABLE ... ADD COLUMN` and
                // no DEFAULT, and `insertExecutionStateRow` never listed
                // checkpoint_ids_json, so a NULL here is a legacy write, not
                // corruption. readGraph() fails closed on NULL, so rewrite each
                // list from the authoritative `checkpoints` rows for that state and
                // fall back to the serialized empty collection. Blank or malformed
                // values are deliberately left alone: they stay corruption.
                // The ordering is explicit rather than left to the scan, so the
                // rebuilt list matches the `created_at` order readGraph() gives the
                // checkpoints it joins to, whatever physical order the rows live in.
                try rawExec( """
                UPDATE execution_states
                SET checkpoint_ids_json = COALESCE(
                        (SELECT json_group_array(ordered.checkpoint_id)
                           FROM (SELECT checkpoint_id, created_at
                                   FROM checkpoints
                                  WHERE checkpoints.state_id = execution_states.state_id
                                  ORDER BY created_at, checkpoint_id) AS ordered),
                        '[]')
                WHERE checkpoint_ids_json IS NULL;
                UPDATE execution_states
                SET prefix_json = '[]'
                WHERE prefix_json IS NULL;
                """)
                try recordMigrationRow(21, "simigo-es-legacy-null-graph-columns-v21")
            }
        }
        if try schemaVersion() < 22 {
            try transaction {
                // The two producers of dependency_edges (advancement and
                // consumption) already guard with NOT EXISTS; the public
                // addDependency did not, so a caller repeating a pair could
                // inflate the graph. Collapse the historical duplicates first,
                // then let the constraint hold for every future writer.
                try rawExec( """
                DELETE FROM dependency_edges
                WHERE edge_id NOT IN (
                    SELECT MIN(edge_id) FROM dependency_edges
                    GROUP BY from_settlement, to_settlement, kind
                );
                CREATE UNIQUE INDEX IF NOT EXISTS idx_dependency_edges_unique
                    ON dependency_edges(from_settlement, to_settlement, kind);
                """)
                // Invalidation recorded when a row stopped being eligible but
                // never why. The cause is what makes "typed invalidation" a
                // statement about the data rather than about our intentions.
                if try !columnExists("settlements", "invalidated_cause") {
                    try rawExec( """
                    ALTER TABLE settlements ADD COLUMN invalidated_cause TEXT;
                    """)
                }
                try recordMigrationRow(22, "simigo-dependency-edge-unique-v22")
            }
        }
        if try schemaVersion() < 23 {
            try transaction {
                // Sealed content and dynamic validity are two axes. A settlement
                // row carries only sealed content and provenance; validity is an
                // append-only event ledger, and the current value is derived from
                // it. Nothing rewrites a settlement to record that its evidence
                // moved, and a settlement that was never invalidated carries one
                // 'valid' event and no invalid one.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS settlement_validity_events(
                    event_id INTEGER PRIMARY KEY AUTOINCREMENT,
                    settlement_id TEXT NOT NULL,
                    validity TEXT NOT NULL,
                    cause TEXT,
                    recorded_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_settlement_validity_events_settlement
                    ON settlement_validity_events(settlement_id, event_id);
                INSERT INTO settlement_validity_events(
                    settlement_id, validity, cause, recorded_at)
                SELECT settlement_id, 'valid', NULL, settled_at FROM settlements
                 WHERE NOT EXISTS (
                    SELECT 1 FROM settlement_validity_events e
                     WHERE e.settlement_id = settlements.settlement_id);
                """)
                // A database whose tables were rebuilt out of order may have
                // skipped v3 and never gained the columns at all; there is
                // nothing to migrate from in that case.
                if try columnExists("settlements", "validity") {
                    let hasAt = try columnExists("settlements", "invalidated_at")
                    let hasCause = try columnExists("settlements", "invalidated_cause")
                    let at = hasAt ? "ifnull(invalidated_at, settled_at)" : "settled_at"
                    let cause = hasCause ? "invalidated_cause" : "NULL"
                    try rawExec( """
                    INSERT INTO settlement_validity_events(
                        settlement_id, validity, cause, recorded_at)
                    SELECT settlement_id, 'invalid', \(cause), \(at)
                      FROM settlements WHERE validity = 'invalid';
                    """)
                }
                try rawExec( """
                CREATE VIEW IF NOT EXISTS settlement_current_validity AS
                SELECT s.settlement_id,
                       ifnull(v.validity, 'valid') AS validity,
                       CASE WHEN v.validity = 'invalid'
                            THEN v.recorded_at END AS invalidated_at,
                       CASE WHEN v.validity = 'invalid'
                            THEN v.cause END AS invalidated_cause
                  FROM settlements s
                  LEFT JOIN settlement_validity_events v
                    ON v.event_id = (
                        SELECT MAX(e.event_id) FROM settlement_validity_events e
                         WHERE e.settlement_id = s.settlement_id);
                """)
                // No second source of truth: the columns go away once their
                // contents live in the ledger. The old index references the
                // column, so it must be dropped first.
                try rawExec( "DROP INDEX IF EXISTS idx_settlements_validity;")
                for column in ["validity", "invalidated_at", "invalidated_cause"] {
                    if try columnExists("settlements", column) {
                        try Self.rawExec(
                            handle, "ALTER TABLE settlements DROP COLUMN \(column);")
                    }
                }
                try recordMigrationRow(23, "simigo-settlement-validity-ledger-v23")
            }
        }
        if try schemaVersion() < 24 {
            try transaction {
                // MCP rounds arrive one call at a time and nothing in the
                // protocol forces every round to arrive: the caller decides.
                // A ledger of "which round numbers were seen" turns that from
                // an assumption into a reading — a gap is a number missing from
                // this table, not a fact nobody recorded.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS chat_turn_ledger(
                    session_id TEXT NOT NULL,
                    turn_index INTEGER NOT NULL,
                    request_id TEXT NOT NULL,
                    seen_at TEXT NOT NULL,
                    PRIMARY KEY(session_id, turn_index)
                );
                CREATE INDEX IF NOT EXISTS idx_chat_turn_ledger_session
                    ON chat_turn_ledger(session_id, turn_index);
                """)
                try recordMigrationRow(24, "simigo-chat-turn-ledger-v24")
            }
        }
        if try schemaVersion() < 25 {
            try transaction {
                // A project brief is a judgement, not a document. Documents are
                // appended and then superseded by newer documents of the same
                // name; a judgement that is rewritten in place loses the record
                // of what was believed before. So each note is immutable, and
                // "current" is derived: the note of a kind that nothing later
                // supersedes. Nothing is overwritten and nothing is deleted.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS project_notes(
                    note_id TEXT PRIMARY KEY,
                    kind TEXT NOT NULL,
                    claim TEXT NOT NULL,
                    supersedes TEXT,
                    object_id TEXT NOT NULL,
                    recorded_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_project_notes_kind
                    ON project_notes(kind, recorded_at);
                """)
                try recordMigrationRow(25, "simigo-project-notes-v25")
            }
        }

        if try schemaVersion() < 26 {
            try transaction {
                // Title is only a human-readable name, not part of the unique key (key is root_id + relative_path).
                // Default value is derived from the file name; after a human edit, re-import does not overwrite it.
                if try !columnExists("external_files", "title") {
                    try rawExec( "ALTER TABLE external_files ADD COLUMN title TEXT;")
                }
                try recordMigrationRow(26, "simigo-external-file-title-v26")
            }
        }

        if try schemaVersion() < 27 {
            try transaction {
                // Search index. Text is stored once in is_objects (47 MB, max single entry 1.6 MB).
                // A full LIKE scan takes 0.21 s, growing linearly with more keywords; trigram queries stay below 0.01 s.
                // trigram is the only tokenizer that handles Chinese substrings — unicode61 on Chinese returns
                // zero hits silently, so the default tokenizer cannot be used.
                //
                // Using external content: the index stores only 3-character fragments, not a copy of the text (a duplicated
                // text copy would nearly double the store). is_objects is an append-only content-addressable table:
                // the whole store has no UPDATE / DELETE, so only one INSERT trigger is needed.
                try rawExec( """
                CREATE VIRTUAL TABLE IF NOT EXISTS is_objects_fts USING fts5(
                    content,
                    content='is_objects',
                    content_rowid='rowid',
                    tokenize='trigram'
                );
                CREATE TRIGGER IF NOT EXISTS is_objects_fts_ai
                AFTER INSERT ON is_objects BEGIN
                    INSERT INTO is_objects_fts(rowid, content)
                    VALUES (new.rowid, CAST(new.content AS TEXT));
                END;
                """)
                // Existing objects are indexed once (the INSERT trigger is not yet present when the table is created).
                try rawExec(
                    "INSERT INTO is_objects_fts(is_objects_fts) VALUES('rebuild');")
                try recordMigrationRow(27, "simigo-object-fts-trigram-v27")
            }
        }

        if try schemaVersion() < 28 {
            try transaction {
                // Index covers settlement artifacts/summaries only, not all body text.
                //
                // A trigram index over all is_objects rows costs 88 MB for 45 MB of
                // body text; most of that text belongs to sessions that never settle.
                // Settlement references only 714 objects / 9 MB.
                // The index is derived, so rebuilding it erases no records.
                //
                // Rows outside the index are not lost: retrieval SQL falls back to LIKE
                // for rows not indexed; the union of both paths is the full hit set.
                try rawExec( ESISDatabase.settledObjectFTSSchemaV43)
                try recordMigrationRow(28, "simigo-object-fts-settled-only-v28")
            }
        }

        if try schemaVersion() < 29 {
            // Cleanup bypasses two protections: append-only triggers and authorizer DELETE
            // denial on protected tables; dropped for this migration, restored.
            _ = sqlite3_set_authorizer(handle, nil, nil)
            do {
                try transaction {
                // Delete demand-input rows: disposable copies, not source records.
                //
                // These rows are not source facts: query, time, and status live in
                // information_demands; dependency rows duplicate the retrieval process.
                // 184,512 rows cover 388 demands (~475 candidates each), repeating one
                // candidate list.
                //
                // Append-only triggers guard normal writes; explicit maintenance drops
                // it, deletes, then restores it and logs the deleted row count.
                let candidates: Int = try {
                    let stmt = try prepare(
                        "SELECT COUNT(*) FROM is_dependency_entries WHERE reason='demand-input';")
                    defer { sqlite3_finalize(stmt) }
                    return try stepRowOrDone(stmt) ? Int(sqlite3_column_int64(stmt, 0)) : 0
                }()
                try rawExec( """
                DROP TRIGGER IF EXISTS is_dependency_entries_append_only_update;
                DROP TRIGGER IF EXISTS is_dependency_entries_append_only_delete;
                DELETE FROM is_dependency_entries WHERE reason='demand-input';
                CREATE TRIGGER is_dependency_entries_append_only_update
                    BEFORE UPDATE ON is_dependency_entries BEGIN
                        SELECT RAISE(ABORT, 'is_dependency_entries is append-only');
                    END;
                CREATE TRIGGER is_dependency_entries_append_only_delete
                    BEFORE DELETE ON is_dependency_entries BEGIN
                        SELECT RAISE(ABORT, 'is_dependency_entries is append-only');
                    END;
                """)
                    try recordMigrationRow(
                        29, "simigo-drop-demand-input-candidates-v29: deleted \(candidates) rows")
                }
            } catch {
                _ = sqlite3_set_authorizer(handle, simigoCarrierAuthorizer, nil)
                throw error
            }
            _ = sqlite3_set_authorizer(handle, simigoCarrierAuthorizer, nil)
        }

        if try schemaVersion() < 30 {
            try transaction {
                // settlement_summaries.query stores a prefix; full text in the object.
                //
                // This column is a second full-text copy: 184 rows / 3.2 MB; a 96k
                // stress case stores the same 384 KB text in the object, this column,
                // and FTS. The summary object is authoritative, and every read decodes
                // it and calls verified(_:), so this column must not store full text.
                //
                // query_truncated records whether the row holds a prefix or the full
                // text: a full-text read must compare exactly; a prefix read must use
                // hasPrefix; after verification, return the full text from the object.
                // Callers get the complete question; only the stored row is shorter.
                if try !columnExists("settlement_summaries", "query_truncated") {
                    try Self.rawExec(
                        handle,
                        """
                        ALTER TABLE settlement_summaries
                        ADD COLUMN query_truncated INTEGER NOT NULL DEFAULT 0;
                        """)
                }
                let limit = Int64(SettlementSummaryPolicy.queryExcerptCharacters)
                let shortened: Int = try {
                    let stmt = try prepare("""
                    SELECT COUNT(*) FROM settlement_summaries WHERE LENGTH(query) > ?;
                    """)
                    defer { sqlite3_finalize(stmt) }
                    try bind(stmt, 1, limit)
                    return try stepRowOrDone(stmt) ? Int(sqlite3_column_int64(stmt, 0)) : 0
                }()
                try execBinding("""
                UPDATE settlement_summaries
                   SET query = substr(query, 1, ?), query_truncated = 1
                 WHERE LENGTH(query) > ?;
                """) { stmt in
                    try bind(stmt, 1, limit)
                    try bind(stmt, 2, limit)
                }
                try recordMigrationRow(
                    30,
                    "simigo-settlement-query-excerpt-v30: shortened \(shortened) rows "
                        + "to \(limit) chars")
            }
        }

        if try schemaVersion() < 31 {
            try transaction {
                // Turn summaries/keyword indexes: auxiliary; title_source tracks origin
                //
                // All three tables are auxiliary: dropping them leaves ES/IS working;
                // summary question and answer text live in is_objects, reached via
                // chat_messages.content_object_id. This table stores no second pointer,
                // avoiding a second copy of the same fact.
                //
                // The primary key is (session_id, turn_index), not answer_message_id:
                // turn_index is the chat_turn_ledger number, so 'which turn lacks a
                // summary' and 'turn-number gap' are one check. Re-summarizing a
                // turn overwrites (derived content is rebuildable), not a second
                // row.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS turn_digests(
                    session_id TEXT NOT NULL,
                    turn_index INTEGER NOT NULL,
                    question_message_id INTEGER REFERENCES chat_messages(id) ON DELETE SET NULL,
                    answer_message_id INTEGER REFERENCES chat_messages(id) ON DELETE SET NULL,
                    digest TEXT NOT NULL,
                    keywords TEXT NOT NULL,
                    model TEXT,
                    created_at TEXT NOT NULL,
                    PRIMARY KEY(session_id, turn_index)
                );
                CREATE INDEX IF NOT EXISTS turn_digests_answer
                    ON turn_digests(answer_message_id);
                CREATE TABLE IF NOT EXISTS keywords(
                    keyword_id INTEGER PRIMARY KEY AUTOINCREMENT,
                    term TEXT NOT NULL UNIQUE,
                    created_at TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS turn_keywords(
                    session_id TEXT NOT NULL,
                    turn_index INTEGER NOT NULL,
                    keyword_id INTEGER NOT NULL
                        REFERENCES keywords(keyword_id) ON DELETE CASCADE,
                    PRIMARY KEY(session_id, turn_index, keyword_id),
                    FOREIGN KEY(session_id, turn_index)
                        REFERENCES turn_digests(session_id, turn_index) ON DELETE CASCADE
                );
                """)
                // Title source: when a person organizes files, the filename often is
                // the title, so such rows mark 'filename'; a title read from the
                // document is 'document'; a human edit is 'human'. This column
                // separates placeholder from real title: when a document title becomes
                // available, only 'filename' rows are replaced; human-set titles are
                // never overwritten.
                //
                // No separate node table for directories: category folders establish
                // coarse identity in the relative_path prefix; derive reconstructs it.
                if try !columnExists("external_files", "title_source") {
                    try rawExec( """
                    ALTER TABLE external_files ADD COLUMN title_source TEXT;
                    UPDATE external_files SET title_source='filename'
                     WHERE title IS NOT NULL AND title<>'';
                    """)
                }
                try recordMigrationRow(31, "simigo-turn-digests-v31")
            }
        }

        if try schemaVersion() < 32 {
            try transaction {
                // Space is the aggregation key; it narrows retrieval scope first.
                //
                // Identity and location are separate: space_id=identity, root=location.
                // Space only aggregates and narrows retrieval scope; it never enters
                // object_id, canonical_digest, dependency_id, reuse criteria—otherwise
                // the same content in two spaces becomes two dependencies; reuse fails.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS spaces(
                    space_id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    title_source TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    parent_space_id TEXT REFERENCES spaces(space_id),
                    created_at TEXT NOT NULL
                );
                """)
                if try !columnExists("roots", "space_id") {
                    try rawExec( """
                    ALTER TABLE roots ADD COLUMN space_id TEXT REFERENCES spaces(space_id);
                    ALTER TABLE agent_sessions ADD COLUMN space_id TEXT REFERENCES spaces(space_id);
                    CREATE INDEX IF NOT EXISTS roots_space ON roots(space_id);
                    CREATE INDEX IF NOT EXISTS agent_sessions_space
                        ON agent_sessions(space_id);
                    """)
                }
                // Backfill: one space per root; title=last path segment ('filename', or
                // 'human' if edited). space_id is not path-derived: created, not tied
                // to the current directory; it stays stable when the space moves.
                var pending: [(rootID: String, title: String, kind: String)] = []
                let listing = try prepare("""
                SELECT root_id, COALESCE(display_name,''), COALESCE(locator_type,'')
                  FROM roots WHERE space_id IS NULL ORDER BY root_id;
                """)
                defer { sqlite3_finalize(listing) }
                while try stepRowOrDone(listing) {
                    let rootID = sqlite3_column_text(listing, 0).map { String(cString: $0) } ?? ""
                    let display = sqlite3_column_text(listing, 1).map { String(cString: $0) } ?? ""
                    let locator = sqlite3_column_text(listing, 2).map { String(cString: $0) } ?? ""
                    let last = (display as NSString).lastPathComponent
                    pending.append((
                        rootID,
                        last.isEmpty ? rootID : last,
                        locator == "path" ? "directory" : "collection"))
                }
                let now = Self.stamp(Date())
                for entry in pending {
                    let spaceID = "space-" + UUID().uuidString.lowercased()
                    try execBinding("""
                    INSERT INTO spaces(space_id, title, title_source, kind,
                                       parent_space_id, created_at)
                    VALUES(?,?,'filename',?,NULL,?);
                    """) { stmt in
                        try bind(stmt, 1, spaceID)
                        try bind(stmt, 2, entry.title)
                        try bind(stmt, 3, entry.kind)
                        try bind(stmt, 4, now)
                    }
                    try execBinding("UPDATE roots SET space_id=? WHERE root_id=?;") { stmt in
                        try bind(stmt, 1, spaceID)
                        try bind(stmt, 2, entry.rootID)
                    }
                }
                try recordMigrationRow(
                    32, "simigo-spaces-v32: \(pending.count) spaces")
            }
        }

        if try schemaVersion() < 33 {
            try transaction {
                // Root's directory inode: filesystem-level identity for that directory.
                //
                // A path is only a name; same name can be another directory: replaced
                // mount, bind mount, or volume swap. "no file visible" is not
                // deletion. MemPalace's source_identity.py documents these shapes; why
                // directory's own inode works: st_dev cannot separate bind mounts (same
                // device on both sides), while a directory inode belongs to filesystem
                // structure. If unavailable, store NULL; never treat it as changed.
                if try !columnExists("roots", "locator_inode") {
                    try Self.rawExec(
                        handle, "ALTER TABLE roots ADD COLUMN locator_inode INTEGER;")
                }
                try recordMigrationRow(33, "simigo-root-locator-inode-v33")
            }
        }

        if try schemaVersion() < 34 {
            // ALTER on protected is_dependency_entries is rejected by authorizer;
            // remove the guard for this migration only, then restore it immediately.
            //
            // Dependencies carry two clocks: world time for bytes, record time for ES.
            //
            //   valid_from / valid_to  world time: when these bytes are true
            //   known_from / known_to  record time: when ES believes it
            //
            // One clock fails: prior ES time as valid_to with valid_from from file
            // mtime makes versions overlap: content changes long before we notice.
            // Two clocks keep intervals disjoint and still answer what the file was
            // on that day.
            _ = sqlite3_set_authorizer(handle, nil, nil)
            do {
                try transaction {
                    if try !columnExists("is_dependency_entries", "source_time") {
                        try rawExec( """
                        ALTER TABLE is_dependency_entries ADD COLUMN source_time TEXT;
                        """)
                    }
                    try rawExec( """
                    DROP VIEW IF EXISTS is_dependency_intervals;
                    CREATE VIEW is_dependency_intervals AS
                    SELECT dependency_id,
                           content_address,
                           revision,
                           recorded_at AS known_from,
                           LEAD(recorded_at) OVER (
                               PARTITION BY dependency_id ORDER BY revision) AS known_to,
                           COALESCE(source_time, recorded_at) AS valid_from,
                           LEAD(COALESCE(source_time, recorded_at)) OVER (
                               PARTITION BY dependency_id ORDER BY revision) AS valid_to,
                           CASE WHEN source_time IS NULL THEN 'es-time'
                                ELSE 'source-time' END AS valid_from_source
                      FROM is_dependency_entries;
                    """)
                    try recordMigrationRow(34, "simigo-dependency-intervals-v34")
                }
            } catch {
                _ = sqlite3_set_authorizer(handle, simigoCarrierAuthorizer, nil)
                throw error
            }
            _ = sqlite3_set_authorizer(handle, simigoCarrierAuthorizer, nil)
        }

        if try schemaVersion() < 35 {
            try transaction {
                // The turn ledger must name the producer of each turn number.
                //
                // chat_turn_ledger records MCP chat_round: caller picks turn number,
                // so a gap means a missed write—valid only for caller-numbered rows.
                //
                // Bridge-imported history has no caller-assigned number; its order is
                // determined by arrival. Such rows are contiguous, so gap is not
                // a missed write. Mixed rows make gaps look like missing writes, origin
                // is stored per row, never inferred from the session prefix.
                if try !columnExists("chat_turn_ledger", "origin") {
                    try rawExec( """
                    ALTER TABLE chat_turn_ledger
                      ADD COLUMN origin TEXT NOT NULL DEFAULT 'mcp';
                    """)
                }
                try recordMigrationRow(35, "simigo-turn-ledger-origin-v35")
            }
        }

        if try schemaVersion() < 36 {
            try transaction {
                // Settlement rows store the task-contract version that authorized them.
                //
                // Derived outputs let one input settle differently under different task
                // contract. A payload digest alone cannot tell restatement from derived
                // output, nor audit its contract version. Store contract id and
                // contract digest per row: id names contract, digest pins exact bytes
                // of that version. Missing columns stay NULL; never backfill or guess.
                if try !columnExists("settlements", "result_contract_id") {
                    try rawExec( """
                    ALTER TABLE settlements ADD COLUMN result_contract_id TEXT;
                    """)
                }
                if try !columnExists("settlements", "result_contract_digest") {
                    try rawExec( """
                    ALTER TABLE settlements ADD COLUMN result_contract_digest TEXT;
                    """)
                }
                try recordMigrationRow(36, "simigo-result-contract-identity-v36")
            }
        }

        if try schemaVersion() < 37 {
            try transaction {
                // Correction channel: new rows only; settled rows are never edited.
                //
                // The other half: reject-on-conflict stops silent overwrite by a later
                // body, but bad content needs a legal exit; every resubmit under the
                // same idempotency key is rejected, so the correct text cannot enter.
                //
                // Correction events only: the original row stays and original object
                // is immutable; old and new digests remain with reason, actor, time.
                // Audit reconstructs who corrected which text and when; error remains
                // recorded; pointer moves to new object, so reads/search see the fix.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS chat_message_corrections(
                    correction_id TEXT PRIMARY KEY,
                    message_id INTEGER NOT NULL REFERENCES chat_messages(id),
                    previous_object_id TEXT,
                    previous_sha256 TEXT NOT NULL,
                    corrected_object_id TEXT NOT NULL REFERENCES is_objects(object_id),
                    corrected_sha256 TEXT NOT NULL,
                    reason TEXT NOT NULL,
                    actor TEXT NOT NULL,
                    corrected_at TEXT NOT NULL,
                    CHECK(length(correction_id)=64)
                );
                CREATE INDEX IF NOT EXISTS idx_chat_message_corrections_message
                    ON chat_message_corrections(message_id, corrected_at);
                """)
                try recordMigrationRow(37, "simigo-chat-message-corrections-v37")
            }
        }

        if try schemaVersion() < 38 {
            try transaction {
                if try !columnExists("roots", "locator_device") {
                    try rawExec( "ALTER TABLE roots ADD COLUMN locator_device INTEGER;")
                }
                // v33 stored only st_ino. There is no historical st_dev to recover.
                // The v39 migration below marks every incomplete legacy pair as
                // requiring explicit adoption; this migration only adds the column.
                try recordMigrationRow(38, "simigo-root-device-inode-v38")
            }
        }

        if try schemaVersion() < 39 {
            try transaction {
                if try !columnExists("roots", "locator_identity_unverified") {
                    try rawExec( """
                    ALTER TABLE roots
                      ADD COLUMN locator_identity_unverified INTEGER NOT NULL DEFAULT 0;
                    """)
                }
                // A NULL device OR inode means the old database cannot prove which
                // physical directory its inventory described. This includes v33
                // rows whose filesystem reported inode 0. Never bless today's path
                // as their historical identity; explicit adoption is required.
                try rawExec( """
                UPDATE roots SET locator_identity_unverified=1
                 WHERE locator_device IS NULL OR locator_inode IS NULL;
                """)
                try recordMigrationRow(39, "simigo-root-identity-adoption-v39")
            }
        }
        if try schemaVersion() < 40 {
            try transaction {
                // Append-only audit of risk-accepted settlement writes. A row
                // exists only when a caller explicitly accepted an invalidated or
                // missing dependency; the notice annotates the preserved result,
                // never rewrites it.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS settlement_risk_notices(
                    settlement_id TEXT NOT NULL,
                    code TEXT NOT NULL,
                    target_settlement_id TEXT NOT NULL,
                    detail TEXT NOT NULL DEFAULT '',
                    recorded_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_settlement_risk_notices_settlement
                    ON settlement_risk_notices(settlement_id);
                """)
                try recordMigrationRow(40, "simigo-settlement-risk-notices-v40")
            }
        }

        if try schemaVersion() < 41 {
            try transaction {
                // Keep the persisted lifecycle domain closed even for direct SQL writers.
                // Unknown historical values are not rewritten; admission/read paths fail closed.
                try rawExec( """
                CREATE TRIGGER IF NOT EXISTS execution_states_lifecycle_insert_guard
                BEFORE INSERT ON execution_states
                WHEN NEW.lifecycle IS NULL OR NEW.lifecycle NOT IN ('active','saved','restored','discarded')
                BEGIN SELECT RAISE(ABORT, 'invalid execution state lifecycle'); END;
                CREATE TRIGGER IF NOT EXISTS execution_states_lifecycle_update_guard
                BEFORE UPDATE OF lifecycle ON execution_states
                WHEN NEW.lifecycle IS NULL OR NEW.lifecycle NOT IN ('active','saved','restored','discarded')
                BEGIN SELECT RAISE(ABORT, 'invalid execution state lifecycle'); END;
                """)
                try recordMigrationRow(41, "simigo-execution-state-lifecycle-enum-v41")
            }
        }

        if try schemaVersion() < 42 {
            try transaction {
                // Root identifiers are opaque strings. A textual version prefix
                // can collide with a legacy root ID, so persist the new JSON scope
                // in its own column; NULL means the historical CSV representation.
                if try !columnExists("retrieval_settlements", "root_ids_json") {
                    try rawExec( """
                    ALTER TABLE retrieval_settlements ADD COLUMN root_ids_json TEXT;
                    """)
                }

                // Rows written by v41 may be either new JSON scopes or old opaque
                // IDs that happen to look like JSON. Their meaning cannot be
                // recovered losslessly. Invalidate these cached retrievals and
                // their bridged settlement closure rather than guessing.
                let ambiguousRows = try prepare("""
                SELECT DISTINCT bridged_settlement_id
                  FROM retrieval_settlements
                 WHERE status='valid'
                   AND root_ids LIKE 'json-v1:%'
                   AND bridged_settlement_id IS NOT NULL;
                """)
                defer { sqlite3_finalize(ambiguousRows) }
                var ambiguousSettlementIDs: [String] = []
                while try stepRowOrDone(ambiguousRows) {
                    guard let value = sqlite3_column_text(ambiguousRows, 0) else {
                        throw DatabaseError.sql("root-scope migration: NULL bridged settlement id")
                    }
                    ambiguousSettlementIDs.append(String(cString: value))
                }
                let affected = try transitiveDependents(seeds: ambiguousSettlementIDs)
                try markSettlementsInvalidInTransaction(
                    affected, cause: "root-scope-format-migration-v42")
                try rawExec( """
                UPDATE retrieval_settlements SET status='invalidated'
                 WHERE status='valid' AND root_ids LIKE 'json-v1:%';
                """)
                try recordMigrationRow(42, "simigo-retrieval-root-scope-column-v42")
            }
        }

        if try schemaVersion() < 43 {
            try transaction {
                // Reassert the v28 settled-only FTS projection for databases whose
                // migration head advanced while an older full-object FTS survived.
                // The projection is derived: rebuilding it never deletes payloads,
                // settlements, provenance, dependencies, or chat history.
                // v44 immediately installs the self-bounded projection. Recording
                // this superseded intermediate version avoids building an FTS index
                // that would be discarded again in the same database open.
                try recordMigrationRow(43, "simigo-object-fts-scope-reassert-v43")
            }
        }

        if try schemaVersion() < 44 {
            try transaction {
                // Rebuild FTS over a view whose rows are exactly the registered
                // search projection. Future FTS5 rebuilds therefore preserve scope.
                try rawExec( ESISDatabase.settledObjectFTSSchema)
                try recordMigrationRow(44, "simigo-object-fts-self-bounded-v44")
            }
        }

        if try schemaVersion() < 45 {
            try transaction {
                // v45: keep the rebuildable FTS projection aligned with current
                // references. Historical object bytes and source rows are untouched.
                try rawExec( """
                DROP TRIGGER IF EXISTS is_fts_search_indexed_ad;
                DROP TRIGGER IF EXISTS is_fts_settlements_au;
                DROP TRIGGER IF EXISTS is_fts_summaries_au;
                DROP TRIGGER IF EXISTS is_fts_retrieval_au;

                -- The retirement triggers probe this reference family on every
                -- settlement/retrieval replacement; keep those checks indexed.
                CREATE INDEX IF NOT EXISTS idx_settlement_summaries_object
                    ON settlement_summaries(summary_object_id);
                CREATE INDEX IF NOT EXISTS idx_is_search_indexed_object_id
                    ON is_search_indexed(object_id);

                CREATE TRIGGER is_fts_search_indexed_ad
                AFTER DELETE ON is_search_indexed BEGIN
                    INSERT INTO is_objects_fts(is_objects_fts, rowid, content)
                    SELECT 'delete', old.object_rowid, CAST(o.content AS TEXT)
                      FROM is_objects o WHERE o.rowid = old.object_rowid;
                END;

                CREATE TRIGGER is_fts_settlements_au
                AFTER UPDATE OF payload_object_id ON settlements BEGIN
                    INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
                    SELECT o.rowid, o.object_id FROM is_objects o
                     WHERE o.object_id = new.payload_object_id
                       AND ifnull(new.validation_status,'') <> 'IS_RETRIEVAL';
                    DELETE FROM is_search_indexed
                     WHERE object_id = old.payload_object_id
                       AND old.payload_object_id IS NOT NULL
                       AND NOT EXISTS (SELECT 1 FROM settlements s
                                        WHERE s.payload_object_id = old.payload_object_id)
                       AND NOT EXISTS (SELECT 1 FROM settlement_summaries s
                                        WHERE s.summary_object_id = old.payload_object_id)
                       AND NOT EXISTS (SELECT 1 FROM retrieval_settlements r
                                        WHERE r.result_object_id = old.payload_object_id);
                END;

                CREATE TRIGGER is_fts_summaries_au
                AFTER UPDATE OF summary_object_id ON settlement_summaries BEGIN
                    INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
                    SELECT o.rowid, o.object_id FROM is_objects o
                     WHERE o.object_id = new.summary_object_id;
                    DELETE FROM is_search_indexed
                     WHERE object_id = old.summary_object_id
                       AND old.summary_object_id IS NOT NULL
                       AND NOT EXISTS (SELECT 1 FROM settlements s
                                        WHERE s.payload_object_id = old.summary_object_id)
                       AND NOT EXISTS (SELECT 1 FROM settlement_summaries s
                                        WHERE s.summary_object_id = old.summary_object_id)
                       AND NOT EXISTS (SELECT 1 FROM retrieval_settlements r
                                        WHERE r.result_object_id = old.summary_object_id);
                END;

                CREATE TRIGGER is_fts_retrieval_au
                AFTER UPDATE OF result_object_id ON retrieval_settlements BEGIN
                    INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
                    SELECT o.rowid, o.object_id FROM is_objects o
                     WHERE o.object_id = new.result_object_id;
                    DELETE FROM is_search_indexed
                     WHERE object_id = old.result_object_id
                       AND old.result_object_id IS NOT NULL
                       AND NOT EXISTS (SELECT 1 FROM settlements s
                                        WHERE s.payload_object_id = old.result_object_id)
                       AND NOT EXISTS (SELECT 1 FROM settlement_summaries s
                                        WHERE s.summary_object_id = old.result_object_id)
                       AND NOT EXISTS (SELECT 1 FROM retrieval_settlements r
                                        WHERE r.result_object_id = old.result_object_id);
                END;

                -- Repair stale rows created by v44 update triggers.
                DELETE FROM is_search_indexed
                 WHERE NOT EXISTS (
                     SELECT 1 FROM is_objects o
                      WHERE o.rowid = is_search_indexed.object_rowid
                        AND (
                            EXISTS (SELECT 1 FROM settlements s
                                     WHERE s.payload_object_id = o.object_id)
                            OR EXISTS (SELECT 1 FROM settlement_summaries s
                                        WHERE s.summary_object_id = o.object_id)
                            OR EXISTS (SELECT 1 FROM retrieval_settlements r
                                        WHERE r.result_object_id = o.object_id)
                        )
                 );
                """)
                try recordMigrationRow(45, "simigo-object-fts-current-reference-projection-v45")
            }
        }

        if try schemaVersion() < 46 {
            try transaction {
                for column in ESISDatabase.v46Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v46Indexes)
                try recordMigrationRow(46, "simigo-logical-agent-continuity-v46")
            }
        }
        if try schemaVersion() < 47 {
            try transaction {
                for column in ESISDatabase.v47Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v47Indexes)
                try rawExec( ESISDatabase.v47Tables)
                try recordMigrationRow(47, "simigo-mcp-client-identity-v47")
            }
        }
        if try schemaVersion() < 48 {
            try transaction {
                // Recover bearer ownership from the server-generated MCP session
                // prefix before assigning truly legacy/local rows to owner.
                try rawExec( """
                UPDATE information_demands
                   SET client_identity_id=lower(substr(session_id, 5, 64))
                 WHERE client_identity_id IS NULL
                   AND session_id LIKE 'mcp-%'
                   AND length(session_id) >= 69
                   AND substr(session_id, 69, 1) = '-'
                   AND substr(session_id, 5, 64) NOT GLOB '*[^0-9a-f]*';
                UPDATE execution_states
                   SET client_identity_id=(
                       SELECT d.client_identity_id FROM information_demands d
                        WHERE d.state_id=execution_states.state_id
                          AND d.client_identity_id IS NOT NULL
                        ORDER BY d.created_at DESC, d.demand_id DESC LIMIT 1)
                 WHERE client_identity_id IS NULL
                   AND EXISTS (
                       SELECT 1 FROM information_demands d
                        WHERE d.state_id=execution_states.state_id
                          AND d.client_identity_id IS NOT NULL);
                UPDATE execution_states
                   SET client_identity_id='owner'
                 WHERE client_identity_id IS NULL;
                UPDATE information_demands
                   SET client_identity_id='owner'
                 WHERE client_identity_id IS NULL;

                -- A historical bearer digest recovered from an MCP session is
                -- still the same client capability. Restore a missing registry
                -- row so its old token can reconnect. INSERT OR IGNORE preserves
                -- an explicit revoked_at value; migration must never reactivate
                -- a client that was deliberately revoked.
                INSERT OR IGNORE INTO mcp_client_identities(
                    client_identity_id, created_at, revoked_at)
                SELECT DISTINCT recovered.client_identity_id, CURRENT_TIMESTAMP, NULL
                  FROM (
                      SELECT client_identity_id FROM information_demands
                      UNION
                      SELECT client_identity_id FROM execution_states
                  ) AS recovered
                 WHERE recovered.client_identity_id IS NOT NULL
                   AND recovered.client_identity_id <> 'owner'
                   AND length(recovered.client_identity_id) = 64
                   AND lower(recovered.client_identity_id) = recovered.client_identity_id
                   AND recovered.client_identity_id NOT GLOB '*[^0-9a-f]*';
                """)
                // Project notes are append-only. Preserve every provider note and
                // create one owner-scoped projection from the latest local notes.
                for baseKind in ["brief", "digest"] {
                    let sourceKinds = [
                        baseKind, "\(baseKind)@codex",
                        "\(baseKind)@zcode", "\(baseKind)@qoder",
                    ]
                    var sections: [String] = []
                    for sourceKind in sourceKinds {
                        if let note = try currentProjectNote(kind: sourceKind),
                           !note.claim.isEmpty {
                            sections.append("[\(sourceKind)]\n\(note.claim)")
                        }
                    }
                    guard !sections.isEmpty else { continue }
                    let claim = sections.joined(separator: "\n\n")
                    let ownerKind = "\(baseKind)@owner"
                    let objectID = try ensureObject(Data(claim.utf8))
                    let current = try currentProjectNote(kind: ownerKind)
                    guard current?.objectID != objectID else { continue }
                    try execBinding("""
                    INSERT INTO project_notes(
                        note_id, kind, claim, supersedes, object_id, recorded_at)
                    VALUES(?,?,?,?,?,?);
                    """) { stmt in
                        try bind(stmt, 1, UUID().uuidString)
                        try bind(stmt, 2, ownerKind)
                        try bind(stmt, 3, claim)
                        try bind(stmt, 4, current?.noteID)
                        try bind(stmt, 5, objectID)
                        try bind(stmt, 6, Self.stamp(Date()))
                    }
                }
                try recordMigrationRow(48, "simigo-local-agent-owner-namespace-v48")
            }
        }
        if try schemaVersion() < 49 {
            try transaction {
                // v49: two note namespaces remain — `@owner` for all first-party
                // local work, `@<64-hex bearer digest>` for an external MCP
                // client. Scope-less kinds and the per-provider twins are
                // pre-release development residue: fold each base kind's newest
                // judgement into @owner, then retire the legacy rows. Chat and
                // turn-digest history is deliberately left alone.
                let legacySuffixes = ["@codex", "@zcode", "@qoder"]
                var baseKinds = Set<String>()
                let kindsStmt = try prepare("SELECT DISTINCT kind FROM project_notes;")
                defer { sqlite3_finalize(kindsStmt) }
                while try stepRowOrDone(kindsStmt) {
                    let kind = String(cString: sqlite3_column_text(kindsStmt, 0))
                    if let at = kind.firstIndex(of: "@") {
                        if legacySuffixes.contains(String(kind[at...])) {
                            baseKinds.insert(String(kind[..<at]))
                        }
                    } else {
                        baseKinds.insert(kind)
                    }
                }
                for base in baseKinds.sorted() {
                    let ownerKind = "\(base)@owner"
                    var winner: ProjectNote?
                    for candidate in [base, ownerKind] + legacySuffixes.map({ base + $0 }) {
                        guard let note = try currentProjectNote(kind: candidate),
                              !note.claim.isEmpty,
                              let stamp = Double(note.recordedAt)
                        else { continue }
                        if let best = winner, (Double(best.recordedAt) ?? 0) >= stamp {
                            continue
                        }
                        winner = note
                    }
                    guard let winner, winner.kind != ownerKind else { continue }
                    let current = try currentProjectNote(kind: ownerKind)
                    let objectID = try ensureObject(Data(winner.claim.utf8))
                    guard current?.objectID != objectID else { continue }
                    try execBinding("""
                    INSERT INTO project_notes(
                        note_id, kind, claim, supersedes, object_id, recorded_at)
                    VALUES(?,?,?,?,?,?);
                    """) { stmt in
                        try bind(stmt, 1, UUID().uuidString)
                        try bind(stmt, 2, ownerKind)
                        try bind(stmt, 3, winner.claim)
                        try bind(stmt, 4, current?.noteID)
                        try bind(stmt, 5, objectID)
                        try bind(stmt, 6, Self.stamp(Date()))
                    }
                }
                try rawExec("""
                DELETE FROM project_notes
                 WHERE kind NOT LIKE '%@%'
                    OR kind LIKE '%@codex'
                    OR kind LIKE '%@zcode'
                    OR kind LIKE '%@qoder';
                """)
                try recordMigrationRow(49, "simigo-owner-only-note-namespaces-v49")
            }
        }

        if try schemaVersion() < 50 {
            try transaction {
                try rawExec("""
                CREATE TABLE IF NOT EXISTS external_source_dependencies(
                    dependency_id TEXT PRIMARY KEY,
                    created_at TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS external_source_location_events(
                    event_id INTEGER PRIMARY KEY AUTOINCREMENT,
                    dependency_id TEXT NOT NULL
                        REFERENCES external_source_dependencies(dependency_id),
                    root_id TEXT NOT NULL,
                    relative_path TEXT NOT NULL,
                    content_digest TEXT,
                    action TEXT NOT NULL CHECK(action IN ('attach','detach')),
                    reason TEXT NOT NULL,
                    recorded_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_external_source_location_path
                    ON external_source_location_events(root_id, relative_path, event_id DESC);
                CREATE INDEX IF NOT EXISTS idx_external_source_location_dependency
                    ON external_source_location_events(dependency_id, event_id DESC);
                CREATE TABLE IF NOT EXISTS external_source_items(
                    source_item_id TEXT PRIMARY KEY,
                    dependency_id TEXT NOT NULL
                        REFERENCES external_source_dependencies(dependency_id),
                    item_key TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    UNIQUE(dependency_id, item_key)
                );
                CREATE TABLE IF NOT EXISTS settlement_source_item_bindings(
                    binding_id INTEGER PRIMARY KEY AUTOINCREMENT,
                    settlement_id TEXT NOT NULL REFERENCES settlements(settlement_id),
                    dependency_id TEXT NOT NULL
                        REFERENCES external_source_dependencies(dependency_id),
                    source_item_id TEXT NOT NULL REFERENCES external_source_items(source_item_id),
                    item_content_address TEXT NOT NULL REFERENCES is_objects(object_id),
                    item_digest TEXT NOT NULL,
                    item_keyword TEXT NOT NULL,
                    item_locator TEXT NOT NULL,
                    revision INTEGER NOT NULL CHECK(revision >= 1),
                    recorded_at TEXT NOT NULL,
                    UNIQUE(settlement_id, source_item_id)
                );
                CREATE INDEX IF NOT EXISTS idx_settlement_source_item_settlement
                    ON settlement_source_item_bindings(settlement_id);
                CREATE INDEX IF NOT EXISTS idx_settlement_source_item_dependency
                    ON settlement_source_item_bindings(dependency_id, source_item_id);
                CREATE TRIGGER IF NOT EXISTS external_source_dependencies_append_only_update
                    BEFORE UPDATE ON external_source_dependencies BEGIN
                        SELECT RAISE(ABORT, 'external source identity is immutable');
                    END;
                CREATE TRIGGER IF NOT EXISTS external_source_dependencies_append_only_delete
                    BEFORE DELETE ON external_source_dependencies BEGIN
                        SELECT RAISE(ABORT, 'external source identity is immutable');
                    END;
                CREATE TRIGGER IF NOT EXISTS external_source_location_events_append_only_update
                    BEFORE UPDATE ON external_source_location_events BEGIN
                        SELECT RAISE(ABORT, 'external source location history is append-only');
                    END;
                CREATE TRIGGER IF NOT EXISTS external_source_location_events_append_only_delete
                    BEFORE DELETE ON external_source_location_events BEGIN
                        SELECT RAISE(ABORT, 'external source location history is append-only');
                    END;
                CREATE TRIGGER IF NOT EXISTS external_source_items_append_only_update
                    BEFORE UPDATE ON external_source_items BEGIN
                        SELECT RAISE(ABORT, 'external source item identity is immutable');
                    END;
                CREATE TRIGGER IF NOT EXISTS external_source_items_append_only_delete
                    BEFORE DELETE ON external_source_items BEGIN
                        SELECT RAISE(ABORT, 'external source item identity is immutable');
                    END;
                CREATE TRIGGER IF NOT EXISTS settlement_source_item_bindings_append_only_update
                    BEFORE UPDATE ON settlement_source_item_bindings BEGIN
                        SELECT RAISE(ABORT, 'settlement source item bindings are append-only');
                    END;
                CREATE TRIGGER IF NOT EXISTS settlement_source_item_bindings_append_only_delete
                    BEFORE DELETE ON settlement_source_item_bindings BEGIN
                        SELECT RAISE(ABORT, 'settlement source item bindings are append-only');
                    END;
                """)
                try backfillExternalSourceDependenciesV50()
                if try columnExists("settlement_bindings", "source_dependency_id") == false {
                    try rawExec("""
                    ALTER TABLE settlement_bindings
                        ADD COLUMN source_dependency_id TEXT
                        REFERENCES external_source_dependencies(dependency_id);
                    """)
                }
                try rawExec("""
                CREATE INDEX IF NOT EXISTS idx_settlement_bindings_source_dependency
                    ON settlement_bindings(source_dependency_id)
                    WHERE source_dependency_id IS NOT NULL;
                UPDATE settlement_bindings
                   SET source_dependency_id=(
                       SELECT l.dependency_id
                         FROM external_files f
                         JOIN external_source_location_events l
                           ON l.root_id=f.root_id AND l.relative_path=f.relative_path
                        WHERE f.file_id=settlement_bindings.source_file_id
                          AND l.action='attach'
                        ORDER BY l.event_id DESC LIMIT 1)
                 WHERE source_file_id IS NOT NULL;
                """)
                try recordMigrationRow(50, "simigo-stable-external-source-dependencies-v50")
            }
        }

        if try schemaVersion() < 51 {
            try transaction {
                if try columnExists("execution_states", "branch_id") == false {
                    try rawExec("ALTER TABLE execution_states ADD COLUMN branch_id TEXT;")
                }
                try rawExec("""
                WITH RECURSIVE branch_members(state_id, branch_id) AS (
                    SELECT state_id, state_id
                      FROM execution_states
                     WHERE parent_id IS NULL
                    UNION
                    SELECT child.state_id, parent.branch_id
                      FROM execution_states child
                      JOIN branch_members parent ON child.parent_id=parent.state_id
                )
                UPDATE execution_states
                   SET branch_id=COALESCE(
                       (SELECT branch_members.branch_id FROM branch_members
                         WHERE branch_members.state_id=execution_states.state_id),
                       state_id)
                 WHERE branch_id IS NULL;
                """)
                if try columnExists("dependency_edges", "dependency_scope") == false {
                    try rawExec("""
                    ALTER TABLE dependency_edges
                        ADD COLUMN dependency_scope TEXT NOT NULL DEFAULT 'shared_base'
                        CHECK(dependency_scope IN ('shared_base','branch_local'));
                    """)
                }
                if try columnExists("dependency_edges", "branch_id") == false {
                    try rawExec("ALTER TABLE dependency_edges ADD COLUMN branch_id TEXT;")
                }
                try rawExec("""
                CREATE INDEX IF NOT EXISTS idx_dependency_edges_scope_branch
                    ON dependency_edges(dependency_scope, branch_id, to_settlement);
                """)
                try recordMigrationRow(51, "simigo-es-branch-scoped-dependency-edges-v51")
            }
        }

        if try schemaVersion() < 52 {
            try transaction {
                try normalizeProjectNoteKindsV52()
                try recordMigrationRow(52, "simigo-project-note-kind-normalization-v52")
            }
        }

        if try schemaVersion() < 53 {
            try transaction {
                // Retrieval settlements are echoes of search results, not
                // first-class settled objects. Stop registering them in the
                // search projection. Existing map rows and FTS postings are
                // left for the separately authorized rebuild + VACUUM.
                try rawExec( """
                DROP TRIGGER IF EXISTS is_fts_retrieval_ai;
                DROP TRIGGER IF EXISTS is_fts_retrieval_au;
                """)
                try recordMigrationRow(53, "simigo-retrieval-echo-not-searchable-v53")
            }
        }

        if try schemaVersion() < 54 {
            try transaction {
                // An IS_RETRIEVAL settlement is the ES-visible mirror of a
                // search result; its payload is an echo, not a first-class
                // settled object. v53 stopped the retrieval triggers; this
                // stops the bridge settlement from registering the same echo
                // through the settlements triggers. Existing map rows and FTS
                // postings stay for the separately authorized rebuild + VACUUM.
                try rawExec( """
                DROP TRIGGER IF EXISTS is_fts_settlements_ai;
                DROP TRIGGER IF EXISTS is_fts_settlements_au;
                CREATE TRIGGER is_fts_settlements_ai
                AFTER INSERT ON settlements BEGIN
                    INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
                    SELECT o.rowid, o.object_id FROM is_objects o
                     WHERE o.object_id = new.payload_object_id
                       AND ifnull(new.validation_status,'') <> 'IS_RETRIEVAL';
                END;
                CREATE TRIGGER is_fts_settlements_au
                AFTER UPDATE OF payload_object_id ON settlements BEGIN
                    INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
                    SELECT o.rowid, o.object_id FROM is_objects o
                     WHERE o.object_id = new.payload_object_id
                       AND ifnull(new.validation_status,'') <> 'IS_RETRIEVAL';
                    DELETE FROM is_search_indexed
                     WHERE object_id = old.payload_object_id
                       AND old.payload_object_id IS NOT NULL
                       AND NOT EXISTS (SELECT 1 FROM settlements s
                                        WHERE s.payload_object_id = old.payload_object_id)
                       AND NOT EXISTS (SELECT 1 FROM settlement_summaries s
                                        WHERE s.summary_object_id = old.payload_object_id)
                       AND NOT EXISTS (SELECT 1 FROM retrieval_settlements r
                                        WHERE r.result_object_id = old.payload_object_id);
                END;
                """)
                try recordMigrationRow(54, "simigo-is-retrieval-settlement-not-searchable-v54")
            }
        }

        if try schemaVersion() < 55 {
            try transaction {
                try rawExec("""
                CREATE TABLE IF NOT EXISTS topic_chains(
                    topic_id TEXT PRIMARY KEY,
                    scope TEXT NOT NULL,
                    client_identity_id TEXT NOT NULL,
                    genesis_key TEXT NOT NULL,
                    title TEXT NOT NULL,
                    defining_paragraph_object_id TEXT NOT NULL REFERENCES is_objects(object_id),
                    initial_question TEXT,
                    reconstructed INTEGER NOT NULL DEFAULT 0 CHECK(reconstructed IN (0,1)),
                    created_at TEXT NOT NULL,
                    UNIQUE(scope, client_identity_id, genesis_key)
                );
                CREATE TABLE IF NOT EXISTS topic_aliases(
                    alias_id TEXT PRIMARY KEY,
                    topic_id TEXT NOT NULL REFERENCES topic_chains(topic_id),
                    alias_key TEXT NOT NULL,
                    alias TEXT NOT NULL,
                    recorded_at TEXT NOT NULL,
                    UNIQUE(topic_id, alias_key)
                );
                CREATE TABLE IF NOT EXISTS topic_segments(
                    segment_id TEXT PRIMARY KEY,
                    topic_id TEXT NOT NULL REFERENCES topic_chains(topic_id),
                    parent_segment_id TEXT REFERENCES topic_segments(segment_id),
                    segment_ordinal INTEGER NOT NULL CHECK(segment_ordinal > 0),
                    opening_event_key TEXT NOT NULL,
                    opened_at TEXT NOT NULL,
                    UNIQUE(topic_id, segment_ordinal),
                    UNIQUE(topic_id, opening_event_key)
                );
                CREATE TABLE IF NOT EXISTS topic_events(
                    event_id TEXT PRIMARY KEY,
                    topic_id TEXT NOT NULL REFERENCES topic_chains(topic_id),
                    segment_id TEXT NOT NULL REFERENCES topic_segments(segment_id),
                    event_key TEXT NOT NULL,
                    kind TEXT NOT NULL CHECK(kind IN ('genesis','segment_opened','fork_point')),
                    payload_object_id TEXT REFERENCES is_objects(object_id),
                    recorded_at TEXT NOT NULL,
                    UNIQUE(topic_id, event_key)
                );
                CREATE TABLE IF NOT EXISTS topic_deltas(
                    delta_id TEXT PRIMARY KEY,
                    topic_id TEXT NOT NULL REFERENCES topic_chains(topic_id),
                    segment_id TEXT NOT NULL REFERENCES topic_segments(segment_id),
                    delta_key TEXT NOT NULL,
                    sequence INTEGER NOT NULL CHECK(sequence > 0),
                    kind TEXT NOT NULL,
                    payload_object_id TEXT NOT NULL REFERENCES is_objects(object_id),
                    source_refs_object_id TEXT REFERENCES is_objects(object_id),
                    semantics_object_id TEXT REFERENCES is_objects(object_id),
                    recorded_at TEXT NOT NULL,
                    UNIQUE(topic_id, delta_key),
                    UNIQUE(topic_id, sequence)
                );
                CREATE TABLE IF NOT EXISTS topic_assignments(
                    assignment_id TEXT PRIMARY KEY,
                    topic_id TEXT REFERENCES topic_chains(topic_id),
                    segment_id TEXT REFERENCES topic_segments(segment_id),
                    scope TEXT NOT NULL,
                    client_identity_id TEXT NOT NULL,
                    assignment_key TEXT NOT NULL,
                    session_id TEXT NOT NULL,
                    request_id TEXT,
                    state_id TEXT,
                    settlement_id TEXT,
                    window_id TEXT,
                    semantics_object_id TEXT NOT NULL REFERENCES is_objects(object_id),
                    assignment TEXT NOT NULL CHECK(assignment IN ('assigned','non-topic','unassigned','ambiguous')),
                    method TEXT NOT NULL,
                    source_refs_object_id TEXT REFERENCES is_objects(object_id),
                    recorded_at TEXT NOT NULL,
                    UNIQUE(scope, client_identity_id, assignment_key)
                );
                CREATE INDEX IF NOT EXISTS idx_topic_segments_tail
                    ON topic_segments(topic_id, segment_ordinal DESC);
                CREATE INDEX IF NOT EXISTS idx_topic_events_segment
                    ON topic_events(topic_id, segment_id, recorded_at);
                CREATE INDEX IF NOT EXISTS idx_topic_deltas_segment
                    ON topic_deltas(topic_id, segment_id, sequence);
                CREATE INDEX IF NOT EXISTS idx_topic_assignments_topic
                    ON topic_assignments(topic_id, recorded_at);
                CREATE TRIGGER IF NOT EXISTS topic_chains_no_update BEFORE UPDATE ON topic_chains BEGIN
                    SELECT RAISE(ABORT, 'topic genesis is immutable'); END;
                CREATE TRIGGER IF NOT EXISTS topic_chains_no_delete BEFORE DELETE ON topic_chains BEGIN
                    SELECT RAISE(ABORT, 'topic genesis is immutable'); END;
                CREATE TRIGGER IF NOT EXISTS topic_aliases_no_update BEFORE UPDATE ON topic_aliases BEGIN
                    SELECT RAISE(ABORT, 'topic aliases are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_aliases_no_delete BEFORE DELETE ON topic_aliases BEGIN
                    SELECT RAISE(ABORT, 'topic aliases are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_segments_no_update BEFORE UPDATE ON topic_segments BEGIN
                    SELECT RAISE(ABORT, 'topic segments are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_segments_no_delete BEFORE DELETE ON topic_segments BEGIN
                    SELECT RAISE(ABORT, 'topic segments are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_events_no_update BEFORE UPDATE ON topic_events BEGIN
                    SELECT RAISE(ABORT, 'topic events are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_events_no_delete BEFORE DELETE ON topic_events BEGIN
                    SELECT RAISE(ABORT, 'topic events are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_deltas_no_update BEFORE UPDATE ON topic_deltas BEGIN
                    SELECT RAISE(ABORT, 'topic deltas are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_deltas_no_delete BEFORE DELETE ON topic_deltas BEGIN
                    SELECT RAISE(ABORT, 'topic deltas are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_assignments_no_update BEFORE UPDATE ON topic_assignments BEGIN
                    SELECT RAISE(ABORT, 'topic assignments are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_assignments_no_delete BEFORE DELETE ON topic_assignments BEGIN
                    SELECT RAISE(ABORT, 'topic assignments are append-only'); END;
                """)
                try recordMigrationRow(55, "simigo-topic-chain-v55")
            }
        }

        if try schemaVersion() < 56 {
            try transaction {
                // `lane` splits model and mechanical lanes: mechanical makes zero model
                // calls, so it cannot share one model value with the model lane.
                // `source_route` stores this answer's model id, copied from the session
                // row's model column. Rows without it stay NULL: do not fabricate
                // what cannot be recovered. No `local:` / `cloud:` prefix is added:
                // cloud is model name, local is org/name, and presence of `/` is the
                // routing criterion. Prefix rows stay as-is; append, never rewrite.
                if try !columnExists("turn_digests", "lane") {
                    try rawExec("ALTER TABLE turn_digests ADD COLUMN lane TEXT;")
                }
                if try !columnExists("turn_digests", "source_route") {
                    try rawExec("ALTER TABLE turn_digests ADD COLUMN source_route TEXT;")
                }
                try recordMigrationRow(56, "simigo-turn-digest-attribution-v56")
            }
        }

        if try schemaVersion() < 57 {
            try transaction {
                if try !columnExists("chat_turn_ledger", "question_sha256") {
                    try rawExec("ALTER TABLE chat_turn_ledger ADD COLUMN question_sha256 TEXT;")
                }
                try rawExec("""
                    CREATE UNIQUE INDEX IF NOT EXISTS idx_chat_turn_ledger_request
                        ON chat_turn_ledger(session_id, request_id);
                    CREATE TABLE IF NOT EXISTS turn_dispositions (
                        session_id TEXT NOT NULL,
                        request_id TEXT NOT NULL,
                        source_turn_index INTEGER,
                        canonical_turn_index INTEGER,
                        disposition TEXT NOT NULL,
                        basis TEXT NOT NULL,
                        evidence TEXT,
                        created_at TEXT NOT NULL,
                        PRIMARY KEY(session_id, request_id)
                    );
                    """)
                let polluted: [(String, Int, Int)] = [
                    ("codex-01a1a22a-f985-7d20-b5ff-5df099f73d06", 31256, 31257),
                    ("codex-01a1b5b1-a9a6-75a1-b47f-091f8f6daa05", 1209617, 1209689),
                    ("codex-01a1dbc5-feb8-7851-b8b8-9ffff000d986", 20261116, 20261134),
                ]
                let timestamp = Self.stamp(Date())
                for (sessionID, first, last) in polluted {
                    try execBinding("""
                    INSERT OR IGNORE INTO turn_dispositions(
                        session_id, request_id, source_turn_index,
                        disposition, basis, evidence, created_at)
                    SELECT session_id, request_id, turn_index,
                           'legacy_turn_index', 'client_supplied_turn_index',
                           'v57 preserve history and exclude from active statistics',
                           ?
                      FROM chat_turn_ledger
                     WHERE session_id=? AND turn_index BETWEEN ? AND ?;
                    """) { stmt in
                        try bind(stmt, 1, timestamp)
                        try bind(stmt, 2, sessionID)
                        try bind(stmt, 3, Int64(first))
                        try bind(stmt, 4, Int64(last))
                    }
                }
                try recordMigrationRow(57, "simigo-server-turn-settlement-v57")
            }
        }

        if try schemaVersion() < 58 {
            try transaction {
                // The settlement payload's JSON wrapper enters the search projection; the
                // same fact body, another content-addressed is_objects row, does not.
                // insertNativeSettlementRows registers new settlements by same rule;
                // projection is derived; backfill adds and rewrites no object bytes.
                _ = try backfillSettlementFactBodies()
                try recordMigrationRow(58, "simigo-settlement-fact-body-v58")
            }
        }

        if try schemaVersion() < 59 {
            try transaction {
                // `project_notes` body is absent from search projection, so a brief or
                // status write cannot be found in `is_search`: the judgment is written
                // but cannot be read back. Entries are backfilled; new ones register by
                // payload trigger; projection derived, changes no object bytes or note
                try rawExec(ESISDatabase.projectNoteSearchProjectionV59)
                try recordMigrationRow(59, "simigo-project-note-search-v59")
            }
        }

        if try schemaVersion() < 60 {
            try transaction {
                // Element-key digest: one row per assistant/tool element, keyed by
                // sha256(role + 0x1e + sha256(text)). Identical element bytes on each
                // resend keeps key and digest unchanged; replacement rewrites no prefix
                //
                // Why not a question key: tool-leg bytes do not fold into a question, so
                // covered can never catch ledger. Element keys keep ledger and digest
                // one-to-one, so the gap is zero by construction.
                //
                // Only the digest is stored; source text remains in chat_messages and
                // client array. Dropping table rolls back all and leaves ES/IS intact.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS element_digests(
                    session_id TEXT NOT NULL,
                    element_key TEXT NOT NULL,
                    role TEXT NOT NULL,
                    text_sha256 TEXT NOT NULL,
                    digest TEXT NOT NULL,
                    bytes_in INTEGER NOT NULL,
                    bytes_out INTEGER NOT NULL,
                    lane TEXT NOT NULL DEFAULT 'mechanical',
                    created_at TEXT NOT NULL,
                    PRIMARY KEY(session_id, element_key)
                );
                CREATE INDEX IF NOT EXISTS element_digests_text
                    ON element_digests(session_id, text_sha256);
                """)
                try recordMigrationRow(60, "simigo-element-digests-v60")
            }
        }

        if try schemaVersion() < 61 {
            // Shape probe rows live in the database: the tool layer otherwise has no
            // home. Ledger, digest, and settlement have tables, but tool elements live
            // only in request arrays; `chat_messages` has only user/assistant roles.
            // A table beside other records makes evidence queryable with one SQL
            // statement, without a second tool.
            try transaction {
                try rawExec( """
                CREATE TABLE IF NOT EXISTS prompt_shapes(
                    shape_id INTEGER PRIMARY KEY AUTOINCREMENT,
                    session_id TEXT NOT NULL,
                    recorded_at TEXT NOT NULL,
                    model TEXT,
                    window_tokens INTEGER,
                    messages INTEGER NOT NULL,
                    chars INTEGER NOT NULL,
                    live_elements INTEGER NOT NULL,
                    known_elements INTEGER NOT NULL,
                    dropped INTEGER NOT NULL,
                    replaced INTEGER NOT NULL,
                    prev_missing INTEGER,
                    prev_live INTEGER,
                    reset INTEGER NOT NULL DEFAULT 0,
                    first_user TEXT,
                    window_start INTEGER,
                    window_end INTEGER,
                    items_json TEXT NOT NULL,
                    roles_json TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS prompt_shapes_session
                    ON prompt_shapes(session_id, recorded_at);
                """)
                try rawExec( """
                CREATE VIEW IF NOT EXISTS prompt_shape_view AS
                SELECT session_id, recorded_at, model, window_tokens, messages, chars,
                       CASE WHEN window_tokens > 0
                            THEN round(chars * 100.0 / (window_tokens * 2.0), 3)
                            ELSE NULL END AS fill_pct,
                       live_elements, replaced, dropped, prev_missing, reset, first_user
                FROM prompt_shapes ORDER BY recorded_at;
                """)
                try recordMigrationRow(61, "simigo-prompt-shapes-v61")
            }
        }

        if try schemaVersion() < 62 {
            // A leg (tool call or tool result) needs identity in the volatile table.
            //
            // A table of folded items alone cannot answer which leg entered a request
            // or which call it belongs to. Leg identity is `call_id` + `name`: a
            // `tool_call` and its `tool_result` match by `call_id`, and the result
            // body's sha is the object the dependency edge points to. These columns
            // fit the same volatile table; dropping it remains a full rollback.
            try transaction {
                for (column, type) in [
                    ("call_id", "TEXT"), ("name", "TEXT"), ("kind", "TEXT"),
                ] where try !columnExists("element_digests", column) {
                    try rawExec(
                        "ALTER TABLE element_digests ADD COLUMN \(column) \(type);")
                }
                try recordMigrationRow(62, "simigo-element-leg-identity-v62")
            }
        }

        if try schemaVersion() < 63 {
            // Two correlated subqueries in the search projection lack indexes.
            //
            // `forEachSearchableObjectRow`'s SELECT has two row-evaluated subqueries:
            // the object's latest judgment, `MAX(q.rowid) WHERE q.object_id=?`, and
            // whether it is superseded, `EXISTS(... WHERE q.supersedes=?)`. With only
            // `(kind, recorded_at)` on `project_notes`, both degrade to a full scan per
            // row. The planner then abandons FTS for `SCAN o`, so the same SQL reads
            // every object row instead of using the index. The indexes keep the output
            // identical while removing that scan.
            try transaction {
                try rawExec("""
                CREATE INDEX IF NOT EXISTS idx_project_notes_object
                    ON project_notes(object_id);
                CREATE INDEX IF NOT EXISTS idx_project_notes_supersedes
                    ON project_notes(supersedes);
                """)
                try recordMigrationRow(63, "simigo-project-notes-lookup-indexes-v63")
            }
        }

        if try schemaVersion() < 64 {
            // Turn-semantics labels and topic-scope clarification do not get a separate
            // topic identity table: main's `topic_chains` is itself genesis, with
            // `defining_paragraph_object_id` is content-addressed, with an immutable
            // trigger. Topic chains receive genesis; attribution goes only through the
            // mainline `topic_assignments`. Two side tables attach to `topic_chains`.
            //
            // `suggested_topic_id` is the brief segmentation key: consecutive turns in
            // one topic forms one subitem; not every digest row creates a brief. It is
            // not attribution, hence no foreign key; `topic_assignments` decides that.
            try transaction {
                try rawExec("""
                CREATE TABLE IF NOT EXISTS topic_scope_clarification(
                    clarification_id TEXT PRIMARY KEY,
                    topic_id TEXT NOT NULL REFERENCES topic_chains(topic_id),
                    clarification TEXT NOT NULL,
                    source_refs_json TEXT NOT NULL,
                    created_at TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS turn_semantics(
                    turn_ref TEXT PRIMARY KEY,
                    approximate_semantics TEXT NOT NULL,
                    context_refs_json TEXT NOT NULL,
                    suggested_topic_id TEXT
                );
                CREATE INDEX IF NOT EXISTS idx_topic_scope_clarification_topic
                    ON topic_scope_clarification(topic_id, created_at, clarification_id);
                CREATE TRIGGER IF NOT EXISTS topic_scope_clarification_no_update
                BEFORE UPDATE ON topic_scope_clarification BEGIN
                    SELECT RAISE(ABORT, 'topic scope clarification is append-only');
                END;
                CREATE TRIGGER IF NOT EXISTS topic_scope_clarification_no_delete
                BEFORE DELETE ON topic_scope_clarification BEGIN
                    SELECT RAISE(ABORT, 'topic scope clarification is append-only');
                END;
                CREATE TRIGGER IF NOT EXISTS turn_semantics_no_update BEFORE UPDATE ON turn_semantics BEGIN
                    SELECT RAISE(ABORT, 'turn semantics are immutable');
                END;
                CREATE TRIGGER IF NOT EXISTS turn_semantics_no_delete BEFORE DELETE ON turn_semantics BEGIN
                    SELECT RAISE(ABORT, 'turn semantics are immutable');
                END;
                """)
                try recordMigrationRow(64, "simigo-turn-semantics-v64")
            }
        }

        if try schemaVersion() < 65 {
            // Per-turn accounting of what a digest kept from the turn it replaced.
            //
            // This is SimiGo's own ledger, not a prompt: the numbers come from bytes
            // the host already holds (the settled question+answer and the digest
            // text), so no model is asked to judge its own recall and the wire is
            // untouched. `anchor_*` counts verbatim fact tokens (codes, versions,
            // quantities) in the turn versus those the digest still says — the
            // density claim becomes a division instead of a belief.
            //
            // Keyed by (session_id, turn_index) like turn_digests, deliberately
            // WITHOUT model: cloud models must share one history, so a model name
            // may never segment the record. `model` stays provenance for cost.
            // No foreign key: this is derived, rebuildable, and must not block or
            // cascade with digest repair.
            try transaction {
                try rawExec("""
                CREATE TABLE IF NOT EXISTS turn_memory(
                    session_id TEXT NOT NULL,
                    turn_index INTEGER NOT NULL,
                    raw_chars INTEGER NOT NULL,
                    digest_chars INTEGER NOT NULL,
                    anchor_total INTEGER NOT NULL,
                    anchor_kept INTEGER NOT NULL,
                    lane TEXT,
                    model TEXT,
                    updated_at TEXT NOT NULL,
                    PRIMARY KEY(session_id, turn_index)
                );
                """)
                try recordMigrationRow(65, "simigo-turn-memory-v65")
            }
        }

        if try schemaVersion() < 66 {
            // A judgement is a base plus increments, not a new full text each time.
            //
            // `project_notes` already keeps every version, but a version that
            // restates the whole judgement makes the "increment" unknowable: the
            // store then holds N copies and no way to say what changed between
            // them. `append=1` marks a row whose claim is ONLY the increment; the
            // row it points at through `supersedes` is the previous state, and the
            // reader composes base + increments in order. Existing rows default to
            // 0 and therefore keep their meaning exactly.
            //
            // This is a description, not a gate: a full-text rewrite still writes,
            // it is only reported as a rewrite (increment share over one half).
            try transaction {
                // A replayed step (version register rolled back while the physical
                // schema survived) must not try to add the column twice.
                if try !columnExists("project_notes", "append") {
                    try rawExec("""
                    ALTER TABLE project_notes ADD COLUMN append INTEGER NOT NULL DEFAULT 0;
                    """)
                }
                try recordMigrationRow(66, "simigo-project-note-append-v66")
            }
        }

        if try schemaVersion() < 67 {
            // A shape belongs to the agent, not to the request. The first request
            // from a new agent already carries sys/tools/user; every later request
            // re-serializes the same array, so the table grew with the square of one
            // session's length. One row per agent is the whole reading.
            //
            try transaction {
                if try !columnExists("prompt_shapes", "agent_id") {
                    try rawExec("""
                    ALTER TABLE prompt_shapes ADD COLUMN agent_id TEXT;
                    """)
                }
                try rawExec("""
                CREATE UNIQUE INDEX IF NOT EXISTS prompt_shapes_agent
                    ON prompt_shapes(agent_id);
                """)
                try recordMigrationRow(67, "simigo-prompt-shape-agent-v67")
            }
        }

        // A row with no agent key cannot be overwritten by `INSERT OR IGNORE`, so
        // it is unreachable residue — left by any store written before the column
        // existed, including one an intermediate build already migrated. Idempotent
        // and empty on a store that never had one; the freelist trigger below
        // reclaims the pages on the same open.
        // Not on a read-only open: a diagnostic connection must not write.
        if !readOnly {
            try rawExec("DELETE FROM prompt_shapes WHERE agent_id IS NULL;")
        }

        // Freed pages are not returned to the filesystem automatically, so the freelist
        // can grow large; check its size on open and VACUUM above a threshold.
        //
        // The trigger must be actual freelist state, not a one-time migration step:
        // VACUUM can fail when another connection holds the database, and the
        // migration may already have committed. Failure must not block launch;
        // retry on the next open.
        let freedPages: Int = try {
            let stmt = try prepare("PRAGMA freelist_count;")
            defer { sqlite3_finalize(stmt) }
            return try stepRowOrDone(stmt) ? Int(sqlite3_column_int64(stmt, 0)) : 0
        }()
        // 400 pages (~1.6 MB) is the threshold: shortening the query column frees
        // 783 pages in practice, while a 2000-page threshold would never trigger
        // and leave the file oversized. Below 400 pages a full rewrite is not worth it.
        // Diagnostics open read-only: they must neither rewrite the store nor
        // leave a maintenance verdict behind.
        if freedPages > 400, !readOnly {
            do {
                try Self.vacuumViaMaintenanceConnection(at: url)
                clearVacuumFailure()
            } catch {
                recordVacuumFailure(freedPages: freedPages, error: "\(error)")
            }
        }

        // A store that is *behind* the declared head is an authoring bug: a gate
        // was written but never reached, and every later request would read a
        // shape the code does not expect. Keep that loud.
        //
        // A store that is *ahead* of the declared head is not a bug — it is the
        // older binary meeting a newer file. Rollbacks are routine, and the
        // newer tables are ones the older binary never reads. Failing here makes
        // every turn answer 503 information_space_unavailable. Serve what this
        // binary knows; the columns it needs are still there.
        let head = try schemaVersion()
        if head > Self.currentSchemaVersion {
            FileHandle.standardError.write(Data(
                ("[ESIS] migration head \(head) is ahead of declared "
                 + "\(Self.currentSchemaVersion); serving the older shape\n")
                    .utf8))
            return
        }
        guard head == Self.currentSchemaVersion else {
            throw DatabaseError.sql(
                "migration head \(head) != declared \(Self.currentSchemaVersion)")
        }
    }

    /// The version `runMigrations` brings a store to.
    public static let currentSchemaVersion = 67

    /// Backfill one stable dependency identity for every legacy indexed file.
    /// Existing path-keyed bindings and dependency entries are retained.
    private func backfillExternalSourceDependenciesV50() throws {
        let stmt = try prepare("""
        SELECT root_id, relative_path, content_digest,
               COALESCE(indexed_at, CURRENT_TIMESTAMP)
          FROM external_files ORDER BY file_id;
        """)
        defer { sqlite3_finalize(stmt) }
        var rows: [(rootID: String, relativePath: String, contentDigest: String?, createdAt: String)] = []
        while try stepRowOrDone(stmt) {
            rows.append((
                sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
                sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
                sqlite3_column_text(stmt, 2).map { String(cString: $0) },
                sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? Self.stamp(Date())))
        }
        for row in rows {
            // A replayed v50 step (version register rolled back while the
            // physical schema survived) must not mint a second identity for a
            // location that already carries one.
            let attached = try prepare("""
            SELECT 1 FROM external_source_location_events
             WHERE root_id=? AND relative_path=? AND action='attach' LIMIT 1;
            """)
            defer { sqlite3_finalize(attached) }
            try bind(attached, 1, row.rootID)
            try bind(attached, 2, row.relativePath)
            if try stepRowOrDone(attached) { continue }
            let dependencyID = UUID().uuidString.lowercased()
            try execBinding("""
            INSERT INTO external_source_dependencies(dependency_id, created_at)
            VALUES(?,?);
            """) { insert in
                try bind(insert, 1, dependencyID)
                try bind(insert, 2, row.createdAt)
            }
            try appendExternalSourceLocationEventInTransaction(
                dependencyID: dependencyID, rootID: row.rootID,
                relativePath: row.relativePath, contentDigest: row.contentDigest,
                action: "attach", reason: "schema-v50-path-backfill")
            if let digest = row.contentDigest {
                let valueAddress = try ensureObject(Data(digest.utf8))
                _ = try appendDependencyInTransaction(
                    dependencyID: dependencyID,
                    contentAddress: valueAddress,
                    reason: "schema-v50-source-revision-backfill")
            }
        }
    }

    /// Last VACUUM failure, if the previous attempt left one behind.
    ///
    /// Two releases in a row hit this: v28/v29 freed 38,732 pages but the
    /// threshold was 2,000 pages *of freelist at open* and the migration that
    /// freed them committed before the threshold was ever consulted; v30 freed
    /// 772 pages, crossed the new threshold, and then the VACUUM itself lost a
    /// race with another connection. Both times `try?` swallowed it, the file
    /// stayed at its old size, and the only way to notice was comparing
    /// `freelist_count` by hand. A silent failure to reclaim space is not a
    /// detail — it is the difference between a store that shrinks and one that
    /// never does.
    public var lastVacuumFailure: String? {
        guard let data = try? Data(contentsOf: maintenanceURL),
            let raw = try? JSONSerialization.jsonObject(with: data),
            let object = raw as? [String: Any],
            let reason = object["reason"] as? String
        else { return nil }
        let at = object["at"] as? String ?? "unknown time"
        let pages = object["freedPages"] as? Int ?? 0
        return "\(at) VACUUM failed, \(pages) pages unreclaimed: \(reason)"
    }

    /// Sits next to the store it describes, so a copy of the directory keeps
    /// the diagnosis with the data.
    private var maintenanceURL: URL {
        url.deletingLastPathComponent().appendingPathComponent("simigo.maintenance.json")
    }

    /// VACUUM cannot run on the product connection: its SQLITE_OPEN_NOFOLLOW
    /// hardening makes the system SQLite's vacuum temp open fail with
    /// CANTOPEN(14). A short-lived maintenance connection without NOFOLLOW
    /// carries only this statement; product connections keep the hardening.
    /// Lock contention still reports BUSY and retries at the next open.
    private static func vacuumViaMaintenanceConnection(at url: URL) throws {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(
            canonicalLeafPath(for: url), &db,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil
        )
        guard rc == SQLITE_OK, let db else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let db { sqlite3_close_v2(db) }
            throw DatabaseError.cannotOpen(msg)
        }
        defer { sqlite3_close_v2(db) }
        try rawExec(db, "PRAGMA busy_timeout = 5000;")
        try rawExec(db, "VACUUM;")
    }

    private func recordVacuumFailure(freedPages: Int, error: String) {
        let payload: [String: Any] = [
            "at": ISO8601DateFormatter().string(from: Date()),
            "freedPages": freedPages,
            "reason": error,
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload, options: [.sortedKeys])
        else { return }
        try? data.write(to: maintenanceURL, options: .atomic)
    }

    private func clearVacuumFailure() {
        try? FileManager.default.removeItem(at: maintenanceURL)
    }

    func columnExists(_ table: String, _ column: String) throws -> Bool {
        let stmt = try prepare("PRAGMA table_info(\(table));")
        defer { sqlite3_finalize(stmt) }
        while try stepRowOrDone(stmt) {
            if let c = sqlite3_column_text(stmt, 1), String(cString: c) == column {
                return true
            }
        }
        return false
    }

    /// Table presence check for external auxiliary tables (e.g. `space_turns`):
    /// a fresh database lacks them, but status and room maintenance must still work.
    func tableExists(_ table: String) throws -> Bool {
        let stmt = try prepare("PRAGMA table_info(\(table));")
        defer { sqlite3_finalize(stmt) }
        return try stepRowOrDone(stmt)
    }

    // MARK: - Information-Space physical carrier

    /// Hash-verified immutable object. `object_id` is the lowercase SHA-256 of
    /// `content`; the database is only a carrier, so it never reinterprets the
    /// bytes.
    public struct CarrierObject: Equatable, Sendable {
        public let objectID: String
        public let byteSize: Int
        public let content: Data
        public let createdOrder: Int
    }

    public struct CarrierReport: Equatable, Sendable {
        public let schemaVersion: Int
        public let objectCount: Int
        public let objectBytes: Int64
        public let indexEntries: Int
        public let dependencyEntries: Int
        public let unaddressedFileContents: Int
        public let unaddressedChatMessages: Int
        public let unaddressedRetrievalResults: Int
        public let unaddressedSettlements: Int
        public let settlementSummaries: Int
        public let danglingReferences: Int
        public let corruptObjects: Int
        public let inlineLegacyPayloads: Int
        public let deepVerified: Bool
        /// Row count for spaces (user-assigned categories).
        public let spaces: Int
        /// Dependency intervals: closed/open spans and adjacent-version timeline gaps.
        /// Gap count must be 0; nonzero means a version was born before its predecessor.
        public let dependencyIntervalsClosed: Int
        public let dependencyIntervalsOpen: Int
        public let dependencyIntervalBreaks: Int
        /// Turn summary coverage: written summaries and backfillable turns lacking one.
        public let turnDigests: Int
        public let turnsWithoutDigest: Int
        /// Set when the last startup VACUUM failed and the space it would have
        /// reclaimed is still on disk. Nil when the last attempt succeeded or
        /// was not needed.
        public let vacuumFailure: String?
    }

    public enum IndexResolutionPolicy: Sendable {
        /// First matching entry, per the Lab design for ordinary SRS identities.
        case first
        /// Last matching entry, for mutable product identities (file/demand/...).
        case last
    }

    public struct IndexEntry: Equatable, Sendable {
        public let appendOrder: Int
        public let identity: String
        public let objectID: String
        public let recordedAt: String
    }

    public struct DependencyEntry: Equatable, Sendable {
        public let appendOrder: Int
        public let dependencyID: String
        public let contentAddress: String
        public let revision: Int
        public let reason: String
        public let recordedAt: String
    }

    /// Write bytes once and return their content address. Re-writing identical
    /// bytes is a verified no-op; a hash collision with different bytes fails
    /// closed.
    @discardableResult
    public func writeObject(_ data: Data) throws -> String {
        var objectID = ""
        try transaction {
            objectID = try ensureObject(data)
        }
        return objectID
    }

    /// Read an object and verify that its bytes still hash to its address.
    public func readObject(_ objectID: String) throws -> Data {
        let stmt = try prepare("SELECT byte_size, content FROM is_objects WHERE object_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, objectID)
        guard try stepRowOrDone(stmt) else {
            throw DatabaseError.sql("readObject: missing object \(objectID)")
        }
        let size = Int(sqlite3_column_int64(stmt, 0))
        let bytes = Int(sqlite3_column_bytes(stmt, 1))
        let data: Data
        if let base = sqlite3_column_blob(stmt, 1), bytes > 0 {
            data = Data(bytes: base, count: bytes)
        } else {
            data = Data()
        }
        guard data.count == size, NativeSHA256.hexDigest(data) == objectID else {
            throw DatabaseError.sql("readObject: byte/address mismatch for \(objectID)")
        }
        return data
    }

    public func objectRow(_ objectID: String) throws -> CarrierObject? {
        let stmt = try prepare("""
        SELECT object_id, byte_size, content, created_order FROM is_objects WHERE object_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, objectID)
        guard try stepRowOrDone(stmt) else { return nil }
        let bytes = Int(sqlite3_column_bytes(stmt, 2))
        let data: Data
        if let base = sqlite3_column_blob(stmt, 2), bytes > 0 {
            data = Data(bytes: base, count: bytes)
        } else {
            data = Data()
        }
        return CarrierObject(
            objectID: sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            byteSize: Int(sqlite3_column_int64(stmt, 1)),
            content: data,
            createdOrder: Int(sqlite3_column_int64(stmt, 3)))
    }

    /// `true` only when the stored bytes still hash to their address. A missing
    /// or corrupt object is `false`, never an empty success.
    /// Verify an object without confusing storage execution failures with corruption.
    /// Missing or byte/address-mismatched objects are a negative verdict; SQLite
    /// prepare/bind/step failures remain typed errors for the caller.
    public func verifyObject(_ objectID: String) throws -> Bool {
        do {
            _ = try readObject(objectID)
            return true
        } catch let error as DatabaseError {
            if case .executionFailure = error { throw error }
            return false
        } catch {
            return false
        }
    }

    /// Append an identity → object entry. History is never overwritten; callers
    /// choose first/last resolution when reading.
    @discardableResult
    public func appendIndexEntry(identity: String, objectID: String) throws -> Int {
        var order = 0
        try transaction {
            order = try appendIndexEntryInTransaction(identity: identity, objectID: objectID)
        }
        return order
    }

    /// Resolve an identity from the append-only index.
    public func resolveIndexIdentity(
        _ identity: String, policy: IndexResolutionPolicy = .last
    ) throws -> IndexEntry? {
        let direction = policy == .first ? "ASC" : "DESC"
        let stmt = try prepare("""
        SELECT append_order, srs_identity, record_object, recorded_at
        FROM is_index_entries WHERE srs_identity=?
        ORDER BY append_order \(direction) LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, identity)
        guard try stepRowOrDone(stmt) else { return nil }
        return IndexEntry(
            appendOrder: Int(sqlite3_column_int64(stmt, 0)),
            identity: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
            objectID: sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "",
            recordedAt: sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "")
    }

    // MARK: - Dependency intervals (two clocks)

    /// One validity span of a dependency.
    ///
    /// `validFrom/validTo` are world time: when these bytes are true.
    /// `knownFrom/knownTo` are record time: when ES believes so. Keep them separate
    /// because a file may change earlier and be discovered later; one clock overlaps.
    public struct DependencyInterval: Equatable, Sendable {
        public let dependencyID: String
        public let contentAddress: String
        public let validFrom: String
        public let validTo: String?
        public let knownFrom: String
        public let knownTo: String?
        /// `false`: validFrom has no source time and falls back to ES time.
        public let validFromIsSourceTime: Bool
    }

    public func dependencyIntervals(dependencyID: String) throws -> [DependencyInterval] {
        let stmt = try prepare("""
        SELECT dependency_id, content_address, valid_from, valid_to,
               known_from, known_to, valid_from_source
          FROM is_dependency_intervals
         WHERE dependency_id=? ORDER BY revision;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, dependencyID)
        var rows: [DependencyInterval] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            rows.append(DependencyInterval(
                dependencyID: text(0),
                contentAddress: text(1),
                validFrom: text(2),
                validTo: sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : text(3),
                knownFrom: text(4),
                knownTo: sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : text(5),
                validFromIsSourceTime: text(6) == "source-time"))
        }
        return rows
    }

    /// Address true at a world-time instant; `nil` if no version is recorded then.
    ///
    /// Compare numerically, not textually: timestamps are `%.17g`
    /// (`date.timeIntervalSinceReferenceDate`); text order fails for negatives and >1e9
    public func dependencyAddress(dependencyID: String, validAt date: Date) throws -> String? {
        let moment = Self.stamp(date)
        let stmt = try prepare("""
        SELECT content_address FROM is_dependency_intervals
         WHERE dependency_id=?
           AND CAST(valid_from AS REAL) <= CAST(? AS REAL)
           AND (valid_to IS NULL OR CAST(valid_to AS REAL) > CAST(? AS REAL))
         ORDER BY CAST(valid_from AS REAL) DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, dependencyID)
        try bind(stmt, 2, moment)
        try bind(stmt, 3, moment)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    // MARK: - C-stage failure audit (append-only)

    /// Best-effort terminal audit write for one execution attempt.
    ///
    /// Never throws and never overwrites: owner audit keys retain the historical
    /// `c-failure-audit:<execution_id>` identity; external clients use a distinct
    /// top-level prefix plus their bearer digest. A duplicate or storage failure
    /// is reported without changing the caller's terminal result.
    public func recordFailureAudit(_ event: FailureAudit.Event) -> FailureAudit.WriteResult {
        let data: Data
        do {
            data = try FailureAudit.encoded(event)
        } catch {
            return FailureAudit.WriteResult(
                auditPersisted: false, objectID: nil, failureClass: "unrepresentable_event")
        }
        let identity = FailureAudit.identity(
            executionID: event.executionID,
            clientIdentityID: event.clientIdentityID)
        do {
            return try transactionResult {
                if try resolveIndexIdentity(identity, policy: .first) != nil {
                    return FailureAudit.WriteResult(
                        auditPersisted: false, objectID: nil, failureClass: "duplicate_execution_id")
                }
                let objectID = try ensureObject(data)
                _ = try appendIndexEntryInTransaction(identity: identity, objectID: objectID)
                return FailureAudit.WriteResult(
                    auditPersisted: true, objectID: objectID, failureClass: nil)
            }
        } catch {
            return FailureAudit.WriteResult(
                auditPersisted: false, objectID: nil, failureClass: "storage_failure")
        }
    }

    /// Read back the audit record for an execution attempt, verifying both the
    /// stored bytes and the record's own schema.
    public func failureAudit(
        executionID: String,
        clientIdentityID: String = ESISDatabase.ownerNamespace
    ) -> FailureAudit.Event? {
        guard let entry = try? resolveIndexIdentity(
            FailureAudit.identity(
                executionID: executionID, clientIdentityID: clientIdentityID),
            policy: .first),
            let data = try? readObject(entry.objectID) else { return nil }
        return try? FailureAudit.decode(data)
    }

    /// Every audit entry ever appended for this execution id, oldest first.
    public func failureAuditHistory(
        executionID: String,
        clientIdentityID: String = ESISDatabase.ownerNamespace
    ) throws -> [IndexEntry] {
        let stmt = try prepare("""
        SELECT append_order, srs_identity, record_object, recorded_at
        FROM is_index_entries WHERE srs_identity=? ORDER BY append_order;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, FailureAudit.identity(
            executionID: executionID, clientIdentityID: clientIdentityID))
        var out: [IndexEntry] = []
        while try stepRowOrDone(stmt) {
            out.append(IndexEntry(
                appendOrder: Int(sqlite3_column_int64(stmt, 0)),
                identity: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
                objectID: sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "",
                recordedAt: sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""))
        }
        return out
    }

    /// Append the next explicit revision for a dependency identity.
    @discardableResult
    public func appendDependency(
        dependencyID: String, contentAddress: String, reason: String
    ) throws -> Int {
        var revision = 0
        try transaction {
            revision = try appendDependencyInTransaction(
                dependencyID: dependencyID, contentAddress: contentAddress, reason: reason)
        }
        return revision
    }

    /// Current dependency by LAST entry per dependency_id.
    public func currentDependency(_ dependencyID: String) throws -> DependencyEntry? {
        let history = try dependencyHistory(dependencyID)
        return history.last
    }

    /// Full append-only history for a dependency identity.
    public func dependencyHistory(_ dependencyID: String) throws -> [DependencyEntry] {
        let stmt = try prepare("""
        SELECT append_order, dependency_id, content_address, revision, reason, recorded_at
        FROM is_dependency_entries WHERE dependency_id=? ORDER BY append_order;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, dependencyID)
        var out: [DependencyEntry] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            out.append(DependencyEntry(
                appendOrder: Int(sqlite3_column_int64(stmt, 0)),
                dependencyID: text(1), contentAddress: text(2),
                revision: Int(sqlite3_column_int64(stmt, 3)),
                reason: text(4), recordedAt: text(5)))
        }
        return out
    }

    /// Carrier health. `deepVerify` re-hashes every object; the cheap form only
    /// checks structural links and legacy inline residue.
    public func carrierReport(deepVerify: Bool = false) throws -> CarrierReport {
        var objectCount = 0, objectBytes: Int64 = 0
        let obj = try prepare("SELECT COUNT(*), COALESCE(SUM(byte_size),0) FROM is_objects;")
        defer { sqlite3_finalize(obj) }
        if try stepRowOrDone(obj) {
            objectCount = Int(sqlite3_column_int64(obj, 0))
            objectBytes = sqlite3_column_int64(obj, 1)
        }
        try reset(obj)

        var corrupt = 0
        if deepVerify {
            let all = try prepare("SELECT object_id FROM is_objects;")
            defer { sqlite3_finalize(all) }
            var ids: [String] = []
            while try stepRowOrDone(all) {
                guard let c = sqlite3_column_text(all, 0) else {
                    throw DatabaseError.sql("carrierReport: NULL object_id in object inventory")
                }
                ids.append(String(cString: c))
            }
            for id in ids {
                do {
                    _ = try readObject(id)
                } catch let error as DatabaseError {
                    if case .executionFailure = error { throw error }
                    corrupt += 1
                } catch {
                    corrupt += 1
                }
            }
        }

        func scalar(_ sql: String) throws -> Int {
            let stmt = try prepare(sql)
            defer { sqlite3_finalize(stmt) }
            return try stepRowOrDone(stmt) ? Int(sqlite3_column_int64(stmt, 0)) : 0
        }

        return CarrierReport(
            schemaVersion: try schemaVersion(),
            objectCount: objectCount,
            objectBytes: objectBytes,
            indexEntries: try scalar("SELECT COUNT(*) FROM is_index_entries;"),
            dependencyEntries: try scalar("SELECT COUNT(*) FROM is_dependency_entries;"),
            unaddressedFileContents: try scalar("""
                SELECT COUNT(*) FROM file_contents f
                WHERE f.object_id IS NULL
                  AND NOT EXISTS (
                    SELECT 1 FROM is_index_entries e
                    WHERE e.srs_identity =
                      'file:' || f.root_id || '/' || f.relative_path);
                """),
            unaddressedChatMessages: try scalar(
                "SELECT COUNT(*) FROM chat_messages WHERE content_object_id IS NULL;"),
            unaddressedRetrievalResults: try scalar(
                "SELECT COUNT(*) FROM retrieval_settlements WHERE result_object_id IS NULL;"),
            unaddressedSettlements: try scalar(
                "SELECT COUNT(*) FROM settlements WHERE payload_object_id IS NULL;"),
            settlementSummaries: try scalar(
                "SELECT COUNT(*) FROM settlement_summaries;"),
            danglingReferences: try scalar("""
                SELECT
                  (SELECT COUNT(*) FROM file_contents f LEFT JOIN is_objects o
                     ON o.object_id=f.object_id WHERE f.object_id IS NOT NULL AND o.object_id IS NULL)
                + (SELECT COUNT(*) FROM chat_messages c LEFT JOIN is_objects o
                     ON o.object_id=c.content_object_id
                   WHERE c.content_object_id IS NOT NULL AND o.object_id IS NULL)
                + (SELECT COUNT(*) FROM retrieval_settlements r LEFT JOIN is_objects o
                     ON o.object_id=r.result_object_id
                   WHERE r.result_object_id IS NOT NULL AND o.object_id IS NULL)
                + (SELECT COUNT(*) FROM settlements s LEFT JOIN is_objects o
                     ON o.object_id=s.payload_object_id
                   WHERE s.payload_object_id IS NOT NULL AND o.object_id IS NULL);
                """),
            corruptObjects: corrupt,
            inlineLegacyPayloads: try scalar("""
                SELECT (SELECT COUNT(*) FROM file_contents WHERE length(content)>0)
                     + (SELECT COUNT(*) FROM chat_messages WHERE length(content)>0)
                     + (SELECT COUNT(*) FROM retrieval_settlements WHERE length(result_json)>0)
                     + (SELECT COUNT(*) FROM settlements WHERE length(payload)>0);
                """),
            deepVerified: deepVerify,
            spaces: try scalar("SELECT COUNT(*) FROM spaces;"),
            dependencyIntervalsClosed: try scalar(
                "SELECT COUNT(*) FROM is_dependency_intervals WHERE valid_to IS NOT NULL;"),
            dependencyIntervalsOpen: try scalar(
                "SELECT COUNT(*) FROM is_dependency_intervals WHERE valid_to IS NULL;"),
            dependencyIntervalBreaks: try scalar("""
                SELECT COUNT(*) FROM is_dependency_intervals a
                  JOIN is_dependency_intervals b
                    ON b.dependency_id=a.dependency_id AND b.revision=a.revision+1
                 WHERE a.valid_to IS NOT b.valid_from;
                """),
            turnDigests: try scalar("SELECT COUNT(*) FROM turn_digests;"),
            turnsWithoutDigest: try scalar("""
                SELECT COUNT(*) FROM chat_turn_ledger l
                 WHERE \(Self.digestableTurnSourcePredicate)
                   AND NOT EXISTS (SELECT 1 FROM turn_digests d
                                    WHERE d.session_id=l.session_id
                                      AND d.turn_index=l.turn_index);
                """),
            vacuumFailure: lastVacuumFailure)
    }

    func ensureObject(_ data: Data) throws -> String {
        try ensureObjectWithStatus(data).id
    }

    func ensureObjectWithStatus(_ data: Data) throws -> (id: String, created: Bool) {
        let objectID = NativeSHA256.hexDigest(data)
        let existing = try prepare("SELECT byte_size, content FROM is_objects WHERE object_id=?;")
        defer { sqlite3_finalize(existing) }
        try bind(existing, 1, objectID)
        if try stepRowOrDone(existing) {
            let size = Int(sqlite3_column_int64(existing, 0))
            let bytes = Int(sqlite3_column_bytes(existing, 1))
            let stored: Data
            if let base = sqlite3_column_blob(existing, 1), bytes > 0 {
                stored = Data(bytes: base, count: bytes)
            } else {
                stored = Data()
            }
            guard size == data.count, stored == data else {
                throw DatabaseError.sql("object \(objectID) already exists with different bytes")
            }
            return (objectID, false)
        }
        let orderStmt = try prepare("SELECT COALESCE(MAX(created_order),0)+1 FROM is_objects;")
        defer { sqlite3_finalize(orderStmt) }
        let nextOrder: Int
        if try stepRowOrDone(orderStmt) {
            nextOrder = Int(sqlite3_column_int64(orderStmt, 0))
        } else {
            nextOrder = 1
        }
        try reset(orderStmt)
        try execBinding("""
        INSERT INTO is_objects(object_id, byte_size, content, created_order, created_at)
        VALUES(?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, objectID)
            try bind(stmt, 2, Int64(data.count))
            try bind(stmt, 3, data)
            try bind(stmt, 4, Int64(nextOrder))
            try bind(stmt, 5, Self.stamp(Date()))
        }
        return (objectID, true)
    }

    func appendIndexEntryInTransaction(identity: String, objectID: String) throws -> Int {
        try execBinding("""
        INSERT INTO is_index_entries(srs_identity, record_object, recorded_at)
        VALUES(?,?,?);
        """) { stmt in
            try bind(stmt, 1, identity)
            try bind(stmt, 2, objectID)
            try bind(stmt, 3, Self.stamp(Date()))
        }
        return Int(sqlite3_last_insert_rowid(handle))
    }

    func appendDependencyInTransaction(
        dependencyID: String, contentAddress: String, reason: String,
        sourceTime: String? = nil
    ) throws -> Int {
        let revisionStmt = try prepare("""
        SELECT COALESCE(MAX(revision),0)+1 FROM is_dependency_entries WHERE dependency_id=?;
        """)
        defer { sqlite3_finalize(revisionStmt) }
        try bind(revisionStmt, 1, dependencyID)
        let revision: Int
        if try stepRowOrDone(revisionStmt) {
            revision = Int(sqlite3_column_int64(revisionStmt, 0))
        } else {
            revision = 1
        }
        try reset(revisionStmt)
        try execBinding("""
        INSERT INTO is_dependency_entries(
            dependency_id, content_address, revision, reason, recorded_at, source_time)
        VALUES(?,?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, dependencyID)
            try bind(stmt, 2, contentAddress)
            try bind(stmt, 3, Int64(revision))
            try bind(stmt, 4, reason)
            try bind(stmt, 5, Self.stamp(Date()))
            try bind(stmt, 6, sourceTime)
        }
        return revision
    }

    /// Append a revision only when the value address differs from LAST.
    /// Re-observing an unchanged source item is a no-op, not a new revision.
    func appendDependencyIfChangedInTransaction(
        dependencyID: String, contentAddress: String, reason: String,
        sourceTime: String? = nil
    ) throws -> (revision: Int, changed: Bool) {
        if let current = try currentDependency(dependencyID),
           current.contentAddress == contentAddress {
            return (current.revision, false)
        }
        return (try appendDependencyInTransaction(
            dependencyID: dependencyID, contentAddress: contentAddress,
            reason: reason, sourceTime: sourceTime), true)
    }

    /// Record one real source-byte observation against the stable dependency.
    /// A changed address advances the dependency revision and updates its latest
    /// location snapshot; the old location/revision rows remain in history.
    func recordExternalSourceContentObservationInTransaction(
        dependencyID: String, rootID: String, relativePath: String,
        contentAddress: String, sourceDigest: String, reason: String,
        sourceTime: String? = nil
    ) throws -> (revision: Int, changed: Bool) {
        guard let current = try latestExternalSourceLocationForDependency(
            dependencyID: dependencyID),
              current.action == "attach",
              current.rootID == rootID,
              current.relativePath == relativePath else {
            throw DatabaseError.sql(
                "source observation does not match the dependency's current location")
        }
        if current.contentDigest == Optional(sourceDigest),
           let existing = try currentDependency(dependencyID) {
            return (existing.revision, false)
        }
        let result = try appendDependencyIfChangedInTransaction(
            dependencyID: dependencyID, contentAddress: contentAddress,
            reason: reason, sourceTime: sourceTime)
        if current.contentDigest != Optional(sourceDigest) {
            try appendExternalSourceLocationEventInTransaction(
                dependencyID: dependencyID, rootID: rootID,
                relativePath: relativePath, contentDigest: sourceDigest,
                action: "attach", reason: reason)
        }
        return result
    }

    /// One-time v8 backfill: move every inline IS payload into the object store,
    /// append its identity, and empty the legacy inline column. Runs inside the
    /// migration transaction; a failure rolls the whole v8 step back.
    private func backfillCarrierObjectsV8() throws {
        struct InlineFile {
            let root: String; let path: String; let content: String
        }
        var files: [InlineFile] = []
        let fileStmt = try prepare("""
        SELECT root_id, relative_path, content FROM file_contents WHERE object_id IS NULL;
        """)
        defer { sqlite3_finalize(fileStmt) }
        while try stepRowOrDone(fileStmt) {
            files.append(InlineFile(
                root: sqlite3_column_text(fileStmt, 0).map { String(cString: $0) } ?? "",
                path: sqlite3_column_text(fileStmt, 1).map { String(cString: $0) } ?? "",
                content: sqlite3_column_text(fileStmt, 2).map { String(cString: $0) } ?? ""))
        }
        try reset(fileStmt)
        for file in files {
            let objectID = try ensureObject(Data(file.content.utf8))
            try execBinding("""
            UPDATE file_contents SET object_id=?, content_sha256=?, content=''
            WHERE root_id=? AND relative_path=?;
            """) { stmt in
                try bind(stmt, 1, objectID)
                try bind(stmt, 2, objectID)
                try bind(stmt, 3, file.root)
                try bind(stmt, 4, file.path)
            }
            _ = try appendIndexEntryInTransaction(
                identity: "file:\(file.root)/\(file.path)", objectID: objectID)
            _ = try appendDependencyInTransaction(
                dependencyID: "file:\(file.root)/\(file.path)",
                contentAddress: objectID, reason: "v8-backfill")
            try execBinding("""
            UPDATE external_files SET content_digest=?
            WHERE root_id=? AND relative_path=?;
            """) { stmt in
                try bind(stmt, 1, objectID)
                try bind(stmt, 2, file.root)
                try bind(stmt, 3, file.path)
            }
        }

        struct InlineChat {
            let id: Int64; let session: String; let content: String
        }
        var chats: [InlineChat] = []
        let chatStmt = try prepare("""
        SELECT id, session_id, content FROM chat_messages WHERE content_object_id IS NULL;
        """)
        defer { sqlite3_finalize(chatStmt) }
        while try stepRowOrDone(chatStmt) {
            chats.append(InlineChat(
                id: sqlite3_column_int64(chatStmt, 0),
                session: sqlite3_column_text(chatStmt, 1).map { String(cString: $0) } ?? "",
                content: sqlite3_column_text(chatStmt, 2).map { String(cString: $0) } ?? ""))
        }
        try reset(chatStmt)
        for chat in chats {
            let objectID = try ensureObject(Data(chat.content.utf8))
            try execBinding("""
            UPDATE chat_messages SET content_object_id=?, content_sha256=?, content=''
            WHERE id=?;
            """) { stmt in
                try bind(stmt, 1, objectID)
                try bind(stmt, 2, objectID)
                try bind(stmt, 3, chat.id)
            }
            _ = try appendIndexEntryInTransaction(
                identity: "chat:\(chat.session)/\(chat.id)", objectID: objectID)
        }

        struct InlineRetrieval {
            let demandID: String; let resultJSON: String
        }
        var retrievals: [InlineRetrieval] = []
        let retrievalStmt = try prepare("""
        SELECT demand_id, result_json FROM retrieval_settlements WHERE result_object_id IS NULL;
        """)
        defer { sqlite3_finalize(retrievalStmt) }
        while try stepRowOrDone(retrievalStmt) {
            retrievals.append(InlineRetrieval(
                demandID: sqlite3_column_text(retrievalStmt, 0).map { String(cString: $0) } ?? "",
                resultJSON: sqlite3_column_text(retrievalStmt, 1).map { String(cString: $0) } ?? ""))
        }
        try reset(retrievalStmt)
        for retrieval in retrievals {
            let objectID = try ensureObject(Data(retrieval.resultJSON.utf8))
            try execBinding("""
            UPDATE retrieval_settlements SET result_object_id=?, result_sha256=?, result_json=''
            WHERE demand_id=?;
            """) { stmt in
                try bind(stmt, 1, objectID)
                try bind(stmt, 2, objectID)
                try bind(stmt, 3, retrieval.demandID)
            }
            _ = try appendIndexEntryInTransaction(
                identity: "demand:\(retrieval.demandID)", objectID: objectID)
        }

        struct InlineSettlement {
            let id: String; let payload: Data
        }
        var settlements: [InlineSettlement] = []
        let settlementStmt = try prepare("""
        SELECT settlement_id, payload FROM settlements WHERE payload_object_id IS NULL;
        """)
        defer { sqlite3_finalize(settlementStmt) }
        while try stepRowOrDone(settlementStmt) {
            let bytes = Int(sqlite3_column_bytes(settlementStmt, 1))
            let payload: Data
            if let base = sqlite3_column_blob(settlementStmt, 1), bytes > 0 {
                payload = Data(bytes: base, count: bytes)
            } else {
                payload = Data()
            }
            settlements.append(InlineSettlement(
                id: sqlite3_column_text(settlementStmt, 0).map { String(cString: $0) } ?? "",
                payload: payload))
        }
        try reset(settlementStmt)
        for settlement in settlements {
            let objectID = try ensureObject(settlement.payload)
            try execBinding("""
            UPDATE settlements SET payload_object_id=?, payload_digest=?, payload=X''
            WHERE settlement_id=?;
            """) { stmt in
                try bind(stmt, 1, objectID)
                try bind(stmt, 2, objectID)
                try bind(stmt, 3, settlement.id)
            }
            _ = try appendIndexEntryInTransaction(
                identity: "settlement:\(settlement.id)", objectID: objectID)
        }
    }

    private func recordMigrationRow(_ version: Int, _ checksum: String) throws {
        try execBinding("INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(?,?,?);") { stmt in
            try bind(stmt, 1, Int64(version))
            try bind(stmt, 2, Self.stamp( Date()))
            try bind(stmt, 3, checksum)
        }
    }

    // MARK: - Transaction helpers

    func rawExec(_ sql: String) throws {
        try ensureHandleOpen()
        try Self.rawExec(handle, sql)
    }
    private func begin(_ mode: String) throws {
        try ensureHandleOpen()
        try rawExec( "BEGIN \(mode);")
    }

    private func commit() throws {
        try ensureHandleOpen()
        try rawExec( "COMMIT;")
    }

    /// Roll back only while SQLite still reports an active transaction. Some
    /// failures (notably RAISE(ROLLBACK) triggers) have already rolled it back;
    /// a second ROLLBACK would then obscure the original statement error.
    private func rollback(after originalError: Error) -> Error {
        guard sqlite3_get_autocommit(handle) == 0 else {
            return originalError
        }

        beforeRollbackForTesting?(handle)
        var sqliteMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, "ROLLBACK;", nil, nil, &sqliteMessage)
        guard result != SQLITE_OK else {
            if let sqliteMessage { sqlite3_free(sqliteMessage) }
            return originalError
        }

        let rollbackMessage = sqliteMessage.map { String(cString: $0) }
            ?? String(cString: sqlite3_errmsg(handle))
        if let sqliteMessage { sqlite3_free(sqliteMessage) }
        let originalMessage = String(reflecting: originalError)
        let failure = Self.sqliteFailure(
            handle,
            resultCode: result,
            message: "ROLLBACK failed after transaction error [\(originalMessage)]: \(rollbackMessage)")
        retireHandleAfterRollbackFailure()
        return failure
    }

    /// Run the body inside a transaction; roll back and rethrow on any error.
    public func transaction(_ body: () throws -> Void) throws {
        try begin("IMMEDIATE")
        do {
            try body()
            try commit()
        } catch {
            throw rollback(after: error)
        }
    }

    /// Value-returning variant. The value is only produced after COMMIT
    /// succeeds, so callers cannot observe a result whose writes rolled back.
    public func transactionResult<T>(_ body: () throws -> T) throws -> T {
        try begin("IMMEDIATE")
        do {
            let value = try body()
            try commit()
            return value
        } catch {
            throw rollback(after: error)
        }
    }

    public func count(_ table: String) throws -> Int {
        // Table names are internal constants only, never user input.
        let stmt = try prepare("SELECT COUNT(*) FROM \(table);")
        defer { sqlite3_finalize(stmt) }
        guard try stepRowOrDone(stmt) else {
            throw DatabaseError.sql("count: SELECT COUNT(*) returned no row")
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    // MARK: - Statement binding helpers

    private static let transient: sqlite3_destructor_type? = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Advance a SELECT statement without confusing SQLITE_DONE with an
    /// execution failure. All row collections must consume through SQLITE_DONE.
    func stepRowOrDone(_ stmt: OpaquePointer) throws -> Bool {
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW { return true }
        if rc == SQLITE_DONE { return false }
        throw Self.sqliteFailure(handle, resultCode: rc)
    }

    /// Stop long InformationLoop SELECTs promptly when their caller is cancelled.
    /// The hook exists only to make the cancellation boundary deterministic in tests.
    func checkInformationScanCancellation() throws {
        beforeInformationScanRowForTesting?()
        if withUnsafeCurrentTask(body: { $0?.isCancelled ?? false }) {
            throw CancellationError()
        }
    }

    func prepare(_ sql: String) throws -> OpaquePointer {
        try ensureHandleOpen()
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            let message = String(cString: sqlite3_errmsg(handle))
            if let stmt { sqlite3_finalize(stmt) }
            throw Self.sqliteFailure(handle, resultCode: rc, message: message)
        }
        return prepared
    }

    private func checkStatementResult(_ resultCode: Int32, stmt: OpaquePointer) throws {
        guard resultCode == SQLITE_OK else {
            throw Self.sqliteFailure(sqlite3_db_handle(stmt), resultCode: resultCode)
        }
    }

    func bind(_ stmt: OpaquePointer, _ i: Int32, _ text: String) throws {
        try checkStatementResult(
            sqlite3_bind_text(stmt, i, text, -1, Self.transient), stmt: stmt)
    }
    func bind(_ stmt: OpaquePointer, _ i: Int32, _ value: Int64) throws {
        try checkStatementResult(sqlite3_bind_int64(stmt, i, value), stmt: stmt)
    }
    func bind(_ stmt: OpaquePointer, _ i: Int32, _ blob: Data) throws {
        guard blob.count <= Int(Int32.max) else {
            throw DatabaseError.executionFailure(
                primary: SQLITE_TOOBIG, extended: SQLITE_TOOBIG,
                message: "SQLite blob binding exceeds the Int32 byte limit")
        }
        let resultCode: Int32
        if blob.isEmpty {
            // sqlite3_bind_blob(nil, 0) binds NULL; a zero blob must stay NOT NULL.
            resultCode = sqlite3_bind_zeroblob(stmt, i, 0)
        } else {
            resultCode = blob.withUnsafeBytes {
                sqlite3_bind_blob(stmt, i, $0.baseAddress, Int32(blob.count), Self.transient)
            }
        }
        try checkStatementResult(resultCode, stmt: stmt)
    }
    func bindNull(_ stmt: OpaquePointer, _ i: Int32) throws {
        try checkStatementResult(sqlite3_bind_null(stmt, i), stmt: stmt)
    }
    func bind(_ stmt: OpaquePointer, _ i: Int32, _ optional: String?) throws {
        if let optional { try bind(stmt, i, optional) } else { try bindNull(stmt, i) }
    }
    func bind(_ stmt: OpaquePointer, _ i: Int32, _ optional: Int64?) throws {
        if let optional { try bind(stmt, i, optional) } else { try bindNull(stmt, i) }
    }
    func reset(_ stmt: OpaquePointer) throws {
        try checkStatementResult(sqlite3_reset(stmt), stmt: stmt)
    }

    /// Test seam for deterministic SQLite bind failures; not part of the public API.
    func setSQLiteLengthLimitForTesting(_ limit: Int32) -> Int32 {
        sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, limit)
    }

    /// Number of prepared statements still owned by this connection.
    func preparedStatementCountForTesting() -> Int {
        var count = 0
        var statement = sqlite3_next_stmt(handle, nil)
        while let current = statement {
            count += 1
            statement = sqlite3_next_stmt(handle, current)
        }
        return count
    }

    /// Run a single write statement with bindings applied by `apply` before the step.
    @discardableResult
    func execBinding(_ sql: String, _ apply: (OpaquePointer) throws -> Void) throws -> Int {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
try apply(stmt)
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE {
            let m = sqlite3_errmsg(handle).map { String(cString: $0) } ?? "step failed"
            throw Self.sqliteFailure(handle, resultCode: rc, message: m)
        }
        return Int(sqlite3_changes(handle))
    }

    // MARK: - Execution state write

    /// A child Execution State recorded in the SAME authoritative transaction as
    /// its settlement (continuation path). Fields mirror `recordExecutionState`.
    public struct ChildExecutionState: Sendable {
        public let id: String
        public let parentID: String?
        public let modelIdentity: String
        public let position: Int
        public let continuationID: String
        public let anchor: String
        public let createdAt: Date
        /// Durable continuation payload. A child state that survives a restart
        /// must carry the input its successor will resume from, otherwise the
        /// graph round-trips without the settlement it was created for.
        public let nextInput: String?
        public let prefixJSON: String?
        public let branchID: String?

        public init(id: String, parentID: String?, modelIdentity: String,
                    position: Int, continuationID: String, anchor: String,
                    createdAt: Date, nextInput: String? = nil,
                    prefixJSON: String? = nil, branchID: String? = nil) {
            self.id = id
            self.parentID = parentID
            self.modelIdentity = modelIdentity
            self.position = position
            self.continuationID = continuationID
            self.anchor = anchor
            self.createdAt = createdAt
            self.nextInput = nextInput
            self.prefixJSON = prefixJSON
            self.branchID = branchID
        }
    }

    private func executionStateBranchID(_ stateID: String) throws -> String? {
        let stmt = try prepare("SELECT branch_id FROM execution_states WHERE state_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    private func settlementExecutionStateBranchID(_ settlementID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT e.branch_id
          FROM settlements s
          JOIN execution_states e ON e.state_id=s.state_id
         WHERE s.settlement_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// Upsert an execution state into the authoritative store. Used by the app to
    /// mirror its execution graph into SQLite and to satisfy settlement FKs.
    public func recordExecutionState(id: String, parentID: String?, modelIdentity: String,
                                     tokenizerIdentity: String? = nil,
                                     graphManaged: Bool = true,
                                     position: Int, continuationID: String, anchor: String,
                                     lifecycle: String, createdAt: Date,
                                     continuityID: String? = nil,
                                     branchID: String? = nil,
                                     clientIdentityID: String? = ESISDatabase.ownerNamespace) throws {
        try insertExecutionStateRow(
            id: id, parentID: parentID, modelIdentity: modelIdentity,
            tokenizerIdentity: tokenizerIdentity, graphManaged: graphManaged,
            position: position, continuationID: continuationID, anchor: anchor,
            lifecycle: lifecycle, createdAt: createdAt,
            continuityID: continuityID, branchID: branchID,
            clientIdentityID: clientIdentityID)
    }

    /// Caller owns the transaction. Shared by the standalone upsert and the
    /// atomic child-state + settlement commit, so a continuation can create its
    /// child ES and settle it as one authoritative unit.
    ///
    /// `tokenizerIdentity` is written only by the insert that creates the row;
    /// the conflict update leaves any existing value (including NULL) untouched.
    /// `checkpoint_ids_json` follows the same rule, but always serializes: a
    /// state this writer creates owns an explicit empty list, never SQL NULL, and
    /// an existing list is left to the graph writer that owns it. `prefix_json`
    /// always serializes too, and an upsert that passes no prefix keeps the
    /// stored one.
    private func insertExecutionStateRow(id: String, parentID: String?, modelIdentity: String,
                                         tokenizerIdentity: String? = nil,
                                         graphManaged: Bool = true,
                                         position: Int, continuationID: String, anchor: String,
                                         lifecycle: String, createdAt: Date,
                                         nextInput: String? = nil,
                                         prefixJSON: String? = nil,
                                         checkpointIDsJSON: String? = nil,
                                         idempotencyKey: String? = nil,
                                         continuityID: String? = nil,
                                         branchID: String? = nil,
                                         clientIdentityID: String? = ESISDatabase.ownerNamespace) throws {
        guard Self.isValidExecutionLifecycle(lifecycle) else {
            throw DatabaseError.invalidExecutionLifecycle(lifecycle)
        }
        let normalizedBranch = branchID?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedBranch == nil || !(normalizedBranch?.isEmpty ?? true) else {
            throw DatabaseError.sql("execution state branch ID must not be empty")
        }
        let inheritedBranch = try parentID.flatMap { try executionStateBranchID($0) }
        let effectiveBranchID = normalizedBranch ?? inheritedBranch ?? id
        let changed = try execBinding("""
        INSERT INTO execution_states(state_id, parent_id, model_identity, position, continuation_id, anchor, lifecycle, created_at, next_input, prefix_json, checkpoint_ids_json, idempotency_key, tokenizer_identity, graph_managed, continuity_id, client_identity_id, branch_id)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(state_id) DO UPDATE SET
            parent_id=excluded.parent_id, model_identity=excluded.model_identity, position=excluded.position,
            continuation_id=excluded.continuation_id, anchor=excluded.anchor, lifecycle=excluded.lifecycle,
            created_at=excluded.created_at,
            next_input=COALESCE(excluded.next_input, next_input),
            prefix_json=COALESCE(?, prefix_json),
            idempotency_key=COALESCE(excluded.idempotency_key, idempotency_key),
            graph_managed=excluded.graph_managed,
            continuity_id=COALESCE(continuity_id, excluded.continuity_id),
            client_identity_id=COALESCE(client_identity_id, excluded.client_identity_id),
            branch_id=COALESCE(execution_states.branch_id, excluded.branch_id)
        WHERE (execution_states.client_identity_id IS NULL
               OR execution_states.client_identity_id=excluded.client_identity_id)
          AND (execution_states.branch_id IS NULL
               OR execution_states.branch_id=excluded.branch_id);
        """) { stmt in
            try bind(stmt, 1, id)
            try bind(stmt, 2, parentID)
            try bind(stmt, 3, modelIdentity)
            try bind(stmt, 4, Int64(position))
            try bind(stmt, 5, continuationID)
            try bind(stmt, 6, anchor)
            try bind(stmt, 7, lifecycle)
            try bind(stmt, 8, Self.stamp( createdAt))
            try bind(stmt, 9, nextInput)
            try bind(stmt, 10, prefixJSON ?? "[]")
            try bind(stmt, 11, checkpointIDsJSON ?? "[]")
            try bind(stmt, 12, idempotencyKey)
            try bind(stmt, 13, tokenizerIdentity)
            try bind(stmt, 14, Int64(graphManaged ? 1 : 0))
            try bind(stmt, 15, continuityID)
            try bind(stmt, 16, clientIdentityID ?? Self.ownerNamespace)
            try bind(stmt, 17, effectiveBranchID)
            // Conflict update only; NULL keeps the stored prefix.
            try bind(stmt, 18, prefixJSON)
        }
        guard changed == 1 else {
            let existingNamespace = try executionStateClientIdentityID(id) ?? "unknown"
            throw DatabaseError.sql(
                "execution state \(id) belongs to namespace \(existingNamespace); refusing cross-namespace upsert")
        }
    }

    // MARK: - Native-authorized settlement (write authority)

    /// Commit a native-authorized settlement into the authoritative store, together
    /// with one binding row per satisfied constraint. Callers must only pass a
    /// `SettledResult` produced by `SettlementAuthority` (the gate already
    /// ran); this performs no contract validation of its own.
    @discardableResult
    public func recordNativeSettlement(_ settled: SettlementAuthority.SettledResult, stateID: String?) throws -> String {
        let settlementID = UUID().uuidString
        try transaction {
            try insertNativeSettlementRows(settled, settlementID: settlementID, stateID: stateID)
        }
        return settlementID
    }

    /// Atomically mirror the current reference ES snapshot and commit its native
    /// settlement. This is deliberately separate from the identity-bearing
    /// continuation API: the reference UI path has no producer identity rows,
    /// but it must not publish a receipt if either the state upsert or settlement
    /// insertion fails.
    @discardableResult
    public func recordNativeSettlementWithExecutionState(
        _ settled: SettlementAuthority.SettledResult,
        state: GraphState
    ) throws -> UUID {
        let settlementID = UUID()
        let encoder = JSONEncoder()
        let prefixJSON = String(decoding: try encoder.encode(state.prefix), as: UTF8.self)
        let checkpointIDsJSON = String(
            decoding: try encoder.encode(state.checkpointIDs.map { $0.uuidString }),
            as: UTF8.self
        )
        try transaction {
            try insertExecutionStateRow(
                id: state.id,
                parentID: state.parentID,
                modelIdentity: state.modelIdentity,
                position: state.position,
                continuationID: state.continuationID,
                anchor: state.anchor,
                lifecycle: state.lifecycle,
                createdAt: state.createdAt,
                nextInput: state.nextInput,
                prefixJSON: prefixJSON,
                checkpointIDsJSON: checkpointIDsJSON,
                branchID: state.branchID
            )
            try insertNativeSettlementRows(
                settled,
                settlementID: settlementID.uuidString,
                stateID: state.id
            )
        }
        return settlementID
    }

    /// Atomically record a native-authorized settlement and both producer-identity
    /// bindings. The returned UUID is the ID created by THIS transaction; callers
    /// must not query "latest for state" to guess which row their write created.
    ///
    /// If any identity-binding insert fails, SQLite rolls the settlement row and
    /// all contract-binding rows back with it. Success therefore means the complete
    /// settlement + producer identity record committed as one authoritative unit.
    ///
    /// `childState`, when present, is inserted INSIDE the same transaction: a
    /// continuation therefore cannot commit a settlement without its child ES,
    /// and cannot leave a child ES behind when the settlement fails.
    public struct InformationAdvancementPlan: Sendable {
        public let demandID: String
        public let stateID: String
        public let retrievalSettlementID: String
        public let actions: [String]
        public let result: Data

        public init(demandID: String, stateID: String,
                    retrievalSettlementID: String, actions: [String],
                    result: Data) {
            self.demandID = demandID
            self.stateID = stateID
            self.retrievalSettlementID = retrievalSettlementID
            self.actions = actions
            self.result = result
        }
    }

    public struct SettlementWithAdvancement: Sendable {
        public let settlementID: UUID
        /// The execution state the settlement belongs to. On a reuse this is
        /// the state of the existing settlement, not the state the caller
        /// asked to settle.
        public let stateID: String
        public let advancementID: String?
        /// True when this call returned an already-recorded settlement. A reuse
        /// writes no state, settlement, object, index entry, or summary.
        public let reused: Bool
        /// Risk notices accepted on this write. Empty unless the caller explicitly
        /// accepted an invalidated or missing dependency.
        public let riskNotices: [SettlementRiskNotice]
    }

    /// How a settlement write is identified across paths.
    ///
    /// A source identity is only usable when the producer declares all five
    /// fields: type, session, turn, message and revision. Naming some of them
    /// has not proven which source message the result belongs to, so the write
    /// is refused instead of merged by text. The operation key carries the same
    /// guarantee for one call whose source identity is unavailable.
    public struct SettlementSourceIdentity: Sendable, Equatable, Hashable {
        public let sourceType: String
        public let sourceSessionID: String
        public let sourceTurnID: String
        public let sourceMessageID: String
        public let revision: Int

        public init(sourceType: String, sourceSessionID: String,
                    sourceTurnID: String, sourceMessageID: String,
                    revision: Int) {
            self.sourceType = sourceType
            self.sourceSessionID = sourceSessionID
            self.sourceTurnID = sourceTurnID
            self.sourceMessageID = sourceMessageID
            self.revision = revision
        }
    }

    /// A raw declaration as it arrived on the wire. Fields are optional because
    /// "not declared" and "declared empty" must be distinguishable from a
    /// complete identity; `sourceRevision` stays text so a malformed revision
    /// is a refusal rather than a silently missing field.
    public struct DeclaredSourceIdentity: Sendable, Equatable {
        public let sourceType: String?
        public let sourceSessionID: String?
        public let sourceTurnID: String?
        public let sourceMessageID: String?
        public let sourceRevision: String?

        public init(sourceType: String? = nil, sourceSessionID: String? = nil,
                    sourceTurnID: String? = nil, sourceMessageID: String? = nil,
                    sourceRevision: String? = nil) {
            self.sourceType = sourceType
            self.sourceSessionID = sourceSessionID
            self.sourceTurnID = sourceTurnID
            self.sourceMessageID = sourceMessageID
            self.sourceRevision = sourceRevision
        }

        private static func cleaned(_ raw: String?) -> String? {
            guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                !value.isEmpty
            else { return nil }
            return value
        }

        /// True when nothing was declared: the write follows the ordinary path.
        public var isAbsent: Bool {
            Self.cleaned(sourceType) == nil && Self.cleaned(sourceSessionID) == nil
                && Self.cleaned(sourceTurnID) == nil
                && Self.cleaned(sourceMessageID) == nil
                && Self.cleaned(sourceRevision) == nil
        }

        /// A complete declaration, or a refusal. `nil` means no identity was
        /// declared at all (an absent declaration is not an error).
        public func normalized() throws -> SettlementSourceIdentity? {
            let type = Self.cleaned(sourceType)
            let session = Self.cleaned(sourceSessionID)
            let turn = Self.cleaned(sourceTurnID)
            let message = Self.cleaned(sourceMessageID)
            let revisionText = Self.cleaned(sourceRevision)
            guard type != nil || session != nil || turn != nil || message != nil
                || revisionText != nil
            else { return nil }
            var missing: [String] = []
            if type == nil { missing.append("source_type") }
            if session == nil { missing.append("source_session_id") }
            if turn == nil { missing.append("source_turn_id") }
            if message == nil { missing.append("source_message_id") }
            if revisionText == nil { missing.append("source_revision") }
            guard missing.isEmpty else {
                throw SettlementIdentityError.incompleteSourceIdentity(missing: missing)
            }
            guard let revision = Int(revisionText ?? ""), revision >= 1 else {
                throw SettlementIdentityError.invalidRevision(revisionText ?? "")
            }
            return SettlementSourceIdentity(
                sourceType: type ?? "", sourceSessionID: session ?? "",
                sourceTurnID: turn ?? "", sourceMessageID: message ?? "",
                revision: revision)
        }
    }

    /// Why a settlement write was refused at the identity layer. A refusal is
    /// atomic: the settlement, its constraints, identity bindings, declared
    /// dependencies and advancement all roll back together.
    public enum SettlementIdentityError: Error, Equatable, Sendable,
        CustomStringConvertible
    {
        case incompleteSourceIdentity(missing: [String])
        case invalidRevision(String)
        case identityConflict(String)
        case revisionConflict(String)
        case operationKeyConflict(String)
        case stateAlreadySettled(String)

        public var description: String {
            switch self {
            case .incompleteSourceIdentity(let missing):
                return "incomplete source identity declaration; missing: "
                    + missing.joined(separator: ", ")
            case .invalidRevision(let value):
                return "source_revision must be an integer >= 1, got '\(value)'"
            case .identityConflict(let detail):
                return "source identity conflict: \(detail)"
            case .revisionConflict(let detail):
                return "source revision conflict: \(detail)"
            case .operationKeyConflict(let detail):
                return "operation key conflict: \(detail)"
            case .stateAlreadySettled(let detail):
                return "execution state already settled: \(detail)"
            }
        }
    }

    /// A source the producer declares this result drew on. The address must
    /// already be a sealed carrier object, so a dependency can only cite content
    /// the carrier holds — never an arbitrary string.
    public struct DeclaredDependency: Sendable {
        public let dependencyID: String
        public let contentAddress: String
        public let reason: String

        public init(dependencyID: String, contentAddress: String, reason: String) {
            self.dependencyID = dependencyID
            self.contentAddress = contentAddress
            self.reason = reason
        }
    }

    /// A settled result that another settlement must remain valid with.
    /// Persisted as a dependency edge and content-address ledger entry in the
    /// same transaction as the consumer settlement.
    public struct SettlementDependency: Sendable, Equatable, Hashable {
        public enum Scope: String, Sendable, Equatable, Hashable {
            case sharedBase = "shared_base"
            case branchLocal = "branch_local"
        }

        public let settlementID: String
        public let kind: String
        public let scope: Scope

        public init(settlementID: String, kind: String = "depends",
                    scope: Scope = .sharedBase) {
            self.settlementID = settlementID
            self.kind = kind
            self.scope = scope
        }
    }

    @discardableResult
    public func recordNativeSettlementWithIdentity(
        _ settled: SettlementAuthority.SettledResult,
        stateID: String,
        identity: SettlementIdentityBinding.Identity,
        childState: ChildExecutionState? = nil,
        kvRepresentation: SettlementKVBinding.Representation? = nil,
        inputSnapshotObjectID: String? = nil,
        settlementDependencies: [SettlementDependency] = [],
        acceptInvalidatedDependency: Bool = false
    ) throws -> UUID {
        try recordNativeSettlementWithIdentityAndAdvancement(
            settled, stateID: stateID, identity: identity,
            childState: childState, advancement: nil,
            kvRepresentation: kvRepresentation,
            inputSnapshotObjectID: inputSnapshotObjectID,
            settlementDependencies: settlementDependencies,
            acceptInvalidatedDependency: acceptInvalidatedDependency
        ).settlementID
    }

    /// Atomic settlement + child state + identity bindings + advancement. The
    /// advancement is linked to the settlement row created in this transaction,
    /// so a downstream result can never claim an advancement it does not have.
    ///
    /// `kvRepresentation`, when present, is bound in the SAME transaction: a
    /// settlement can therefore never commit while claiming a prefix
    /// representation it did not also record. Only digests are stored.
    ///
    /// `sourceIdentity` and `operationKey` are the cross-path idempotency
    /// declarations. Resolution happens inside the same `BEGIN IMMEDIATE`
    /// transaction as the write, so two submissions of one declaration
    /// serialize: the second observes the first and returns it as `reused`.
    /// Only an exact same-source/same-revision/same-digest submission reuses;
    /// everything else is refused or becomes an explicitly declared new
    /// revision. A declaration never merges two submissions by text alone.
    @discardableResult
    public func recordNativeSettlementWithIdentityAndAdvancement(
        _ settled: SettlementAuthority.SettledResult,
        stateID: String,
        identity: SettlementIdentityBinding.Identity,
        childState: ChildExecutionState? = nil,
        advancement: InformationAdvancementPlan?,
        kvRepresentation: SettlementKVBinding.Representation? = nil,
        inputSnapshotObjectID: String? = nil,
        declaredDependencies: [DeclaredDependency] = [],
        settlementDependencies: [SettlementDependency] = [],
        sourceIdentity: DeclaredSourceIdentity? = nil,
        operationKey: String? = nil,
        chatTurn: ChatTurnCommit? = nil,
        chatSessionID: String? = nil,
        chatModelIdentity: String? = nil,
        clientIdentityID: String? = ESISDatabase.ownerNamespace,
        acceptInvalidatedDependency: Bool = false
    ) throws -> SettlementWithAdvancement {
        let declared = try sourceIdentity?.normalized()
        let key = Self.cleanedOperationKey(operationKey)
        let normalizedSettlementDependencies = Array(Set(settlementDependencies)).sorted {
            if $0.kind != $1.kind { return $0.kind < $1.kind }
            if $0.settlementID != $1.settlementID {
                return $0.settlementID < $1.settlementID
            }
            return $0.scope.rawValue < $1.scope.rawValue
        }
        for (left, right) in zip(
            normalizedSettlementDependencies,
            normalizedSettlementDependencies.dropFirst()
        ) where left.settlementID == right.settlementID
            && left.kind == right.kind
            && left.scope != right.scope {
            throw DatabaseError.sql(
                "one settlement dependency cannot be both shared-base and branch-local")
        }
        let settlementUUID = UUID()
        let settlementID = settlementUUID.uuidString
        var advancementID: String?
        var reuse: StoredSettlementReuse?
        var predecessorSettlementID: String?
        var riskNotices: [SettlementRiskNotice] = []
        try transaction {
            if declared != nil || key != nil {
                if let hit = try settlementReuse(
                    declared: declared, operationKey: key,
                    payloadDigest: settled.payloadDigest,
                    requestedStateID: stateID,
                    declaredDependencies: declaredDependencies,
                    settlementEdges: normalizedSettlementDependencies)
                {
                    // Refuse a replay whose settlement or upstream closure was invalidated since the original settle.
                    _ = try validatedSettlementDependencyObjectID(
                        hit.settlementID.uuidString,
                        acceptInvalidated: acceptInvalidatedDependency, notices: &riskNotices)
                    if let advancement {
                        let originalRetrieval = try latestAdvancementRetrievalSettlementID(
                            settlementID: hit.settlementID.uuidString)
                        guard originalRetrieval == advancement.retrievalSettlementID else {
                            throw SettlementIdentityError.identityConflict(
                                "reused settlement \(hit.settlementID.uuidString) was advanced from retrieval "
                                    + "\(originalRetrieval ?? "none") but this replay declares "
                                    + "\(advancement.retrievalSettlementID)")
                        }
                    }
                    reuse = hit
                    if let chatTurn { _ = try insertChatTurnRows(chatTurn) }
                    if let chatSessionID, let chatModelIdentity {
                        try insertChatSessionLink(
                            sessionID: chatSessionID, stateID: hit.stateID,
                            modelIdentity: chatModelIdentity)
                    }
                    try recordRiskNoticesInTransaction(
                        riskNotices, forSettlementID: hit.settlementID.uuidString)
                    return
                }
                if let declared {
                    predecessorSettlementID = try assertRevisionTransition(
                        declared, payloadDigest: settled.payloadDigest)
                }
                if let existing = try settlementForState(stateID) {
                    throw SettlementIdentityError.stateAlreadySettled(
                        "state \(stateID) already carries settlement \(existing)")
                }
            }
            // Validate every upstream settlement while this BEGIN IMMEDIATE
            // writer lock is held. If its source invalidation commits first, the
            // child is refused; if it commits later, the edge below makes the
            // invalidation cascade to this child.
            var settlementDependencyObjectIDs: [SettlementDependency: String] = [:]
            for dependency in normalizedSettlementDependencies {
                guard dependency.settlementID != settlementID,
                      !dependency.settlementID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !dependency.kind.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw DatabaseError.sql("settlement dependency requires a distinct settlement id and kind")
                }
                if dependency.scope == .branchLocal {
                    let consumerBranchID = try executionStateBranchID(stateID)
                    let producerBranchID = try settlementExecutionStateBranchID(dependency.settlementID)
                    guard let consumerBranchID, let producerBranchID,
                          consumerBranchID == producerBranchID else {
                        throw DatabaseError.sql(
                            "branch-local dependency requires producer and consumer in the same ES branch")
                    }
                }
                settlementDependencyObjectIDs[dependency] =
                    try validatedSettlementDependencyObjectID(
                        dependency.settlementID,
                        acceptInvalidated: acceptInvalidatedDependency, notices: &riskNotices)
            }
            // The conversation row and its standing share the settlement transaction.
            if let chatTurn { _ = try insertChatTurnRows(chatTurn) }
            if let childState {
                try insertExecutionStateRow(
                    id: childState.id, parentID: childState.parentID,
                    modelIdentity: childState.modelIdentity, position: childState.position,
                    continuationID: childState.continuationID, anchor: childState.anchor,
                    lifecycle: "active", createdAt: childState.createdAt,
                    nextInput: childState.nextInput, prefixJSON: childState.prefixJSON,
                    branchID: childState.branchID,
                    clientIdentityID: clientIdentityID)
            }
            try insertNativeSettlementRows(
                settled, settlementID: settlementID, stateID: stateID,
                inputSnapshotObjectID: inputSnapshotObjectID)
            try insertIdentityBindingRows(
                settlementID: settlementID, identity: identity)
            if let kvRepresentation {
                try insertDerivedBindingRows(
                    settlementID: settlementID,
                    rows: SettlementKVBinding.bindings(for: kvRepresentation))
            }
            // Declared sources commit with the result: a settlement can never
            // become authoritative while silently dropping a source it claims,
            // and a dependency that cannot be recorded rolls the settle back.
            for dependency in declaredDependencies {
                try appendDependencyInTransaction(
                    dependencyID: Self.settlementDependencyID(
                        settlementID: settlementID, dependencyID: dependency.dependencyID),
                    contentAddress: dependency.contentAddress,
                    reason: dependency.reason)
            }
            for dependency in normalizedSettlementDependencies {
                let consumerBranchID = dependency.scope == .branchLocal
                    ? try executionStateBranchID(stateID) : nil
                try execBinding("""
                INSERT INTO dependency_edges(
                    from_settlement, to_settlement, kind, dependency_scope, branch_id)
                SELECT ?,?,?,?,?
                WHERE NOT EXISTS (
                    SELECT 1 FROM dependency_edges
                    WHERE from_settlement=? AND to_settlement=? AND kind=?);
                """) { stmt in
                    try bind(stmt, 1, settlementID)
                    try bind(stmt, 2, dependency.settlementID)
                    try bind(stmt, 3, dependency.kind)
                    try bind(stmt, 4, dependency.scope.rawValue)
                    try bind(stmt, 5, consumerBranchID)
                    try bind(stmt, 6, settlementID)
                    try bind(stmt, 7, dependency.settlementID)
                    try bind(stmt, 8, dependency.kind)
                }
                guard let address = settlementDependencyObjectIDs[dependency] else {
                    throw DatabaseError.sql(
                        "settlement dependency object address missing for \(dependency.settlementID)")
                }
                _ = try appendDependencyInTransaction(
                    dependencyID: "settlement:\(settlementID) -> settlement:\(dependency.settlementID)",
                    contentAddress: address,
                    reason: dependency.kind)
            }
            if let advancement {
                advancementID = try insertInformationAdvancementRows(.init(
                    demandID: advancement.demandID, stateID: advancement.stateID,
                    settlementID: settlementID,
                    retrievalSettlementID: advancement.retrievalSettlementID,
                    actions: advancement.actions, result: advancement.result))
            }
            if let declared {
                try insertSourceIdentityRow(
                    declared, payloadDigest: settled.payloadDigest,
                    settlementID: settlementID,
                    previousSettlementID: predecessorSettlementID)
            }
            if let key {
                try insertOperationKeyRow(
                    key, payloadDigest: settled.payloadDigest,
                    settlementID: settlementID)
            }
            if let chatSessionID, let chatModelIdentity {
                try insertChatSessionLink(
                    sessionID: chatSessionID, stateID: stateID,
                    modelIdentity: chatModelIdentity)
            }
            try recordRiskNoticesInTransaction(riskNotices, forSettlementID: settlementID)
        }
        if let reuse {
            return SettlementWithAdvancement(
                settlementID: reuse.settlementID, stateID: reuse.stateID,
                advancementID: reuse.advancementID, reused: true,
                riskNotices: riskNotices)
        }
        return SettlementWithAdvancement(
            settlementID: settlementUUID, stateID: stateID,
            advancementID: advancementID, reused: false,
            riskNotices: riskNotices)
    }

    // MARK: - Source identity resolution (v17)

    private struct StoredSettlementReuse {
        let settlementID: UUID
        let stateID: String
        let advancementID: String?
    }

    private struct StoredSourceIdentityRow {
        let settlementID: String
        let payloadDigest: String
        let revision: Int
        let previousSettlementID: String?
    }

    static func cleanedOperationKey(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty
        else { return nil }
        return value
    }

    private static func sourceLabel(_ identity: SettlementSourceIdentity) -> String {
        "\(identity.sourceType)/\(identity.sourceSessionID)"
            + "/\(identity.sourceTurnID)/\(identity.sourceMessageID)"
    }

    /// Resolve a declared submission against what the carrier already holds.
    /// Returns a hit only for an exact identity (and, when present, operation
    /// key) match with the same payload digest; every other overlap throws.
    /// Caller owns the transaction, so the read and the later insert cannot be
    /// interleaved with a competing submission on another connection.
    private func settlementReuse(
        declared: SettlementSourceIdentity?,
        operationKey: String?,
        payloadDigest: String,
        requestedStateID: String,
        declaredDependencies: [DeclaredDependency],
        settlementEdges: [SettlementDependency]
    ) throws -> StoredSettlementReuse? {
        var identityHit: StoredSourceIdentityRow?
        if let declared, let stored = try storedSourceIdentity(declared) {
            guard stored.payloadDigest == payloadDigest else {
                throw SettlementIdentityError.identityConflict(
                    "source \(Self.sourceLabel(declared)) revision \(declared.revision) "
                        + "already carries a different payload digest")
            }
            identityHit = stored
        }
        if let operationKey, let stored = try storedOperationKey(operationKey) {
            guard stored.payloadDigest == payloadDigest else {
                throw SettlementIdentityError.operationKeyConflict(
                    "operation key '\(operationKey)' already carries a different payload digest")
            }
            if let identityHit, identityHit.settlementID != stored.settlementID {
                throw SettlementIdentityError.operationKeyConflict(
                    "operation key '\(operationKey)' settled a different submission "
                        + "than the declared source identity")
            }
            if declared != nil, identityHit == nil {
                // The key settled a submission that declared no source; attaching
                // this declaration afterwards would merge two distinct sources.
                throw SettlementIdentityError.operationKeyConflict(
                    "operation key '\(operationKey)' was settled without the declared source identity")
            }
            return try settlementReuseOf(
                settlementID: stored.settlementID,
                requestedStateID: requestedStateID,
                declaredDependencies: declaredDependencies,
                settlementEdges: settlementEdges)
        }
        if let identityHit {
            let hit = try settlementReuseOf(
                settlementID: identityHit.settlementID,
                requestedStateID: requestedStateID,
                declaredDependencies: declaredDependencies,
                settlementEdges: settlementEdges)
            if let operationKey {
                // The identity is the authority; the key only makes this call
                // replayable. It is bound to the identity's settlement, never
                // to a new one.
                try insertOperationKeyRow(
                    operationKey, payloadDigest: payloadDigest,
                    settlementID: identityHit.settlementID)
            }
            return hit
        }
        return nil
    }

    private func settlementReuseOf(
        settlementID: String,
        requestedStateID: String,
        declaredDependencies: [DeclaredDependency],
        settlementEdges: [SettlementDependency]
    ) throws -> StoredSettlementReuse {
        guard let uuid = UUID(uuidString: settlementID) else {
            throw DatabaseError.sql("stored settlement id is not a UUID: \(settlementID)")
        }
        if !declaredDependencies.isEmpty {
            let recorded = try settlementDependencies(settlementID: settlementID)
            for dependency in declaredDependencies {
                let expectedID = Self.settlementDependencyID(
                    settlementID: settlementID, dependencyID: dependency.dependencyID)
                let address = recorded.last { $0.dependencyID == expectedID }?.contentAddress
                guard address == dependency.contentAddress else {
                    throw SettlementIdentityError.identityConflict(
                        "reused settlement does not carry declared dependency "
                            + "'\(dependency.dependencyID)'")
                }
            }
        }
        for dependency in settlementEdges {
            let stmt = try prepare("""
            SELECT dependency_scope, branch_id FROM dependency_edges
            WHERE from_settlement=? AND to_settlement=? AND kind=? LIMIT 1;
            """)
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, settlementID)
            try bind(stmt, 2, dependency.settlementID)
            try bind(stmt, 3, dependency.kind)
            guard try stepRowOrDone(stmt) else {
                throw SettlementIdentityError.identityConflict(
                    "reused settlement does not carry settlement dependency "
                        + "\(dependency.settlementID) (\(dependency.kind))")
            }
            let storedScope = sqlite3_column_text(stmt, 0)
                .map { String(cString: $0) } ?? "shared_base"
            let storedBranch = sqlite3_column_text(stmt, 1)
                .map { String(cString: $0) }
            let expectedBranch = dependency.scope == .branchLocal
                ? try executionStateBranchID(requestedStateID) : nil
            guard storedScope == dependency.scope.rawValue, storedBranch == expectedBranch else {
                throw SettlementIdentityError.identityConflict(
                    "reused settlement dependency scope differs for "
                        + "\(dependency.settlementID)")
            }
        }
        return StoredSettlementReuse(
            settlementID: uuid,
            stateID: try settlementStateID(settlementID) ?? requestedStateID,
            advancementID: try latestAdvancementID(settlementID: settlementID))
    }

    /// Enforce explicit version transitions: the first declared revision is 1,
    /// every later one is exactly the next revision of the same source, and a
    /// new revision must carry new content. A retry can never be mistaken for
    /// an update, and a version can never be skipped or overwritten.
    private func assertRevisionTransition(
        _ identity: SettlementSourceIdentity, payloadDigest: String
    ) throws -> String? {
        let newest = try newestSourceRevision(identity)
        let label = Self.sourceLabel(identity)
        guard let newest else {
            guard identity.revision == 1 else {
                throw SettlementIdentityError.revisionConflict(
                    "source \(label) has no settled predecessor; the first declared revision is 1, got \(identity.revision)")
            }
            return nil
        }
        guard identity.revision == newest.revision + 1 else {
            throw SettlementIdentityError.revisionConflict(
                "source \(label) is settled at revision \(newest.revision); "
                    + "the next declared revision is \(newest.revision + 1), got \(identity.revision)")
        }
        guard newest.payloadDigest != payloadDigest else {
            throw SettlementIdentityError.revisionConflict(
                "source \(label) revision \(identity.revision) repeats the content of "
                    + "revision \(newest.revision); a new version must change the result")
        }
        return newest.settlementID
    }

    private func storedSourceIdentity(
        _ identity: SettlementSourceIdentity
    ) throws -> StoredSourceIdentityRow? {
        let stmt = try prepare("""
        SELECT settlement_id, payload_digest, source_revision, previous_settlement_id
        FROM settlement_source_identities
        WHERE source_type=? AND source_session_id=? AND source_turn_id=?
          AND source_message_id=? AND source_revision=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, identity.sourceType)
        try bind(stmt, 2, identity.sourceSessionID)
        try bind(stmt, 3, identity.sourceTurnID)
        try bind(stmt, 4, identity.sourceMessageID)
        try bind(stmt, 5, Int64(identity.revision))
        guard try stepRowOrDone(stmt) else { return nil }
        return StoredSourceIdentityRow(
            settlementID: sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            payloadDigest: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
            revision: Int(sqlite3_column_int64(stmt, 2)),
            previousSettlementID: sqlite3_column_text(stmt, 3).map { String(cString: $0) })
    }

    private func newestSourceRevision(
        _ identity: SettlementSourceIdentity
    ) throws -> StoredSourceIdentityRow? {
        let stmt = try prepare("""
        SELECT settlement_id, payload_digest, source_revision, previous_settlement_id
        FROM settlement_source_identities
        WHERE source_type=? AND source_session_id=? AND source_turn_id=?
          AND source_message_id=?
        ORDER BY source_revision DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, identity.sourceType)
        try bind(stmt, 2, identity.sourceSessionID)
        try bind(stmt, 3, identity.sourceTurnID)
        try bind(stmt, 4, identity.sourceMessageID)
        guard try stepRowOrDone(stmt) else { return nil }
        return StoredSourceIdentityRow(
            settlementID: sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            payloadDigest: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
            revision: Int(sqlite3_column_int64(stmt, 2)),
            previousSettlementID: sqlite3_column_text(stmt, 3).map { String(cString: $0) })
    }

    private func storedOperationKey(
        _ key: String
    ) throws -> (payloadDigest: String, settlementID: String)? {
        let stmt = try prepare("""
        SELECT payload_digest, settlement_id FROM settlement_operation_keys
        WHERE operation_key=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, key)
        guard try stepRowOrDone(stmt) else { return nil }
        return (
            sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "")
    }

    /// Caller owns the transaction.
    private func insertSourceIdentityRow(
        _ identity: SettlementSourceIdentity,
        payloadDigest: String,
        settlementID: String,
        previousSettlementID: String?
    ) throws {
        try execBinding("""
        INSERT INTO settlement_source_identities(
            identity_id, source_type, source_session_id, source_turn_id,
            source_message_id, source_revision, payload_digest, settlement_id,
            previous_settlement_id, created_at)
        VALUES(?,?,?,?,?,?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, UUID().uuidString)
            try bind(stmt, 2, identity.sourceType)
            try bind(stmt, 3, identity.sourceSessionID)
            try bind(stmt, 4, identity.sourceTurnID)
            try bind(stmt, 5, identity.sourceMessageID)
            try bind(stmt, 6, Int64(identity.revision))
            try bind(stmt, 7, payloadDigest)
            try bind(stmt, 8, settlementID)
            try bind(stmt, 9, previousSettlementID)
            try bind(stmt, 10, Self.stamp(Date()))
        }
    }

    /// Caller owns the transaction.
    private func insertOperationKeyRow(
        _ key: String, payloadDigest: String, settlementID: String
    ) throws {
        try execBinding("""
        INSERT INTO settlement_operation_keys(
            operation_key, payload_digest, settlement_id, created_at)
        VALUES(?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, key)
            try bind(stmt, 2, payloadDigest)
            try bind(stmt, 3, settlementID)
            try bind(stmt, 4, Self.stamp(Date()))
        }
    }

    private func settlementStateID(_ settlementID: String) throws -> String? {
        let stmt = try prepare("SELECT state_id FROM settlements WHERE settlement_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    private func settlementForState(_ stateID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT settlement_id FROM settlements
        WHERE state_id=? AND state_id IS NOT NULL LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    private func latestAdvancementID(settlementID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT advancement_id FROM information_advancements
        WHERE settlement_id=?
        ORDER BY advanced_at DESC, rowid DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    private func latestAdvancementRetrievalSettlementID(settlementID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT retrieval_settlement_id FROM information_advancements
        WHERE settlement_id=?
        ORDER BY advanced_at DESC, rowid DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    static func settlementDependencyID(
        settlementID: String, dependencyID: String
    ) -> String {
        "settlement:\(settlementID) -> \(dependencyID)"
    }

    /// Insert the settlement row and the native gate's constraint-binding rows.
    /// Caller owns the transaction so this can participate in the atomic identity
    /// commit without opening a nested transaction.
    private func insertNativeSettlementRows(
        _ settled: SettlementAuthority.SettledResult,
        settlementID: String,
        stateID: String?,
        validationStatusOverride: String? = nil,
        inputSnapshotObjectID: String? = nil
    ) throws {
        let payloadObject = try ensureObject(settled.validatedPayload)
        if let inputSnapshotObjectID {
            // The referenced object must already exist in this transaction
            // (the FK enforces it); a settlement never references a snapshot it
            // did not also write before commit.
            guard try objectRow(inputSnapshotObjectID) != nil else {
                throw DatabaseError.sql("input snapshot object missing: \(inputSnapshotObjectID)")
            }
        }
        try execBinding("""
        INSERT INTO settlements(settlement_id, state_id, schema_version, payload, payload_digest, signature, contract_version, settled_at, validation_status, payload_object_id, input_snapshot_object_id, result_contract_id, result_contract_digest)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, settlementID)
            try bind(stmt, 2, stateID)
            try bind(stmt, 3, settled.schemaVersion)
            try bind(stmt, 4, Data())
            try bind(stmt, 5, settled.payloadDigest)
            try bind(stmt, 6, String?.none)
            try bind(stmt, 7, NativeResultContract.supportedVersion)
            try bind(stmt, 8, Self.stamp(settled.settledAt))
            try bind(stmt, 9, validationStatusOverride ?? settled.trace.validationStatus)
            try bind(stmt, 10, payloadObject)
            try bind(stmt, 11, inputSnapshotObjectID)
            try bind(stmt, 12, settled.contractID)
            try bind(stmt, 13, settled.contractDigest)
        }
        try recordSettlementValidityEventInTransaction(
            settlementID: settlementID, validity: "valid", cause: nil,
            at: Self.stamp(settled.settledAt))
        _ = try appendIndexEntryInTransaction(
            identity: "settlement:\(settlementID)", objectID: payloadObject)
        // Settlement payload is a JSON wrapper; the same fact body has a separate
        // content-addressed object. Register it so the body can be retrieved.
        if (validationStatusOverride ?? settled.trace.validationStatus) != "IS_RETRIEVAL" {
            _ = try registerSettlementFactBody(payloadObjectID: payloadObject)
        }
        for ct in settled.trace.constraintChecks {
            try execBinding("INSERT INTO settlement_bindings(settlement_id, name, value_digest, source_root_id, source_file_id) VALUES(?,?,?,?,?);") { stmt in
                try bind(stmt, 1, settlementID)
                try bind(stmt, 2, ct.binding ?? ct.field)
                try bind(stmt, 3, ct.kind)
                try bind(stmt, 4, String?.none)
                try bind(stmt, 5, nil as Int64?)
            }
        }
    }

    // MARK: - Producer identity binding (settlement <-> engine identity)

    /// Persist the producer's identity digests alongside an existing settlement.
    /// Re-running replaces the same two rows instead of appending duplicates, and
    /// only digests are stored (never the model path or any weight bytes). This is
    /// a binding written by the producer itself; it is not an attestation.
    public func recordIdentityBindings(
        settlementID: String,
        identity: SettlementIdentityBinding.Identity,
        kvRepresentation: SettlementKVBinding.Representation? = nil
    ) throws {
        try transaction {
            try insertIdentityBindingRows(settlementID: settlementID, identity: identity)
            if let kvRepresentation {
                try insertDerivedBindingRows(
                    settlementID: settlementID,
                    rows: SettlementKVBinding.bindings(for: kvRepresentation))
            }
        }
    }

    /// Caller owns the transaction. This helper is shared by the legacy binding
    /// update and the atomic settlement+identity commit.
    private func insertIdentityBindingRows(
        settlementID: String,
        identity: SettlementIdentityBinding.Identity
    ) throws {
        try insertDerivedBindingRows(
            settlementID: settlementID,
            rows: SettlementIdentityBinding.bindings(for: identity))
    }

    /// Persist derived (producer-written) binding digests for one settlement,
    /// replacing any previous row with the same name. Shared by the producer
    /// identity binding and the prefix-representation binding so both use the
    /// same idempotent replace and the same digest-only storage rule.
    ///
    /// Names are the producer's own namespace keys (`producer.*`, `kv.*`); a
    /// name collision with a native gate constraint row would replace it, which
    /// is the same pre-existing tradeoff the identity binding already makes.
    private func insertDerivedBindingRows(
        settlementID: String,
        rows: [String: String]
    ) throws {
        for name in rows.keys.sorted() {
            guard let digest = rows[name] else { continue }
            try execBinding("DELETE FROM settlement_bindings WHERE settlement_id=? AND name=?;") { stmt in
                try bind(stmt, 1, settlementID)
                try bind(stmt, 2, name)
            }
            try execBinding("""
            INSERT INTO settlement_bindings(settlement_id, name, value_digest, source_root_id, source_file_id)
            VALUES(?,?,?,?,?);
            """) { stmt in
                try bind(stmt, 1, settlementID)
                try bind(stmt, 2, name)
                try bind(stmt, 3, digest)
                try bind(stmt, 4, String?.none)
                try bind(stmt, 5, nil as Int64?)
            }
        }
    }

    // MARK: - As-of snapshot reference (v12)

    /// The immutable `final` snapshot object this settlement committed with, or
    /// nil when the row predates snapshot capture. The value is never backfilled,
    /// so an absent reference is reported as absent rather than synthesized.
    public func settlementInputSnapshotObjectID(settlementID: String) throws -> String? {
        let stmt = try prepare("SELECT input_snapshot_object_id FROM settlements WHERE settlement_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    // MARK: - Managed continuation (v13)

    /// Payload digest of a settlement row, or nil when the row does not exist.
    public func settlementPayloadDigest(_ settlementID: String) throws -> String? {
        let stmt = try prepare("SELECT payload_digest FROM settlements WHERE settlement_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// The idempotency key an execution state was committed under, if any.
    public func executionStateIdempotencyKey(_ stateID: String) throws -> String? {
        let stmt = try prepare("SELECT idempotency_key FROM execution_states WHERE state_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// The execution state that already committed this idempotency key.
    public func executionStateID(idempotencyKey: String) throws -> String? {
        let stmt = try prepare("SELECT state_id FROM execution_states WHERE idempotency_key=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, idempotencyKey)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// Everything P2 writes for one managed continuation, committed as a single
    /// unit: the `final` snapshot object, the child execution state carrying the
    /// idempotency key, the settlement that references that snapshot, and the
    /// producer identity bindings.
    ///
    /// `preCommit` runs FIRST, while the write lock is held, and is where the
    /// caller re-verifies the pinned anchor, the dependency closure and the
    /// captured inputs. Throwing from it rolls everything back, so a recheck
    /// failure can never leave a partial settlement behind.
    public struct ManagedContinuationPlan {
        public let executionID: String
        public let attempt: Int
        public let idempotencyKey: String
        public let fingerprint: String
        public let finalSnapshot: Data
        public let settled: SettlementAuthority.SettledResult
        public let identity: SettlementIdentityBinding.Identity
        public let childState: ChildExecutionState
        /// The exact IS settlement pinned at P1. It becomes a dependency unless
        /// this execution explicitly recomputed against changed inputs.
        public let anchorSettlementID: String
        /// Declared entries actually named by the model's verified G-phase used set.
        public let sourceDependencies: [SnapshotContract.DeclaredEntry]
        public let recomputed: Bool
        public let preCommit: () throws -> Void

        public init(
            executionID: String, attempt: Int, idempotencyKey: String,
            fingerprint: String, finalSnapshot: Data,
            settled: SettlementAuthority.SettledResult,
            identity: SettlementIdentityBinding.Identity,
            childState: ChildExecutionState,
            anchorSettlementID: String,
            sourceDependencies: [SnapshotContract.DeclaredEntry],
            recomputed: Bool,
            preCommit: @escaping () throws -> Void
        ) {
            self.executionID = executionID
            self.attempt = attempt
            self.idempotencyKey = idempotencyKey
            self.fingerprint = fingerprint
            self.finalSnapshot = finalSnapshot
            self.settled = settled
            self.identity = identity
            self.childState = childState
            self.anchorSettlementID = anchorSettlementID
            self.sourceDependencies = sourceDependencies
            self.recomputed = recomputed
            self.preCommit = preCommit
        }
    }

    public struct ManagedContinuationCommit {
        public let finalSnapshotObjectID: String
        public let settlementID: String
        public let executionID: String
    }

    public func commitManagedContinuation(
        _ plan: ManagedContinuationPlan
    ) throws -> ManagedContinuationCommit {
        try transactionResult {
            try plan.preCommit()
            if let owner = try executionStateID(idempotencyKey: plan.idempotencyKey),
               owner != plan.childState.id {
                throw ManagedRefusal.Refusal(
                    cause: .idempotencyConflict, origin: .idempotency, phase: .p2,
                    evidence: [
                        "execution_id": plan.executionID,
                        "fingerprint": plan.fingerprint,
                        "existing_state_id": owner,
                    ])
            }
            let finalObjectID = try ensureObject(plan.finalSnapshot)
            try insertExecutionStateRow(
                id: plan.childState.id, parentID: plan.childState.parentID,
                modelIdentity: plan.childState.modelIdentity,
                position: plan.childState.position,
                continuationID: plan.childState.continuationID,
                anchor: plan.childState.anchor, lifecycle: "active",
                createdAt: plan.childState.createdAt,
                nextInput: plan.childState.nextInput,
                prefixJSON: plan.childState.prefixJSON,
                idempotencyKey: plan.idempotencyKey,
                branchID: plan.childState.branchID)
            let settlementID = UUID().uuidString
            try insertNativeSettlementRows(
                plan.settled, settlementID: settlementID, stateID: plan.childState.id,
                inputSnapshotObjectID: finalObjectID)
            try insertIdentityBindingRows(settlementID: settlementID, identity: plan.identity)
            try insertManagedContinuationDependencies(
                settlementID: settlementID,
                anchorSettlementID: plan.anchorSettlementID,
                sourceDependencies: plan.sourceDependencies,
                recomputed: plan.recomputed)
            return ManagedContinuationCommit(
                finalSnapshotObjectID: finalObjectID,
                settlementID: settlementID,
                executionID: plan.executionID)
        }
    }

    /// P2-only dependency writer. The caller already owns BEGIN IMMEDIATE, so
    /// source revision reconciliation, relationship insertion and settlement
    /// commit are one indivisible unit.
    private func insertManagedContinuationDependencies(
        settlementID: String,
        anchorSettlementID: String,
        sourceDependencies: [SnapshotContract.DeclaredEntry],
        recomputed: Bool
    ) throws {
        var seen = Set<String>()
        for entry in sourceDependencies.sorted(by: {
            $0.identity.identifier < $1.identity.identifier
        }) {
            guard seen.insert(entry.identity.identifier).inserted else { continue }
            switch entry.kind {
            case .file:
                try insertManagedContinuationFileBinding(
                    settlementID: settlementID, entry: entry)
            case .settlement:
                guard let dependencyID = entry.settlementID,
                      !dependencyID.isEmpty else {
                    throw DatabaseError.sql(
                        "managed continuation has a settlement source without an identifier")
                }
                try insertManagedContinuationSettlementEdge(
                    from: settlementID, to: dependencyID,
                    kind: "managed-continuation-source")
            }
        }

        // A safe recompute deliberately detaches the new result from the stale
        // anchor settlement: the new result is grounded in the newly captured
        // source revisions, while ES parent_id still preserves progression lineage.
        // On an unchanged-input continuation, keep the authoritative IS edge.
        if !recomputed {
            try insertManagedContinuationSettlementEdge(
                from: settlementID, to: anchorSettlementID,
                kind: "managed-continuation-anchor")
        }
    }

    /// Attach one used file to this settlement. The file inventory is refreshed
    /// from the exact P1/P2-verified snapshot digest; if that revision changed,
    /// every older dependent is invalidated before this new edge is inserted.
    private func insertManagedContinuationFileBinding(
        settlementID: String,
        entry: SnapshotContract.DeclaredEntry
    ) throws {
        guard let rootID = entry.rootID, !rootID.isEmpty,
              let relativePath = entry.relativePath, !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.split(separator: "/").contains("..") else {
            throw DatabaseError.sql("managed continuation file source has an unusable locator")
        }

        let rootExists: Bool
        do {
            let rootStmt = try prepare("SELECT 1 FROM roots WHERE root_id=? LIMIT 1;")
            defer { sqlite3_finalize(rootStmt) }
            try bind(rootStmt, 1, rootID)
            rootExists = try stepRowOrDone(rootStmt)
        }
        guard rootExists else {
            throw DatabaseError.sql("managed continuation source root is not registered: \(rootID)")
        }

        let existingFileID = try externalFileID(rootID: rootID, relativePath: relativePath)
        let previousDigest = try externalFileDigest(rootID: rootID, relativePath: relativePath)
        if existingFileID != nil, previousDigest != Optional(entry.digest) {
            let affected = try affectedClosure(rootID: rootID, relativePath: relativePath)
            try invalidateRetrievalSettlementsInTransaction(
                rootID: rootID, relativePath: relativePath, oldDigest: previousDigest ?? "")
            try markSettlementsInvalidInTransaction(
                affected, cause: "managed-source-revision:\(rootID)/\(relativePath)")
        }

        let now = Self.stamp(Date())
        let ext = URL(fileURLWithPath: relativePath).pathExtension.lowercased()
        let kind = ext.isEmpty ? "file" : ext
        try execBinding("""
        INSERT INTO external_files(
            root_id, relative_path, kind, size, modified_at, content_digest,
            indexed_at, last_seen_at, status)
        VALUES(?,?,?,?,?,?,?,?, 'present')
        ON CONFLICT(root_id, relative_path) DO UPDATE SET
            kind=excluded.kind, size=excluded.size, modified_at=excluded.modified_at,
            content_digest=excluded.content_digest, last_seen_at=excluded.last_seen_at,
            status='present';
        """) { stmt in
            try bind(stmt, 1, rootID)
            try bind(stmt, 2, relativePath)
            try bind(stmt, 3, kind)
            try bind(stmt, 4, entry.size.map { Int64($0) })
            try bind(stmt, 5, entry.modified)
            try bind(stmt, 6, entry.digest)
            try bind(stmt, 7, now)
            try bind(stmt, 8, now)
        }

        guard let fileID = try externalFileID(rootID: rootID, relativePath: relativePath) else {
            throw DatabaseError.sql("managed continuation source inventory row was not committed")
        }
        let sourceDependencyID = try ensureExternalSourceDependencyInTransaction(
            rootID: rootID, relativePath: relativePath)
        try execBinding("""
        INSERT INTO settlement_bindings(
            settlement_id, name, value_digest, source_root_id, source_file_id,
            source_dependency_id)
        VALUES(?,?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, settlementID)
            try bind(stmt, 2, "managed-source:\(rootID)/\(relativePath)")
            try bind(stmt, 3, entry.digest)
            try bind(stmt, 4, rootID)
            try bind(stmt, 5, fileID)
            try bind(stmt, 6, sourceDependencyID)
        }

        if let address = try fileContentObject(rootID: rootID, relativePath: relativePath),
           address == entry.digest, try objectRow(address) != nil {
            _ = try recordExternalSourceContentObservationInTransaction(
                dependencyID: sourceDependencyID, rootID: rootID,
                relativePath: relativePath, contentAddress: address,
                sourceDigest: entry.digest,
                reason: "managed-continuation-source")
        }
    }

    /// Validate the upstream receipt and record both the recursive invalidation
    /// edge and the append-only content-addressed dependency revision.
    private func insertManagedContinuationSettlementEdge(
        from: String, to: String, kind: String
    ) throws {
        guard !from.isEmpty, !to.isEmpty, from != to else {
            throw DatabaseError.sql("managed continuation settlement dependency is invalid")
        }
        let objectID = try validatedSettlementDependencyObjectID(to)
        try execBinding("""
        INSERT INTO dependency_edges(from_settlement, to_settlement, kind)
        SELECT ?,?,?
        WHERE NOT EXISTS (
            SELECT 1 FROM dependency_edges
            WHERE from_settlement=? AND to_settlement=? AND kind=?);
        """) { stmt in
            try bind(stmt, 1, from)
            try bind(stmt, 2, to)
            try bind(stmt, 3, kind)
            try bind(stmt, 4, from)
            try bind(stmt, 5, to)
            try bind(stmt, 6, kind)
        }
        _ = try appendDependencyInTransaction(
            dependencyID: "settlement:\(from) -> settlement:\(to)",
            contentAddress: objectID, reason: kind)
    }

    /// Binding rows recorded for one settlement, as name -> digest. Constraint
    /// bindings from the native gate live in the same table, so callers must look
    /// up the `producer.` keys rather than assume the dictionary is exhaustive.
    public func settlementBindings(settlementID: String) throws -> [String: String] {        let stmt = try prepare("""
        SELECT name, value_digest FROM settlement_bindings WHERE settlement_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        var out: [String: String] = [:]
        while try stepRowOrDone(stmt) {
            let name = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let value = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            if !name.isEmpty { out[name] = value }
        }
        return out
    }

    /// Newest settlement recorded for a state, or nil when the state never settled.
    ///
    /// This is a recency pointer inside ONE state's own lifecycle. It never
    /// ranks two settlements of the same question against each other: those
    /// live under different states and different settlement ids, and retrieval
    /// (`citableSettlementSummaries`) returns all of them. The IS holds both;
    /// it does not pick which one is right.
    public func latestSettlementID(forStateID stateID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT settlement_id FROM settlements WHERE state_id=?
        ORDER BY settled_at DESC, settlement_id DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        if try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0) {
            return String(cString: c)
        }
        return nil
    }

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
                try appendExternalSourceLocationEventInTransaction(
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
        defer { Darwin.close(rootFD) }
        var openedInfo = stat()
        guard Darwin.fstat(rootFD, &openedInfo) == 0,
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

    // MARK: - Spaces (grouping key: narrows scope only, never part of identity).

    public struct SpaceRow: Equatable, Sendable {
        public let spaceID: String
        public let title: String
        public let titleSource: String
        public let kind: String
        public let parentSpaceID: String?
        public let createdAt: String
    }

    private static let spaceColumns =
        "space_id, title, title_source, kind, parent_space_id, created_at"

    private func spaceRow(_ stmt: OpaquePointer) -> SpaceRow {
        func text(_ i: Int32) -> String {
            sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
        }
        return SpaceRow(
            spaceID: text(0), title: text(1), titleSource: text(2), kind: text(3),
            parentSpaceID: sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : text(4),
            createdAt: text(5))
    }

    /// Creates a space. `title` is the identity; `titleSource` records its origin:
    /// folder name ('filename'), in-document title ('document'), or human ('human').
    @discardableResult
    public func createSpace(
        title: String, kind: String = "collection", titleSource: String = "human",
        parentSpaceID: String? = nil
    ) throws -> SpaceRow {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw DatabaseError.sql("createSpace: empty title")
        }
        let spaceID = "space-" + UUID().uuidString.lowercased()
        try execBinding("""
        INSERT INTO spaces(space_id, title, title_source, kind, parent_space_id, created_at)
        VALUES(?,?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, spaceID)
            try bind(stmt, 2, name)
            try bind(stmt, 3, titleSource)
            try bind(stmt, 4, kind)
            try bind(stmt, 5, parentSpaceID)
            try bind(stmt, 6, Self.stamp(Date()))
        }
        guard let row = try space(id: spaceID) else {
            throw DatabaseError.sql("createSpace: row missing after write")
        }
        return row
    }

    public func space(id spaceID: String) throws -> SpaceRow? {
        let stmt = try prepare("SELECT \(Self.spaceColumns) FROM spaces WHERE space_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, spaceID)
        guard try stepRowOrDone(stmt) else { return nil }
        return spaceRow(stmt)
    }

    /// Which space a root is currently attached to.
    public func space(forRoot rootID: String) throws -> SpaceRow? {
        let stmt = try prepare("""
        SELECT s.space_id, s.title, s.title_source, s.kind,
               s.parent_space_id, s.created_at
          FROM roots r JOIN spaces s ON s.space_id = r.space_id
         WHERE r.root_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        guard try stepRowOrDone(stmt) else { return nil }
        return spaceRow(stmt)
    }

    /// Attaches a root to a space. Used when the user confirms a move: same space,
    /// new directory; identity, title, and history stay in place.
    public func setRootSpace(rootID: String, spaceID: String?) throws {
        let changed = try execBinding("UPDATE roots SET space_id=? WHERE root_id=?;") { stmt in
            try bind(stmt, 1, spaceID)
            try bind(stmt, 2, rootID)
        }
        guard changed == 1 else {
            throw DatabaseError.sql("setRootSpace: no root \(rootID)")
        }
    }

    public func listSpaces() throws -> [SpaceRow] {
        let stmt = try prepare(
            "SELECT \(Self.spaceColumns) FROM spaces ORDER BY title, space_id;")
        defer { sqlite3_finalize(stmt) }
        var rows: [SpaceRow] = []
        while try stepRowOrDone(stmt) { rows.append(spaceRow(stmt)) }
        return rows
    }

    // MARK: - Room maintenance (manual operations)

    /// What a room holds: external directories, turn ownership, session ownership.
    /// Checked first: a room is ownership, not content, so delete never cascades.
    public struct SpaceOccupancy: Equatable, Sendable {
        public let roots: Int
        public let turns: Int
        public let sessions: Int
        public var total: Int { roots + turns + sessions }
    }

    public func spaceOccupancy(_ spaceID: String) throws -> SpaceOccupancy {
        func count(_ sql: String) throws -> Int {
            let stmt = try prepare(sql)
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, spaceID)
            guard try stepRowOrDone(stmt) else {
                throw DatabaseError.sql("spaceOccupancy: SELECT COUNT(*) returned no row")
            }
            return Int(sqlite3_column_int64(stmt, 0))
        }
        // `space_turns` is not created here — tools/assign_turn_spaces.py owns it.
        // On a database where that tool has not run the table is absent; turn
        // ownership then reads as 0, and must not fail status reads or room deletes.
        let hasTurnLedger = try tableExists("space_turns")
        return SpaceOccupancy(
            roots: try count("SELECT COUNT(*) FROM roots WHERE space_id=?;"),
            turns: hasTurnLedger
                ? try count("SELECT COUNT(*) FROM space_turns WHERE space_id=?;") : 0,
            sessions: try count("SELECT COUNT(*) FROM agent_sessions WHERE space_id=?;"))
    }

    /// Deletes empty rooms only; a non-empty room throws its occupancy count for the UI.
    /// No cascade: reading "delete room" as "delete content" is an irreversible leap.
    public func deleteEmptySpace(_ spaceID: String) throws {
        try transaction {
            let occupancy = try spaceOccupancy(spaceID)
            guard occupancy.total == 0 else {
                throw DatabaseError.sql(
                    "deleteEmptySpace: \(spaceID) still holds roots=\(occupancy.roots) "
                        + "turns=\(occupancy.turns) sessions=\(occupancy.sessions)")
            }
            let changed = try execBinding("DELETE FROM spaces WHERE space_id=?;") {
                try bind($0, 1, spaceID)
            }
            guard changed == 1 else {
                throw DatabaseError.sql("deleteEmptySpace: no space \(spaceID)")
            }
        }
    }

    /// Renames a room. A room is a label; renaming relabels it.
    /// `titleSource` becomes human so later automatic naming cannot overwrite it.
    public func renameSpace(_ spaceID: String, title: String, titleSource: String = "human")
        throws
    {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw DatabaseError.sql("renameSpace: empty title")
        }
        let changed = try execBinding(
            "UPDATE spaces SET title=?, title_source=? WHERE space_id=?;"
        ) {
            try bind($0, 1, name)
            try bind($0, 2, titleSource)
            try bind($0, 3, spaceID)
        }
        guard changed == 1 else {
            throw DatabaseError.sql("renameSpace: no space \(spaceID)")
        }
    }

    /// Who takes over a room's ownership before that room name is deleted.
    ///
    /// Existing names win, in order: same-axis room (when the database carries an axis
    /// column) → "Other" → the room with most members. Nil when none fits, so the UI
    /// can offer "create a room" or "rename this name" rather than dangling ownership.
    public func spaceDeletionTarget(for spaceID: String) throws -> SpaceRow? {
        let others = try listSpaces().filter { $0.spaceID != spaceID }
        guard !others.isEmpty else { return nil }

        // Same axis: `axis` comes from an external tool; absent, this step is skipped.
        if try columnExists("spaces", "axis"), let axis = try spaceAxis(spaceID),
            !axis.isEmpty
        {
            for candidate in others {
                if try spaceAxis(candidate.spaceID) == axis {
                    return candidate
                }
            }
        }
        if let fallback = others.first(where: { $0.spaceID == "space-room-other" }) {
            return fallback
        }
        var best: (row: SpaceRow, total: Int)?
        for candidate in others {
            let total = try spaceOccupancy(candidate.spaceID).total
            if best == nil || total > best!.total {
                best = (candidate, total)
            }
        }
        // All empty still returns one: a name must land on a room, so pick the first.
        return best?.row ?? others.first
    }

    /// Current `spaces.axis` value, nil when an external tool has not added the column.
    public func spaceAxis(_ spaceID: String) throws -> String? {
        try beforeSpaceAxisLookupForTesting?(spaceID)
        guard try columnExists("spaces", "axis") else { return nil }
        let stmt = try prepare("SELECT axis FROM spaces WHERE space_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, spaceID)
        guard try stepRowOrDone(stmt) else { return nil }
        guard sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
        return String(cString: sqlite3_column_text(stmt, 0))
    }

    public struct SpaceMergeReport: Equatable, Sendable {
        public let movedRoots: Int
        public let movedTurns: Int
        public let movedSessions: Int
        /// Turns already attached to the target room that need no move.
        public let absorbedTurns: Int
    }

    /// Moves all of source's ownership to target, then deletes the now-empty source.
    /// `space_turns`' key includes `space_id`, so a turn can belong to two rooms at once:
    /// `INSERT OR IGNORE` before `DELETE` avoids key collisions without dropping ownership.
    /// Source occupancy must re-read zero afterwards, else the transaction rolls back.
    @discardableResult
    public func mergeSpace(source sourceID: String, into targetID: String) throws
        -> SpaceMergeReport
    {
        guard sourceID != targetID else {
            throw DatabaseError.sql("mergeSpace: source and target are the same space")
        }
        guard try space(id: sourceID) != nil else {
            throw DatabaseError.sql("mergeSpace: no source \(sourceID)")
        }
        guard try space(id: targetID) != nil else {
            throw DatabaseError.sql("mergeSpace: no target \(targetID)")
        }
        try ensureRoomSchema()
        return try transactionResult {
            try beforeMergeSpaceAbsorbedCountForTesting?()
            let absorbed: Int
            do {
                let stmt = try prepare("""
                SELECT COUNT(*) FROM space_turns s
                 WHERE s.space_id=?
                   AND EXISTS (SELECT 1 FROM space_turns t
                                WHERE t.space_id=?
                                  AND t.session_id=s.session_id
                                  AND t.turn_index=s.turn_index);
                """)
                defer { sqlite3_finalize(stmt) }
                try bind(stmt, 1, sourceID)
                try bind(stmt, 2, targetID)
                absorbed = try stepRowOrDone(stmt)
                    ? Int(sqlite3_column_int64(stmt, 0)) : 0
            }
            let copied = try execBinding("""
                INSERT OR IGNORE INTO space_turns(
                    session_id, turn_index, space_id, assigned_by, assigned_at)
                SELECT session_id, turn_index, ?, assigned_by, assigned_at
                  FROM space_turns WHERE space_id=?;
                """) {
                    try bind($0, 1, targetID)
                    try bind($0, 2, sourceID)
            }
            _ = try execBinding("DELETE FROM space_turns WHERE space_id=?;") {
                try bind($0, 1, sourceID)
            }
            let roots = try execBinding("UPDATE roots SET space_id=? WHERE space_id=?;") {
                try bind($0, 1, targetID)
                try bind($0, 2, sourceID)
            }
            let sessions = try execBinding(
                "UPDATE agent_sessions SET space_id=? WHERE space_id=?;"
            ) {
                try bind($0, 1, targetID)
                try bind($0, 2, sourceID)
            }
            let leftover = try spaceOccupancy(sourceID)
            guard leftover.total == 0 else {
                throw DatabaseError.sql(
                    "mergeSpace: source still holds \(leftover.total) after move")
            }
            // Hand the name and criteria to the target. Without an alias, the next full
            // pass recreates the source room from its criteria—merged, then regrown.
            // Existing aliases to the source follow; no merge chain dangles.
            _ = try execBinding("""
            UPDATE space_room_aliases SET target_space_id=? WHERE target_space_id=?;
            """) {
                try bind($0, 1, targetID)
                try bind($0, 2, sourceID)
            }
            if let rule = try roomRulePattern(forSpaceID: sourceID) {
                try execBinding("""
                INSERT INTO space_room_aliases(
                    source_id, target_space_id, axis, pattern, merged_at)
                VALUES(?,?,?,?,?)
                ON CONFLICT(source_id) DO UPDATE SET
                    target_space_id=excluded.target_space_id,
                    axis=excluded.axis, pattern=excluded.pattern,
                    merged_at=excluded.merged_at;
                """) {
                    try bind($0, 1, sourceID)
                    try bind($0, 2, targetID)
                    try bind($0, 3, rule.axis)
                    try bind($0, 4, rule.pattern)
                    try bind($0, 5, Self.stamp(Date()))
                }
            }
            _ = try execBinding("DELETE FROM spaces WHERE space_id=?;") {
                try bind($0, 1, sourceID)
            }
            return SpaceMergeReport(
                movedRoots: roots, movedTurns: copied, movedSessions: sessions,
                absorbedTurns: absorbed)
        }
    }

    // MARK: - One-time upfront closeout: turns into rooms / source time backfill
    //
    // The App runs these two itself: tools/assign_turn_spaces.py and
    // tools/backfill_source_time.py remain usable; the cloud proxy path relies on them.
    // With rules only in scripts, Refresh Status has nothing to call—the button
    // needs an in-app path when no terminal is open.
    //
    // Boundary: this backfills **history** (one-time). New turns get summaries/keywords
    // from `TurnDigestScheduler.schedule`; that is incremental, not this path.

    /// Criteria for conversation rooms. Product axes live here; client/project
    /// directory criteria are **not hardcoded**—read from `kind='directory' AND
    /// axis IS NOT NULL`. Directory names in code leak and cost a code change each.
    private static let contentRoomRules:
        [(id: String, title: String, axis: String, pattern: String)] = [
            ("space-room-simigo", "SimiGo", "project",
             #"simigo|SettingsView|HTTPServer|McpClient|chat_round"#),
            ("space-room-local-inference", "本地推理", "nature",
             #"NativeMLX|^MLX$|mlx-swift|GGUF|llama|量化|显存|KVCache|^KV$|MoE|^MTP$"#),
            ("space-room-is", "信息空间", "nature",
             #"信息空间|拓扑|结算|is_objects|turn_digests|检索"#),
        ]
    private static let directoryBusinessWords = "合同|招标|考核|造价"
    /// A conversation needs this many hits to qualify as the default room for its
    /// unhit turns, and must be 10% of its turns. Otherwise 17 SimiGo mentions in
    /// 475 turns pull the session in—a passing mention, not ownership.
    private static let roomMajorityMinHits = 3
    private static let roomMajorityMinShare = 0.10

    private struct RoomRule {
        let id: String
        let title: String
        let axis: String
        let regex: NSRegularExpression
    }

    private struct TurnKey: Hashable {
        let session: String
        let turn: Int
    }

    public struct TurnSpaceReport: Equatable, Sendable {
        public let turns: Int
        public let keywordHits: Int
        public let rowsWritten: Int
        public let byRoom: [String: Int]
        public let bySource: [String: Int]
        public let dryRun: Bool
    }

    private static func compileRoomRule(_ pattern: String) throws -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        } catch {
            throw DatabaseError.sql("房间判据不是合法正则：\(pattern)")
        }
    }

    private static func ruleMatches(_ regex: NSRegularExpression, _ term: String) -> Bool {
        regex.firstMatch(in: term, range: NSRange(term.startIndex..., in: term)) != nil
    }

    /// Directory-room criteria: strip the title's numeric prefix and extension, add
    /// generic terms like “contract”/“tender” are not identities; code keeps them.
    private func directoryRoomRules() throws -> [(id: String, title: String, axis: String)] {
        let stmt = try prepare("""
        SELECT space_id, title, axis FROM spaces
         WHERE kind='directory' AND axis IS NOT NULL
         ORDER BY created_at, space_id;
        """)
        defer { sqlite3_finalize(stmt) }
        var rows: [(String, String, String)] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            rows.append((text(0), text(1), text(2)))
        }
        return rows
    }

    /// `26.<name>.md` becomes `<name>`: the leading number and the extension are
    /// page numbering, not content.
    private static func directoryRoomPattern(_ title: String) -> String {
        var core = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = core.range(
            of: #"^\s*\d+\s*[.、．_\-]\s*"#, options: .regularExpression) {
            core.removeSubrange(r)
        }
        if let r = core.range(of: #"\.[A-Za-z0-9]{1,5}$"#, options: .regularExpression) {
            core.removeSubrange(r)
        }
        core = core.trimmingCharacters(in: .whitespacesAndNewlines)
        return [NSRegularExpression.escapedPattern(for: core), directoryBusinessWords]
            .filter { !$0.isEmpty }
            .joined(separator: "|")
    }

    /// Reuse an existing room by id, then title (directory rooms accept turns too);
    /// create if neither matches. Rooms get `title_source='content'`, not human-named.
    private func resolveRoom(id: String, title: String, axis: String) throws -> String {
        if try space(id: id) != nil {
            _ = try execBinding("UPDATE spaces SET axis=COALESCE(axis,?) WHERE space_id=?;") {
                try bind($0, 1, axis)
                try bind($0, 2, id)
            }
            return id
        }
        let byTitle = try prepare("SELECT space_id FROM spaces WHERE title=? LIMIT 1;")
        try bind(byTitle, 1, title)
        if try stepRowOrDone(byTitle), let c = sqlite3_column_text(byTitle, 0) {
            let existing = String(cString: c)
            sqlite3_finalize(byTitle)
            _ = try execBinding("UPDATE spaces SET axis=COALESCE(axis,?) WHERE space_id=?;") {
                try bind($0, 1, axis)
                try bind($0, 2, existing)
            }
            return existing
        }
        sqlite3_finalize(byTitle)
        _ = try execBinding("""
        INSERT INTO spaces(
            space_id, title, title_source, kind, parent_space_id, created_at, axis)
        VALUES(?,?,'content','session',NULL,?,?);
        """) {
            try bind($0, 1, id)
            try bind($0, 2, title)
            try bind($0, 3, Self.stamp(Date()))
            try bind($0, 4, axis)
        }
        return id
    }

    /// Assign each turn to rooms by **content** (not source, not agent: who wrote it
    /// does not matter; what it says decides the room). At most one room per axis per
    /// turn—it can sit on project and nature axes at once; axes are flat, not nested.
    ///
    /// “One room per axis” is guaranteed by the writer: clear this turn, then rewrite it
    /// from this judgment. `assigned_by` records only how the judgment arose (content /
    /// inherit / other). Human actions stay at the room layer (create / rename / merge /
    /// delete name / attach directory); no manual entry assigns a turn to a room—the
    /// criteria here decide. `space_turns` and `spaces.axis` are created here alongside
    /// the criteria; scripts use `CREATE IF NOT EXISTS`, so both can run together.
    func ensureRoomSchema() throws {
        // Creating tables is a write: cache “already created” so replay stays read-only
        // under another's lock; otherwise each replay hits DDL first and backoff never runs.
        if roomSchemaReady { return }
        try rawExec( """
        CREATE TABLE IF NOT EXISTS space_turns(
            session_id TEXT NOT NULL,
            turn_index INTEGER NOT NULL,
            space_id TEXT NOT NULL REFERENCES spaces(space_id),
            assigned_by TEXT NOT NULL,
            assigned_at TEXT NOT NULL,
            PRIMARY KEY(session_id, turn_index, space_id));
        CREATE INDEX IF NOT EXISTS idx_space_turns_space
            ON space_turns(space_id, session_id, turn_index);

        -- 合并过的房间：源房间没了，但它的判据词不能跟着没。若下一次判断
        -- 还按源的原判据跑，源就会被原样再造出来，合并等于没做。这里把源
        -- 的判据记成目标的别名：这些词的命中仍算在目标头上。
        CREATE TABLE IF NOT EXISTS space_room_aliases(
            source_id TEXT PRIMARY KEY,
            target_space_id TEXT NOT NULL,
            axis TEXT NOT NULL,
            pattern TEXT NOT NULL,
            merged_at TEXT NOT NULL);

        -- 增量归属失败的持久化待重试记录（#187）：`assignTurnSpace` 撞上
        -- SQLITE_BUSY 时摘要已落库、归属没写上，这里记一行，任何一次后续
        -- 写入/启动都会重放。PRIMARY KEY 天然去重：同一轮反复失败只累计
        -- attempts，不积行。
        CREATE TABLE IF NOT EXISTS space_assignment_retry(
            session_id TEXT NOT NULL,
            turn_index INTEGER NOT NULL,
            attempts INTEGER NOT NULL DEFAULT 0,
            last_error TEXT,
            failed_at TEXT NOT NULL,
            next_attempt_at TEXT,
            PRIMARY KEY(session_id, turn_index));
        """)
        if try !columnExists("spaces", "axis") {
            try rawExec( "ALTER TABLE spaces ADD COLUMN axis TEXT;")
        }
        if try !columnExists("space_assignment_retry", "next_attempt_at") {
            // Tables can lack this column; backoff needs it, so add it when missing.
            try Self.rawExec(
                handle, "ALTER TABLE space_assignment_retry ADD COLUMN next_attempt_at TEXT;")
        }
        roomSchemaReady = true
    }

    /// Criteria in force: product axes plus directory rooms with a database axis.
    private func roomRules() throws -> (rules: [RoomRule], titles: [String: String]) {
        let aliases = try roomAliases()
        let mergedAway = Set(aliases.map(\.source))
        // Words for one room on one axis merge into one rule before scoring; split,
        // they score apart, and merged plus own words each face a third room and lose.
        var words: [String: (id: String, title: String, axis: String,
                             patterns: [String])] = [:]
        var order: [String] = []
        func add(_ id: String, _ title: String, _ axis: String, _ pattern: String) {
            let key = id + "\u{1}" + axis
            if var entry = words[key] {
                entry.patterns.append(pattern)
                words[key] = entry
            } else {
                words[key] = (id, title, axis, [pattern])
                order.append(key)
            }
        }
        for r in Self.contentRoomRules where !mergedAway.contains(r.id) {
            add(r.id, r.title, r.axis, r.pattern)
        }
        for room in try directoryRoomRules() where !mergedAway.contains(room.id) {
            add(room.id, room.title, room.axis, Self.directoryRoomPattern(room.title))
        }
        // A merged-away room hands its criterion word to the target.
        for alias in aliases {
            add(alias.target, alias.title, alias.axis, alias.pattern)
        }

        var rules: [RoomRule] = []
        var titles: [String: String] = [:]
        // First-come-first-served: ties go to the earlier entrant, so order matters.
        for key in order {
            guard let entry = words[key] else { continue }
            let pattern = entry.patterns.count == 1
                ? entry.patterns[0]
                : entry.patterns.map { "(\($0))" }.joined(separator: "|")
            rules.append(RoomRule(id: entry.id, title: entry.title, axis: entry.axis,
                                  regex: try Self.compileRoomRule(pattern)))
            titles[entry.id] = entry.title
        }
        titles["space-room-other"] = "其他"
        return (rules, titles)
    }

    private struct RoomAlias {
        let source: String
        let target: String
        let title: String
        let axis: String
        let pattern: String
    }

    /// Merged rooms: source → target plus the source's criterion word at merge time.
    /// An alias whose target is gone is skipped; mergeSpace normally retargets it.
    private func roomAliases() throws -> [RoomAlias] {
        guard try tableExists("space_room_aliases") else { return [] }
        let stmt = try prepare("""
        SELECT a.source_id, a.target_space_id, s.title, a.axis, a.pattern
          FROM space_room_aliases a JOIN spaces s ON s.space_id=a.target_space_id
         ORDER BY a.merged_at, a.source_id;
        """)
        defer { sqlite3_finalize(stmt) }
        var out: [RoomAlias] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            out.append(RoomAlias(source: text(0), target: text(1), title: text(2),
                                 axis: text(3), pattern: text(4)))
        }
        return out
    }

    /// The word by which this room is selected. A room with no criterion returns nil:
    /// deleting it cannot change the next decision, so no alias needs to be kept.
    private func roomRulePattern(forSpaceID id: String) throws
        -> (axis: String, pattern: String)?
    {
        if let builtin = Self.contentRoomRules.first(where: { $0.id == id }) {
            return (builtin.axis, builtin.pattern)
        }
        let stmt = try prepare("""
        SELECT title, axis FROM spaces
         WHERE space_id=? AND kind='directory' AND axis IS NOT NULL;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, id)
        guard try stepRowOrDone(stmt),
              let title = sqlite3_column_text(stmt, 0),
              let axis = sqlite3_column_text(stmt, 1) else { return nil }
        return (String(cString: axis),
                Self.directoryRoomPattern(String(cString: title)))
    }

    /// The keywords of one turn, one word per row.
    private func turnKeywords(sessionID: String, turnIndex: Int) throws -> [String] {
        guard try tableExists("turn_keywords") else { return [] }
        let stmt = try prepare("""
        SELECT k.term FROM turn_keywords tk JOIN keywords k USING(keyword_id)
         WHERE tk.session_id=? AND tk.turn_index=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turnIndex))
        var terms: [String] = []
        while try stepRowOrDone(stmt) {
            if let c = sqlite3_column_text(stmt, 0) { terms.append(String(cString: c)) }
        }
        return terms
    }

    /// Element key digests, one read per session. A render request differs by a few
    /// elements; per-key SQL splits one prefill into dozens of queries, so scan all.
    public func elementDigests(sessionID: String) throws -> [String: String] {
        guard try tableExists("element_digests") else { return [:] }
        let stmt = try prepare("""
        SELECT element_key, digest FROM element_digests WHERE session_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        var out: [String: String] = [:]
        while try stepRowOrDone(stmt) {
            guard let key = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }) else {
                continue
            }
            out[key] = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
        }
        return out
    }

    /// One leg: an assistant/tool element in the request array plus its call identity.
    ///
    /// A volatile-layer entity: tool-call arguments and results live only in the
    /// client array and exist nowhere else once the request ends. Its key, mechanical
    /// digest, and call_id / name / kind are recorded so that what this leg carried
    /// in, which call it belongs to, and which sha holds the result body stay answerable.
    public struct ElementLeg: Sendable {
        public let key: String
        public let role: String
        public let kind: String
        public let textSHA256: String
        public let digest: String
        public let bytesIn: Int
        public let bytesOut: Int
        public let callID: String?
        public let name: String?

        public init(
            key: String, role: String, kind: String, textSHA256: String,
            digest: String, bytesIn: Int, bytesOut: Int,
            callID: String?, name: String?
        ) {
            self.key = key; self.role = role; self.kind = kind
            self.textSHA256 = textSHA256; self.digest = digest
            self.bytesIn = bytesIn; self.bytesOut = bytesOut
            self.callID = callID; self.name = name
        }
    }

    /// Registers every leg in this request into the volatile table, folded or not.
    ///
    /// Same table and primary key as `storeElementDigests`: content-addressed, so a
    /// leg seen again hits DO NOTHING. The write never changes the bytes sent; it only
    /// records that the leg existed, its digest, and its call — folding comes later.
    public func storeElementLegs(
        sessionID: String, legs: [ElementLeg]
    ) throws {
        guard !legs.isEmpty else { return }
        guard try tableExists("element_digests") else { return }
        let now = Self.stamp(Date())
        try transaction {
            for leg in legs {
                try execBinding("""
                INSERT INTO element_digests(
                    session_id, element_key, role, text_sha256, digest,
                    bytes_in, bytes_out, lane, created_at,
                    call_id, name, kind)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(session_id, element_key) DO NOTHING;
                """) { stmt in
                    try bind(stmt, 1, sessionID)
                    try bind(stmt, 2, leg.key)
                    try bind(stmt, 3, leg.role)
                    try bind(stmt, 4, leg.textSHA256)
                    try bind(stmt, 5, leg.digest)
                    try bind(stmt, 6, Int64(leg.bytesIn))
                    try bind(stmt, 7, Int64(leg.bytesOut))
                    try bind(stmt, 8, "mechanical")
                    try bind(stmt, 9, now)
                    if let callID = leg.callID { try bind(stmt, 10, callID) }
                    else { sqlite3_bind_null(stmt, 10) }
                    if let name = leg.name { try bind(stmt, 11, name) }
                    else { sqlite3_bind_null(stmt, 11) }
                    try bind(stmt, 12, leg.kind)
                }
            }
        }
    }

    /// Reads back this session's legs; by call_id a call pairs with its result.
    public func elementLegRows(
        sessionID: String
    ) throws -> [(key: String, kind: String, role: String,
                 callID: String?, name: String?, bytesIn: Int, digest: String)] {
        guard try tableExists("element_digests") else { return [] }
        let stmt = try prepare("""
        SELECT element_key, COALESCE(kind,''), role, call_id, name,
               bytes_in, digest
          FROM element_digests WHERE session_id=? ORDER BY rowid;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        var out: [(String, String, String, String?, String?, Int, String)] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            out.append((
                text(0) ?? "", text(1) ?? "", text(2) ?? "",
                text(3), text(4), Int(sqlite3_column_int64(stmt, 5)),
                text(6) ?? ""))
        }
        return out.map {
            (key: $0.0, kind: $0.1, role: $0.2, callID: $0.3,
             name: $0.4, bytesIn: $0.5, digest: $0.6)
        }
    }

    /// A digest is written once: a repeated key hits DO NOTHING. Rewritten bytes make
    /// a new key, orphaning the stale row harmlessly; a table drop undoes everything.
    public func storeElementDigests(
        sessionID: String,
        rows: [(key: String, role: String, textSHA256: String,
               digest: String, bytesIn: Int, bytesOut: Int)]
    ) throws {
        guard !rows.isEmpty else { return }
        let now = Self.stamp(Date())
        try transaction {
            for row in rows {
                try execBinding("""
                INSERT INTO element_digests(
                    session_id, element_key, role, text_sha256, digest,
                    bytes_in, bytes_out, lane, created_at)
                VALUES(?,?,?,?,?,?,?,?,?)
                ON CONFLICT(session_id, element_key) DO NOTHING;
                """) { stmt in
                    try bind(stmt, 1, sessionID)
                    try bind(stmt, 2, row.key)
                    try bind(stmt, 3, row.role)
                    try bind(stmt, 4, row.textSHA256)
                    try bind(stmt, 5, row.digest)
                    try bind(stmt, 6, Int64(row.bytesIn))
                    try bind(stmt, 7, Int64(row.bytesOut))
                    try bind(stmt, 8, "mechanical")
                    try bind(stmt, 9, now)
                }
            }
        }
    }

    /// Request shape: sender, size, folded amount, what the last turn dropped.
    ///
    /// In the database, not a file: `prompt_shapes` sits beside the ledger, digests,
    /// settlements, so reading it needs no second tool.
    ///
    /// One row per agent, so `agentID` is the key: the probe asks
    /// `hasPromptShape(agentID:)` before it walks the array, and the unique index
    /// makes the invariant hold even when two first requests race.
    public func recordPromptShape(
        agentID: String?, sessionID: String, model: String?, windowTokens: Int?,
        messages: Int, chars: Int, liveElements: Int, knownElements: Int,
        dropped: Int, replaced: Int, prevMissing: Int?, prevLive: Int?,
        reset: Bool, firstUser: String,
        window: (start: Int, end: Int)?,
        itemsJSON: String, rolesJSON: String
    ) throws {
        guard try tableExists("prompt_shapes") else { return }
        try execBinding("""
        INSERT OR IGNORE INTO prompt_shapes(
            agent_id, session_id, recorded_at, model, window_tokens, messages, chars,
            live_elements, known_elements, dropped, replaced, prev_missing,
            prev_live, reset, first_user, window_start, window_end,
            items_json, roles_json)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
        """) { stmt in
            // No declared agent: its session id is the next-best identity, so an
            // undeclared client still gets one shape instead of one per request.
            try bind(stmt, 1, agentID ?? sessionID)
            try bind(stmt, 2, sessionID)
            try bind(stmt, 3, Self.stamp(Date()))
            if let model { try bind(stmt, 4, model) } else { sqlite3_bind_null(stmt, 4) }
            if let windowTokens { try bind(stmt, 5, Int64(windowTokens)) }
            else { sqlite3_bind_null(stmt, 5) }
            try bind(stmt, 6, Int64(messages))
            try bind(stmt, 7, Int64(chars))
            try bind(stmt, 8, Int64(liveElements))
            try bind(stmt, 9, Int64(knownElements))
            try bind(stmt, 10, Int64(dropped))
            try bind(stmt, 11, Int64(replaced))
            if let prevMissing { try bind(stmt, 12, Int64(prevMissing)) }
            else { sqlite3_bind_null(stmt, 12) }
            if let prevLive { try bind(stmt, 13, Int64(prevLive)) }
            else { sqlite3_bind_null(stmt, 13) }
            try bind(stmt, 14, Int64(reset ? 1 : 0))
            try bind(stmt, 15, firstUser)
            if let window { try bind(stmt, 16, Int64(window.start)) }
            else { sqlite3_bind_null(stmt, 16) }
            if let window { try bind(stmt, 17, Int64(window.end)) }
            else { sqlite3_bind_null(stmt, 17) }
            try bind(stmt, 18, itemsJSON)
            try bind(stmt, 19, rolesJSON)
        }
    }

    /// Whether this agent's shape is already on file. The probe asks before it
    /// walks and serializes the array; a later request would only repeat it.
    public func hasPromptShape(agentID: String) throws -> Bool {
        guard try tableExists("prompt_shapes") else { return false }
        let stmt = try prepare(
            "SELECT 1 FROM prompt_shapes WHERE agent_id=? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, agentID)
        return try stepRowOrDone(stmt)
    }

    /// One row read of a request shape. It is consumable by humans and other tools, so
    /// this is a synchronous read; callers never write their own SQL.
    public struct PromptShapeRow: Sendable {
        public let recordedAt: String
        public let messages: Int
        public let chars: Int
        public let liveElements: Int
        public let dropped: Int
        public let replaced: Int
        public let prevMissing: Int?
        public let prevLive: Int?
        public let reset: Bool
        public let firstUser: String
        public let windowStart: Int?
        public let windowEnd: Int?
        public let itemsJSON: String
        public let rolesJSON: String
    }

    public func promptShapes(
        sessionID: String, limit: Int = 200
    ) throws -> [PromptShapeRow] {
        guard try tableExists("prompt_shapes") else { return [] }
        let stmt = try prepare("""
        SELECT recorded_at, messages, chars, live_elements, dropped, replaced,
               prev_missing, prev_live, reset, first_user, window_start,
               window_end, items_json, roles_json
        FROM prompt_shapes WHERE session_id=?
        ORDER BY shape_id LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(limit))
        var out: [PromptShapeRow] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            func optInt(_ i: Int32) -> Int? {
                sqlite3_column_type(stmt, i) == SQLITE_NULL
                    ? nil : Int(sqlite3_column_int64(stmt, i))
            }
            out.append(PromptShapeRow(
                recordedAt: text(0),
                messages: optInt(1) ?? 0,
                chars: optInt(2) ?? 0,
                liveElements: optInt(3) ?? 0,
                dropped: optInt(4) ?? 0,
                replaced: optInt(5) ?? 0,
                prevMissing: optInt(6),
                prevLive: optInt(7),
                reset: (optInt(8) ?? 0) != 0,
                firstUser: text(9),
                windowStart: optInt(10),
                windowEnd: optInt(11),
                itemsJSON: text(12),
                rolesJSON: text(13)))
        }
        return out
    }

    /// Drop digests for elements of this session that are no longer in the client array.
    ///
    /// Element digests cover an ephemeral process: the agent does not resend
    /// intermediate tool turns, so leftover rows are never rendered and only waste
    /// space. Each turn deletes keys absent from request — cleanup, not a criterion.
    ///
    /// If an element returns to the array, its digest recomputes to the same bytes:
    /// the digest is deterministic; concurrent readers only lose a cache entry.
    ///
    /// Returns the deleted row count so callers can measure how many elements vanished.
    public func pruneElementDigests(
        sessionID: String, keeping keys: Set<String>
    ) throws -> Int {
        guard try tableExists("element_digests") else { return 0 }
        var stored: Set<String> = []
        do {
            let stmt = try prepare(
                "SELECT element_key FROM element_digests WHERE session_id=?;")
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, sessionID)
            while try stepRowOrDone(stmt) {
                if let c = sqlite3_column_text(stmt, 0) {
                    stored.insert(String(cString: c))
                }
            }
        }
        let stale = stored.subtracting(keys)
        guard !stale.isEmpty else { return 0 }
        // Delete in chunks: SQLite caps bind parameters (999), and 400 per batch stays
        // safe when one session accumulates thousands of tool turns.
        try transaction {
            let all = Array(stale)
            var cursor = 0
            while cursor < all.count {
                let chunk = Array(all[cursor..<min(cursor + 400, all.count)])
                cursor += chunk.count
                let marks = Array(repeating: "?", count: chunk.count)
                    .joined(separator: ",")
                try execBinding("""
                DELETE FROM element_digests
                WHERE session_id=? AND element_key IN (\(marks));
                """) { stmt in
                    try bind(stmt, 1, sessionID)
                    for (offset, key) in chunk.enumerated() {
                        try bind(stmt, Int32(offset + 2), key)
                    }
                }
            }
        }
        return stale.count
    }

    /// The digest body of one turn. Criteria read content, not just the labels on it.
    private func turnDigestText(sessionID: String, turnIndex: Int) throws -> String? {
        guard try tableExists("turn_digests") else { return nil }
        let stmt = try prepare("""
        SELECT digest FROM turn_digests WHERE session_id=? AND turn_index=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turnIndex))
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        let text = String(cString: c).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Room criteria read keywords plus digest body: labels alone, when they miss
    /// but the body is explicit, labels alone would file the turn under "other".
    private func turnEvidence(sessionID: String, turnIndex: Int) throws -> [String] {
        var terms = try turnKeywords(sessionID: sessionID, turnIndex: turnIndex)
        if let digest = try turnDigestText(sessionID: sessionID, turnIndex: turnIndex) {
            terms.append(digest)
        }
        return terms
    }

    /// Pick one winner per axis: the most hits. Axes with no hits are not returned.
    private func bestRooms(
        for terms: [String], rules: [RoomRule]
    ) -> [String: RoomRule] {
        var perAxis: [String: (n: Int, rule: RoomRule)] = [:]
        for rule in rules {
            var n = 0
            for term in terms where Self.ruleMatches(rule.regex, term) { n += 1 }
            guard n > 0 else { continue }
            if let best = perAxis[rule.axis], best.n >= n { continue }
            perAxis[rule.axis] = (n, rule)
        }
        return perAxis.mapValues { $0.rule }
    }

    /// Fetch a whole session's criteria tokens in one pass: turns from digest table,
    /// tokens from keywords, body from the digest; majority and repair share one fetch.
    private func sessionEvidence(sessionID: String) throws
        -> [(turn: Int, terms: [String])]
    {
        guard try tableExists("turn_digests") else { return [] }
        var turns: [Int] = []
        var termsByTurn: [Int: [String]] = [:]
        let digests = try prepare("""
        SELECT turn_index, digest FROM turn_digests
         WHERE session_id=? ORDER BY turn_index;
        """)
        defer { sqlite3_finalize(digests) }
        try bind(digests, 1, sessionID)
        while try stepRowOrDone(digests) {
            let turn = Int(sqlite3_column_int64(digests, 0))
            turns.append(turn)
            let raw = sqlite3_column_text(digests, 1).map { String(cString: $0) } ?? ""
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            termsByTurn[turn] = text.isEmpty ? [] : [text]
        }
        if try tableExists("turn_keywords") {
            let keywords = try prepare("""
            SELECT tk.turn_index, k.term
              FROM turn_keywords tk
              JOIN keywords k USING(keyword_id)
             WHERE tk.session_id=?
             ORDER BY tk.turn_index, k.term;
            """)
            defer { sqlite3_finalize(keywords) }
            try bind(keywords, 1, sessionID)
            while try stepRowOrDone(keywords) {
                let turn = Int(sqlite3_column_int64(keywords, 0))
                let term = sqlite3_column_text(keywords, 1)
                    .map { String(cString: $0) } ?? ""
                termsByTurn[turn, default: []].append(term)
            }
        }
        return turns.map { (turn: $0, terms: termsByTurn[$0] ?? []) }
    }

    /// Same session-majority rule as a full recompute, from each turn's criteria tokens
    /// rather than stored inherited rows: no cross-axis merge, no self-reinforcement.
    private func sessionMajorityRooms(
        in evidence: [(turn: Int, terms: [String])], rules: [RoomRule]
    ) throws -> [String: String] {
        guard !evidence.isEmpty else { return [:] }
        var counters: [String: [String: Int]] = [:]
        for entry in evidence {
            for (axis, rule) in bestRooms(for: entry.terms, rules: rules) {
                counters[axis, default: [:]][rule.id, default: 0] += 1
            }
        }

        var inherited: [String: String] = [:]
        for (axis, counter) in counters {
            let ranked = counter.sorted {
                $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key
            }
            guard let top = ranked.first,
                  top.value >= Self.roomMajorityMinHits,
                  Double(top.value) >= Self.roomMajorityMinShare * Double(evidence.count),
                  let rule = rules.first(where: { $0.id == top.key && $0.axis == axis })
            else { continue }
            inherited[axis] = try resolveRoom(
                id: rule.id, title: rule.title, axis: rule.axis)
        }
        return inherited
    }

    /// Incremental: a turn's digest and keywords are written, then it enters its room.
    ///
    /// An unassigned turn is unrecognized material: the next retrieval cannot find it.
    /// Criteria match the full pass; with no hit this turn, inherit only if that axis's
    /// same-session direct hits reach full majority threshold (at least 3 turns and a
    /// share of at least 10%), else file under "other". Returns axis → space_id.
    @discardableResult
    public func assignTurnSpace(sessionID: String, turnIndex: Int) throws -> [String: String] {
        try ensureRoomSchema()
        return try transactionResult {
            // A retry worker may have fetched this turn before a correction removed
            // its digest. Recheck under the assignment transaction: digestless turns
            // are not eligible for a room, even the fallback room.
            guard try turnHasDigest(sessionID: sessionID, turnIndex: turnIndex) else {
                try clearSpaceAssignmentArtifacts(sessionID: sessionID, turnIndex: turnIndex)
                return [:]
            }
            let (rules, _) = try roomRules()
            let evidence = try sessionEvidence(sessionID: sessionID)
            let picks = bestRooms(for: try turnEvidence(sessionID: sessionID,
                                                       turnIndex: turnIndex),
                                  rules: rules)
            var chosen: [String: String] = [:]
            var provenance: [String: String] = [:]
            var resolved: [String: String] = [:]
            for (axis, rule) in picks {
                if resolved[rule.id] == nil {
                    resolved[rule.id] = try resolveRoom(
                        id: rule.id, title: rule.title, axis: rule.axis)
                }
                chosen[axis] = resolved[rule.id]
                provenance[axis] = "content"
            }
            // Session majority runs each turn: it fills this turn's axes and re-judges
            // same-session turns now in "other" (see reconcileSessionAssignments).
            let inheritedRooms = try sessionMajorityRooms(in: evidence, rules: rules)
            for axis in ["project", "nature"] where chosen[axis] == nil {
                if let room = inheritedRooms[axis] {
                    chosen[axis] = room
                    provenance[axis] = "inherit"
                }
            }
            if chosen.isEmpty {
                if resolved["space-room-other"] == nil {
                    resolved["space-room-other"] = try resolveRoom(
                        id: "space-room-other", title: "其他", axis: "fallback")
                }
                chosen["fallback"] = resolved["space-room-other"]
                provenance["fallback"] = "other"
            }

            // Persist: clear this turn first — later keywords can change its room, and
            // stale rows would leave the same turn on one axis twice. Clear, then
            // write this pass's verdict; this site guarantees at most one row per axis.
            let stamp = Self.stamp(Date())
            _ = try execBinding("""
            DELETE FROM space_turns WHERE session_id=? AND turn_index=?;
            """) {
                try bind($0, 1, sessionID)
                try bind($0, 2, Int64(turnIndex))
            }
            let insert = try prepare("""
            INSERT INTO space_turns(
                session_id, turn_index, space_id, assigned_by, assigned_at)
            VALUES(?,?,?,?,?)
            ON CONFLICT(session_id, turn_index, space_id) DO UPDATE SET
                assigned_by=excluded.assigned_by, assigned_at=excluded.assigned_at;
            """)
            defer { sqlite3_finalize(insert) }
            beforeSpaceAssignmentInsertBindingsForTesting?()
            let byRank = ["content": 3, "other": 2, "inherit": 1]
            var rows: [String: String] = [:]
            for (axis, spaceID) in chosen {
                let by = provenance[axis] ?? "content"
                if rows[spaceID] == nil
                    || (byRank[by] ?? 0) > (byRank[rows[spaceID] ?? ""] ?? 0) {
                    rows[spaceID] = by
                }
            }
            for (spaceID, by) in rows {
                sqlite3_reset(insert)
                sqlite3_clear_bindings(insert)
                try bind(insert, 1, sessionID)
                try bind(insert, 2, Int64(turnIndex))
                try bind(insert, 3, spaceID)
                try bind(insert, 4, by)
                try bind(insert, 5, stamp)
                let insertRC = sqlite3_step(insert)
                guard insertRC == SQLITE_DONE else {
                    let failure = Self.sqliteFailure(handle, resultCode: insertRC)
                    throw failure
                }
            }
            // Assignment follows session evidence, not arrival order: a late majority
            // re-judges turns now in "other" on current criteria, like a full pass.
            try reconcileSessionAssignments(
                sessionID: sessionID, evidence: evidence, inherited: inheritedRooms,
                rules: rules, excludingTurn: turnIndex)
            return chosen
        }
    }

    /// Re-judges with current evidence in-session; a full recompute judges once. The
    /// incremental path has no such step, so early turns keep their stale "Other". It
    /// rewrites only rows whose criterion differs; unchanged rows keep assigned_at.
    /// A growing majority converges upward; a vanishing one waits for a full rebuild.
    private func reconcileSessionAssignments(
        sessionID: String,
        evidence: [(turn: Int, terms: [String])],
        inherited: [String: String],
        rules: [RoomRule],
        excludingTurn: Int
    ) throws {
        guard !inherited.isEmpty else { return }
        var existing: [Int: [String: String]] = [:]
        let rowsStmt = try prepare("""
        SELECT turn_index, space_id, assigned_by FROM space_turns
         WHERE session_id=?;
        """)
        defer { sqlite3_finalize(rowsStmt) }
        try bind(rowsStmt, 1, sessionID)
        while try stepRowOrDone(rowsStmt) {
            let turn = Int(sqlite3_column_int64(rowsStmt, 0))
            let space = sqlite3_column_text(rowsStmt, 1).map { String(cString: $0) } ?? ""
            let by = sqlite3_column_text(rowsStmt, 2).map { String(cString: $0) } ?? ""
            existing[turn, default: [:]][space] = by
        }

        let byRank = ["content": 3, "other": 2, "inherit": 1]
        let stamp = Self.stamp(Date())
        for entry in evidence where entry.turn != excludingTurn {
            var perAxis: [String: (room: String, by: String)] = [:]
            for (axis, rule) in bestRooms(for: entry.terms, rules: rules) {
                perAxis[axis] = (rule.id, "content")
            }
            for axis in ["project", "nature"] where perAxis[axis] == nil {
                if let room = inherited[axis] { perAxis[axis] = (room, "inherit") }
            }
            if perAxis.isEmpty {
                perAxis["fallback"] = ("space-room-other", "other")
            }
            // A merged room occupies both axes: one row per turn, strongest source wins.
            var target: [String: String] = [:]
            for pick in perAxis.values {
                if target[pick.room] == nil
                    || (byRank[pick.by] ?? 0) > (byRank[target[pick.room] ?? ""] ?? 0) {
                    target[pick.room] = pick.by
                }
            }
            guard target != (existing[entry.turn] ?? [:]) else { continue }

            // space_turns has a foreign key: insert the room before its rows.
            for roomID in target.keys {
                if let rule = rules.first(where: { $0.id == roomID }) {
                    _ = try resolveRoom(id: rule.id, title: rule.title, axis: rule.axis)
                } else if roomID == "space-room-other" {
                    _ = try resolveRoom(
                        id: "space-room-other", title: "其他", axis: "fallback")
                }
            }
            _ = try execBinding("""
            DELETE FROM space_turns WHERE session_id=? AND turn_index=?;
            """) {
                try bind($0, 1, sessionID)
                try bind($0, 2, Int64(entry.turn))
            }
            for (spaceID, by) in target {
                _ = try execBinding("""
                INSERT INTO space_turns(
                    session_id, turn_index, space_id, assigned_by, assigned_at)
                VALUES(?,?,?,?,?);
                """) {
                    try bind($0, 1, sessionID)
                    try bind($0, 2, Int64(entry.turn))
                    try bind($0, 3, spaceID)
                    try bind($0, 4, by)
                    try bind($0, 5, stamp)
                }
            }
        }
    }


    // MARK: - Space-assignment retry queue

    /// Outcome of recording an assignment failure. Stale sources are discarded,
    /// not counted as retryable work; an assignment completed by another worker
    /// is reported as success rather than re-enqueued.
    private enum SpaceAssignmentFailureDisposition {
        case retryRecorded
        case staleSourceDiscarded
        case alreadyAssigned
    }

    /// A retry batch report distinguishes completed assignments, stale-source discards,
    /// and failures that remain durably queued.
    public struct SpaceAssignmentRetryReport: Equatable, Sendable {
        public let retried: Int
        public let succeeded: Int
        public let stillPending: Int
        public let staleDiscarded: Int
        public let deferred: Int
        public let abandoned: Int

        public var isEmpty: Bool {
            retried == 0 && stillPending == 0 && staleDiscarded == 0
                && deferred == 0 && abandoned == 0
        }
    }

    /// Queue status, for diagnostics and the settings page.
    public struct SpaceAssignmentRetryStatus: Equatable, Sendable {
        /// Turns still in the queue, including abandoned ones.
        public let pending: Int
        /// Turns that hit the retry limit and are no longer retried automatically.
        public let abandoned: Int
        /// Reason for the most recent failure; nil if none has failed.
        public let lastError: String?
    }

    /// Delay before retry after failure n: base, 2×base, 4×base … capped at 30 min.
    /// The cap needs both a count and a time bound: with count alone, a few summary
    /// writes drain the budget, leaving no recovery time for lock contention.
    public static func assignmentRetryDelay(
        attempts: Int, base: TimeInterval = 30
    ) -> TimeInterval {
        let step = pow(2.0, Double(max(0, attempts - 1)))
        return min(base * step, 1800)
    }

    /// The pending attribution mark is written in the same transaction as the summary,
    /// so a lock hit can land the summary without attribution; the pending mark must
    /// land first. Rows already queued are not reset: attempts and backoff still count.
    func markSpaceAssignmentPending(
        sessionID: String, turnIndex: Int, now: Date
    ) throws {
        try execBinding("""
        INSERT INTO space_assignment_retry(
            session_id, turn_index, attempts, last_error, failed_at, next_attempt_at)
        VALUES(?,?,0,NULL,?,?)
        ON CONFLICT(session_id, turn_index) DO NOTHING;
        """) { stmt in
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, Int64(turnIndex))
            let nowText = Self.stamp(now)
            try bind(stmt, 3, nowText)
            try bind(stmt, 4, nowText)
        }
    }

    /// Attribution is written, so the debt is cleared. A failed delete is not a data
    /// problem: `assignTurnSpace` deletes then writes its turn; replay is idempotent.
    public func clearSpaceAssignmentPending(sessionID: String, turnIndex: Int) throws {
        try ensureRoomSchema()
        try transactionResult {
            try execBinding("""
            DELETE FROM space_assignment_retry
             WHERE session_id=? AND turn_index=?;
            """) { stmt in
                try bind(stmt, 1, sessionID)
                try bind(stmt, 2, Int64(turnIndex))
            }
        }
    }

    /// Persist an incremental room-assignment failure. The public API remains
    /// Void-returning; retry accounting uses the private disposition below.
    public func recordSpaceAssignmentFailure(
        sessionID: String, turnIndex: Int, error: Error, now: Date = Date()
    ) throws {
        _ = try recordSpaceAssignmentFailureDisposition(
            sessionID: sessionID, turnIndex: turnIndex, error: error, now: now)
    }

    private func recordSpaceAssignmentFailureDisposition(
        sessionID: String, turnIndex: Int, error: Error, now: Date
    ) throws -> SpaceAssignmentFailureDisposition {
        try ensureRoomSchema()
        let message = String(describing: error).prefix(500)
        return try transactionResult {
            // A correction may commit after this worker fetched its retry row.
            // Discard the stale retry and assignment rather than reporting it pending.
            guard try turnHasDigest(sessionID: sessionID, turnIndex: turnIndex) else {
                try clearSpaceAssignmentArtifacts(sessionID: sessionID, turnIndex: turnIndex)
                return .staleSourceDiscarded
            }
            // Another worker may have completed the assignment while this worker
            // was leaving its failing attempt. Do not re-create its retry intent.
            if try turnHasRoomAssignment(sessionID: sessionID, turnIndex: turnIndex) {
                try execBinding("""
                DELETE FROM space_assignment_retry
                 WHERE session_id=? AND turn_index=?;
                """) { stmt in
                    try bind(stmt, 1, sessionID)
                    try bind(stmt, 2, Int64(turnIndex))
                }
                return .alreadyAssigned
            }
            let attempts = try spaceAssignmentAttempts(
                sessionID: sessionID, turnIndex: turnIndex)
            let next = attempts + 1
            let retryAt = Self.stamp(
                now.addingTimeInterval(Self.assignmentRetryDelay(attempts: next)))
            try execBinding("""
            INSERT INTO space_assignment_retry(
                session_id, turn_index, attempts, last_error, failed_at, next_attempt_at)
            VALUES(?,?,?,?,?,?)
            ON CONFLICT(session_id, turn_index) DO UPDATE SET
                attempts=excluded.attempts, last_error=excluded.last_error,
                failed_at=excluded.failed_at, next_attempt_at=excluded.next_attempt_at;
            """) { stmt in
                try bind(stmt, 1, sessionID)
                try bind(stmt, 2, Int64(turnIndex))
                try bind(stmt, 3, Int64(next))
                try bind(stmt, 4, String(message))
                try bind(stmt, 5, Self.stamp(now))
                try bind(stmt, 6, retryAt)
            }
            return .retryRecorded
        }
    }

    private func spaceAssignmentAttempts(sessionID: String, turnIndex: Int) throws -> Int {
        let stmt = try prepare("""
        SELECT attempts FROM space_assignment_retry
         WHERE session_id=? AND turn_index=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turnIndex))
        return try stepRowOrDone(stmt) ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    /// A room assignment is only valid while its source turn digest exists.
    private func turnHasDigest(sessionID: String, turnIndex: Int) throws -> Bool {
        let stmt = try prepare("""
        SELECT 1 FROM turn_digests
         WHERE session_id=? AND turn_index=? LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turnIndex))
        return try stepRowOrDone(stmt)
    }

    /// Whether this turn has a room attribution; the debt only matters if none landed.
    private func turnHasRoomAssignment(sessionID: String, turnIndex: Int) throws -> Bool {
        let stmt = try prepare("""
        SELECT 1 FROM space_turns
         WHERE session_id=? AND turn_index=? LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turnIndex))
        return try stepRowOrDone(stmt)
    }

    /// Remove room state whose digest has been invalidated. Room tables are lazy,
    /// so correction must not create them just to discover there is nothing to clear.
    func clearSpaceAssignmentArtifacts(sessionID: String, turnIndex: Int) throws {
        if try tableExists("space_turns") {
            try execBinding("""
            DELETE FROM space_turns WHERE session_id=? AND turn_index=?;
            """) { stmt in
                try bind(stmt, 1, sessionID)
                try bind(stmt, 2, Int64(turnIndex))
            }
        }
        if try tableExists("space_assignment_retry") {
            try execBinding("""
            DELETE FROM space_assignment_retry WHERE session_id=? AND turn_index=?;
            """) { stmt in
                try bind(stmt, 1, sessionID)
                try bind(stmt, 2, Int64(turnIndex))
            }
        }
    }

    /// Turns pending attribution retry, abandoned included; zero after backfill.
    public func pendingSpaceAssignmentRetries() throws -> Int {
        try ensureRoomSchema()
        return try scalarCount("SELECT COUNT(*) FROM space_assignment_retry;")
    }

    /// Queue status: pending count, abandoned count, and the last failure reason.
    public func spaceAssignmentRetryStatus(maxAttempts: Int = 5) throws
        -> SpaceAssignmentRetryStatus
    {
        try ensureRoomSchema()
        let pending = try pendingSpaceAssignmentRetries()
        var abandoned = 0
        var lastError: String?
        let stmt = try prepare("""
        SELECT attempts, last_error FROM space_assignment_retry
         ORDER BY failed_at;
        """)
        defer { sqlite3_finalize(stmt) }
        while try stepRowOrDone(stmt) {
            if Int(sqlite3_column_int64(stmt, 0)) >= maxAttempts { abandoned += 1 }
            if let text = sqlite3_column_text(stmt, 1).map({ String(cString: $0) }) {
                lastError = text
            }
        }
        return SpaceAssignmentRetryStatus(
            pending: pending, abandoned: abandoned, lastError: lastError)
    }

    /// At most this many rows per backfill; larger caller limits are clamped here.
    private static let maxOrphanEnqueueBatch = 4_096

    /// Turns with a summary, no attribution, and no queue row are enqueued here.
    /// The queue only remembers recorded failures; tool-written summaries, turns older
    /// than it, and power-loss rows are absent; replaying only it never fills them.
    ///
    /// Reject a negative `limit`: SQLite treats a negative LIMIT as unlimited. Upper
    /// bound is `maxOrphanEnqueueBatch`; larger values truncate. Returns inserted rows.

    @discardableResult
    public func enqueueDigestsWithoutRoom(limit: Int = 2000) throws -> Int {
        guard limit >= 0 else {
            throw DatabaseError.sql("enqueueDigestsWithoutRoom: limit must be non-negative")
        }
        let boundedLimit = min(limit, Self.maxOrphanEnqueueBatch)
        try ensureRoomSchema()
        var added = 0
        try transactionResult {
            let before = try scalarCount("SELECT COUNT(*) FROM space_assignment_retry;")
            try execBinding("""
            INSERT INTO space_assignment_retry(
                session_id, turn_index, attempts, last_error, failed_at, next_attempt_at)
            SELECT d.session_id, d.turn_index, 0, NULL, ?, ?
              FROM turn_digests d
             WHERE d.digest <> ''
               AND NOT EXISTS (SELECT 1 FROM space_turns st
                                WHERE st.session_id=d.session_id
                                  AND st.turn_index=d.turn_index)
               AND NOT EXISTS (SELECT 1 FROM space_assignment_retry r
                                WHERE r.session_id=d.session_id
                                  AND r.turn_index=d.turn_index)
             ORDER BY d.session_id, d.turn_index
             LIMIT ?
            ON CONFLICT(session_id, turn_index) DO NOTHING;
            """) { stmt in
                let nowText = Self.stamp(Date())
                try bind(stmt, 1, nowText)
                try bind(stmt, 2, nowText)
                try bind(stmt, 3, Int64(boundedLimit))
            }
            let after = try scalarCount("SELECT COUNT(*) FROM space_assignment_retry;")
            added = max(0, after - before)
        }
        return added
    }

    /// Re-arm abandoned rounds: zero `attempts`, clear backoff, retry on next replay.
    /// A human replay says the lock issue has passed; one more round is worth it.
    ///
    /// Before replay, call `enqueueDigestsWithoutRoom`: rounds with a digest but no
    /// attribution and absent from the queue (tool-added, written outside it, lost to
    /// power loss) are recovered only there; queue retries cannot create them.
    @discardableResult
    public func resetSpaceAssignmentRetries(now: Date = Date()) throws -> Int {

        try ensureRoomSchema()
        let pending = try pendingSpaceAssignmentRetries()
        guard pending > 0 else { return 0 }
        try transactionResult {
            try execBinding("""
            UPDATE space_assignment_retry
               SET attempts=0, last_error=NULL, next_attempt_at=?;
            """) { stmt in
                try bind(stmt, 1, Self.stamp(now))
            }
        }
        return pending
    }

    /// Replay pending attributions. Attribution uses only keywords and criterion terms, never
    /// the model, so replay can run anytime: digest write, backfill end, process start.
    /// One attempt per row: success deletes it; failure bumps `attempts`, sets backoff;
    /// not-yet-due rows stay (`deferred`); `maxAttempts` rows skip, counted `abandoned`
    @discardableResult
    public func retryPendingSpaceAssignments(
        maxAttempts: Int = 5, maxRows: Int = 64, now: Date = Date()
    ) throws -> SpaceAssignmentRetryReport {
        try ensureRoomSchema()
        var retried = 0, succeeded = 0, stillPending = 0, staleDiscarded = 0
        let boundedLimit = min(max(1, maxRows), 256)
        let nowText = Self.stamp(now)

        // Count `deferred` / `abandoned` with two whole-table COUNTs: reporting covers
        // the whole queue without loading it into memory. Finalize each statement after
        // reading so no active cursor reaches the later queue deletes/updates.
        let deferred: Int
        do {
            let stmt = try prepare("""
            SELECT COUNT(*) FROM space_assignment_retry
             WHERE attempts < ?
               AND next_attempt_at IS NOT NULL
               AND CAST(next_attempt_at AS REAL) > CAST(? AS REAL);
            """)
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, Int64(maxAttempts))
            try bind(stmt, 2, nowText)
            guard try stepRowOrDone(stmt) else {
                throw DatabaseError.sql("retryPendingSpaceAssignments: deferred count returned no row")
            }
            deferred = Int(sqlite3_column_int64(stmt, 0))
        }

        // Process a finite batch per call. Filter abandoned and not-yet-due rows before
        // `LIMIT`; otherwise they fill the window and due rounds are never reached.
        // Sort by the stored `reference-date` numeric value, not by string comparison.
        var rows: [(session: String, turn: Int)] = []
        do {
            let stmt = try prepare("""
            SELECT session_id, turn_index
              FROM space_assignment_retry
             WHERE attempts < ?
               AND (next_attempt_at IS NULL
                    OR CAST(next_attempt_at AS REAL) <= CAST(? AS REAL))
             ORDER BY CAST(failed_at AS REAL), session_id, turn_index
             LIMIT ?;
            """)
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, Int64(maxAttempts))
            try bind(stmt, 2, nowText)
            try bind(stmt, 3, Int64(boundedLimit))
            while try stepRowOrDone(stmt) {
                let session = sqlite3_column_text(stmt, 0)
                    .map { String(cString: $0) } ?? ""
                rows.append((session, Int(sqlite3_column_int64(stmt, 1))))
            }
        }

        for row in rows {
            retried += 1
            beforeSpaceAssignmentRetryAttemptForTesting?(row.session, row.turn)
            do {
                let assignments = try assignTurnSpace(
                    sessionID: row.session, turnIndex: row.turn)
                try clearSpaceAssignmentPending(sessionID: row.session, turnIndex: row.turn)
                if assignments.isEmpty {
                    // An empty projection means correction invalidated the source
                    // before the assignment transaction; it is a discard, not success.
                    staleDiscarded += 1
                } else {
                    succeeded += 1
                }
            } catch {
                // Another retry worker may have assigned this turn before this failure.
                if try turnHasRoomAssignment(sessionID: row.session, turnIndex: row.turn) {
                    try clearSpaceAssignmentPending(
                        sessionID: row.session, turnIndex: row.turn)
                    succeeded += 1
                    continue
                }
                stillPending += 1
                do {
                    // Deterministic seam for correction in the assignment-failure/receipt gap.
                    beforeSpaceAssignmentFailureRecordForTesting?(row.session, row.turn)
                    switch try recordSpaceAssignmentFailureDisposition(
                        sessionID: row.session, turnIndex: row.turn, error: error, now: now
                    ) {
                    case .retryRecorded:
                        break
                    case .staleSourceDiscarded:
                        stillPending -= 1
                        staleDiscarded += 1
                    case .alreadyAssigned:
                        stillPending -= 1
                        succeeded += 1
                    }
                } catch {
                    // If failure persistence is blocked, leave the durable retry row
                    // untouched and stop this batch rather than spinning.
                    break
                }
            }
        }
        // Count after processing: a round whose final attempt fails must be reported
        // abandoned in this call so the monitor alerts this round, not the next call.
        let abandoned: Int
        do {
            let stmt = try prepare("""
            SELECT COUNT(*) FROM space_assignment_retry WHERE attempts>=?;
            """)
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, Int64(maxAttempts))
            guard try stepRowOrDone(stmt) else {
                throw DatabaseError.sql("retryPendingSpaceAssignments: abandoned count returned no row")
            }
            abandoned = Int(sqlite3_column_int64(stmt, 0))
        }

        return SpaceAssignmentRetryReport(
            retried: retried, succeeded: succeeded, stillPending: stillPending,
            staleDiscarded: staleDiscarded, deferred: deferred, abandoned: abandoned)
    }

    @discardableResult
    public func assignTurnSpaces(dryRun: Bool = false) throws -> TurnSpaceReport {
        try ensureRoomSchema()
        return try transactionResult {
            let (rules, titles) = try roomRules()

            var keywords: [TurnKey: [String]] = [:]
            if try tableExists("turn_keywords") {
                let stmt = try prepare("""
                SELECT tk.session_id, tk.turn_index, k.term
                  FROM turn_keywords tk JOIN keywords k USING(keyword_id);
                """)
                defer { sqlite3_finalize(stmt) }
                while try stepRowOrDone(stmt) {
                    func text(_ i: Int32) -> String {
                        sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
                    }
                    let key = TurnKey(session: text(0),
                                      turn: Int(sqlite3_column_int64(stmt, 1)))
                    keywords[key, default: []].append(text(2))
                }
            }

            var turns: [TurnKey] = []
            var digestText: [TurnKey: String] = [:]
            if try tableExists("turn_digests") {
                let stmt = try prepare("""
                SELECT session_id, turn_index, digest FROM turn_digests
                 ORDER BY session_id, turn_index;
                """)
                defer { sqlite3_finalize(stmt) }
                while try stepRowOrDone(stmt) {
                    let session = sqlite3_column_text(stmt, 0)
                        .map { String(cString: $0) } ?? ""
                    let key = TurnKey(session: session,
                                      turn: Int(sqlite3_column_int64(stmt, 1)))
                    turns.append(key)
                    let raw = sqlite3_column_text(stmt, 2)
                        .map { String(cString: $0) } ?? ""
                    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { digestText[key] = text }
                }
            }

            var chosen: [TurnKey: [String: (room: String, by: String)]] = [:]
            var hits = 0
            for key in turns {
                var terms = keywords[key] ?? []
                // Criterion terms match incremental path: keywords plus digest body.
                if let digest = digestText[key] { terms.append(digest) }
                var perAxis: [String: (n: Int, rule: RoomRule)] = [:]
                for rule in rules {
                    var n = 0
                    for term in terms where Self.ruleMatches(rule.regex, term) { n += 1 }
                    guard n > 0 else { continue }
                    if let best = perAxis[rule.axis], best.n >= n { continue }
                    perAxis[rule.axis] = (n, rule)
                }
                guard !perAxis.isEmpty else { continue }
                chosen[key] = perAxis.mapValues { ($0.rule.id, "content") }
                hits += 1
            }

            // Session majority: rounds missing on this axis inherit it; one per axis.
            var counters: [String: [String: Int]] = [:]
            for (key, perAxis) in chosen {
                for (axis, pick) in perAxis {
                    counters[key.session + "\u{1}" + axis, default: [:]][pick.room, default: 0] += 1
                }
            }
            var turnsPerSession: [String: Int] = [:]
            for key in turns { turnsPerSession[key.session, default: 0] += 1 }
            var majority: [String: String] = [:]
            for (key, counter) in counters {
                let ranked = counter.sorted {
                    $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key
                }
                guard let top = ranked.first else { continue }
                let parts = key.split(separator: "\u{1}", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let session = String(parts[0])
                let share = Self.roomMajorityMinShare * Double(turnsPerSession[session] ?? 0)
                guard top.value >= Self.roomMajorityMinHits, Double(top.value) >= share else {
                    continue
                }
                majority[key] = top.key
            }

            for key in turns {
                var perAxis = chosen[key] ?? [:]
                for axis in ["project", "nature"] where perAxis[axis] == nil {
                    if let room = majority[key.session + "\u{1}" + axis] {
                        perAxis[axis] = (room, "inherit")
                    }
                }
                if perAxis.isEmpty {
                    perAxis["fallback"] = ("space-room-other", "other")
                }
                chosen[key] = perAxis
            }

            func tally() -> (rooms: [String: Int], sources: [String: Int]) {
                var rooms: [String: Int] = [:]
                var sources: [String: Int] = [:]
                for perAxis in chosen.values {
                    // Merged rooms occupy two axes; dedupe by `space_id` on write.
                    // Stats use the same rule; otherwise reports exceed actual rows.
                    var seen = Set<String>()
                    for pick in perAxis.values where seen.insert(pick.room).inserted {
                        rooms[titles[pick.room] ?? pick.room, default: 0] += 1
                        sources[pick.by, default: 0] += 1
                    }
                }
                return (rooms, sources)
            }

            if dryRun {
                let sum = tally()
                return TurnSpaceReport(
                    turns: turns.count, keywordHits: hits, rowsWritten: 0,
                    byRoom: sum.rooms, bySource: sum.sources, dryRun: true)
            }

            var ids: [String: String] = [:]
            for rule in rules where ids[rule.id] == nil {
                ids[rule.id] = try resolveRoom(id: rule.id, title: rule.title, axis: rule.axis)
            }
            ids["space-room-other"] = try resolveRoom(
                id: "space-room-other", title: "其他", axis: "fallback")

            let stamp = Self.stamp(Date())
            var written = 0
            // Full rebuild overwrites digest-round attribution, so clear the projection
            // table first. Rounds without a digest lose attribution; orphan rows go too
            beforeRoomRebuildWriteForTesting?()
            _ = try execBinding("DELETE FROM space_turns;") { _ in }
            let insert = try prepare("""
            INSERT INTO space_turns(
                session_id, turn_index, space_id, assigned_by, assigned_at)
            VALUES(?,?,?,?,?)
            ON CONFLICT(session_id, turn_index, space_id) DO UPDATE SET
                assigned_by=excluded.assigned_by, assigned_at=excluded.assigned_at;
            """)
            defer { sqlite3_finalize(insert) }
            beforeSpaceAssignmentInsertBindingsForTesting?()
            let byRank = ["content": 3, "other": 2, "inherit": 1]
            for (key, perAxis) in chosen {
                // Merged room occupies two axes; a round has one row per room, so keep
                // one `provenance`: the strongest (`content > other > inherit`).
                var rows: [String: String] = [:]
                for pick in perAxis.values {
                    let spaceID = ids[pick.room] ?? pick.room
                    if rows[spaceID] == nil
                        || (byRank[pick.by] ?? 0) > (byRank[rows[spaceID] ?? ""] ?? 0) {
                        rows[spaceID] = pick.by
                    }
                }
                for (spaceID, by) in rows {
                    sqlite3_reset(insert)
                    sqlite3_clear_bindings(insert)
                    try bind(insert, 1, key.session)
                    try bind(insert, 2, Int64(key.turn))
                    try bind(insert, 3, spaceID)
                    try bind(insert, 4, by)
                    try bind(insert, 5, stamp)
                    let insertRC = sqlite3_step(insert)
                    guard insertRC == SQLITE_DONE else {
                        let failure = Self.sqliteFailure(handle, resultCode: insertRC)
                        throw failure
                    }
                    written += 1
                }
            }

            // Full rebuild writes attribution for each digest round; retry rows are
            // stale, so clear them. Backfill dequeues too, not only replay.
            let clear = try prepare("DELETE FROM space_assignment_retry;")
            defer { sqlite3_finalize(clear) }
            let clearRC = sqlite3_step(clear)
            guard clearRC == SQLITE_DONE else {
                throw Self.sqliteFailure(handle, resultCode: clearRC)
            }

            let sum = tally()
            return TurnSpaceReport(
                turns: turns.count, keywordHits: hits, rowsWritten: written,
                byRoom: sum.rooms, bySource: sum.sources, dryRun: false)
        }
    }

    // MARK: - Source-time backfill

    /// `seen_at` is import-batch time (whole DB differs by minutes), so it cannot sort
    /// months; original time is in source file or session id. Write only `source_time`.
    public struct SourceTimeReport: Equatable, Sendable {
        public let updated: Int
        public let missing: Int
        public let hitByPrefix: [String: Int]
        public let missByPrefix: [String: Int]
        /// Gap sessions (prefix + id → missing rounds) name which batch missed.
        public let missingSessions: [String: Int]
    }

    private static let cst = TimeZone(secondsFromGMT: 8 * 3600) ?? .current

    static func isoUTC(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return formatter.string(from: date)
    }

    /// Local (UTC+8) → UTC ISO. Accepts `2026-11-03T19-13-50` (rollout file name) and
    /// `2026-08-02T20:59:12`; date-only (`2026-07-29`) stays as-is: that local day.
    private static func localToUTC(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = text.range(of: #"T(\d{2})-(\d{2})-(\d{2})$"#, options: .regularExpression) {
            let fixed = text[r].replacingOccurrences(of: "-", with: ":")
            text.replaceSubrange(r, with: fixed)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = cst
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        if let date = formatter.date(from: text) { return isoUTC(date) }
        formatter.dateFormat = "yyyy-MM-dd"
        if let date = formatter.date(from: text) {
            _ = date
            return String(text.prefix(10))
        }
        return nil
    }

    /// Core Data timestamp (seconds since 2001-01-01; `seen_at` uses this) → UTC ISO.
    private static func coreDataToUTC(_ raw: String) -> String? {
        guard let seconds = Double(raw) else { return nil }
        return isoUTC(Date(timeIntervalSinceReferenceDate: seconds))
    }

    /// DeepSeek `inserted_at` (`2025-01-28T02:17:33.787000+08:00`) → UTC ISO.
    private static func offsetISOToUTC(_ raw: String) -> String? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return isoUTC(date) }
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: raw) { return isoUTC(date) }
        return nil
    }

    /// DeepSeek: `{session id: [inserted_at per REQUEST turn, main-chain order]}`.
    private static func deepseekTimes(_ url: URL) -> [String: [String]] {
        guard let data = try? Data(contentsOf: url),
            let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [:] }
        var out: [String: [String]] = [:]
        for conversation in list {
            guard let id = conversation["id"] as? String,
                let mapping = conversation["mapping"] as? [String: [String: Any]]
            else { continue }
            var node = "root"
            var times: [String] = []
            while true {
                let children = (mapping[node]?["children"] as? [String] ?? [])
                    .filter { mapping[$0] != nil }
                guard let next = children.last else { break }
                node = next
                guard let message = mapping[node]?["message"] as? [String: Any] else {
                    continue
                }
                for fragment in message["fragments"] as? [[String: Any]] ?? []
                where fragment["type"] as? String == "REQUEST" {
                    if let stamp = fragment["content"] as? String, !stamp.isEmpty,
                        let when = message["inserted_at"] as? String,
                        let utc = offsetISOToUTC(when) {
                        times.append(utc)
                    }
                    break
                }
            }
            out[id] = times
        }
        return out
    }

    /// AI Studio: createTime of the Nth user chunk holding text in `chunkedPrompt.chunks[]`.
    private static func aistudioTimes(_ url: URL) -> [String]? {
        guard let data = try? Data(contentsOf: url),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let chunked = object["chunkedPrompt"] as? [String: Any],
            let chunks = chunked["chunks"] as? [[String: Any]]
        else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        var times: [String] = []
        for chunk in chunks where chunk["role"] as? String == "user" {
            guard let text = chunk["text"] as? String, !text.isEmpty,
                let created = chunk["createTime"] as? String,
                let date = formatter.date(from: String(created.prefix(19)))
            else { continue }
            times.append(isoUTC(date))
        }
        return times
    }

    /// Local time in the codex rollout name: `rollout-2026-11-03T19-13-50-<uuid>.jsonl`.
    private static func codexRolloutTimes(_ roots: [URL]) -> [String: String] {
        var out: [String: String] = [:]
        let regex = try? NSRegularExpression(
            pattern: #"rollout-(\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2})-(.+)\.jsonl(?:\.zst)?$"#)
        for root in roots {
            guard let walker = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker {
                let name = url.lastPathComponent
                guard name.hasPrefix("rollout-"), let regex,
                    let match = regex.firstMatch(
                        in: name, range: NSRange(name.startIndex..., in: name)),
                    match.numberOfRanges == 3,
                    let when = Range(match.range(at: 1), in: name),
                    let key = Range(match.range(at: 2), in: name)
                else { continue }
                if out[String(name[key])] == nil { out[String(name[key])] = String(name[when]) }
            }
        }
        return out
    }

    /// Backfill `source_time` per turn. Sources: aistudio / deepseek / codex / qoder /
    /// flat-export / zcode. The first two read source files: the export directory is an
    /// external choice, not guessed here; with no directory the turn is a gap.
    @discardableResult
    public func backfillSourceTimes(
        deepseekJSON: URL? = nil,
        aistudioDirectories: [URL] = [],
        codexSessionDirectories: [URL]? = nil
    ) throws -> SourceTimeReport {
        if try !columnExists("chat_turn_ledger", "source_time") {
            try Self.rawExec(
                handle, "ALTER TABLE chat_turn_ledger ADD COLUMN source_time TEXT;")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let codexRoots = codexSessionDirectories ?? [
            home.appendingPathComponent(".codex/sessions"),
            home.appendingPathComponent(".codex/archived_sessions"),
        ]
        let deepseek = deepseekJSON.map { Self.deepseekTimes($0) } ?? [:]
        let rollouts = Self.codexRolloutTimes(codexRoots)

        var ledger: [(session: String, turn: Int, seenAt: String, origin: String)] = []
        do {
            let stmt = try prepare("""
            SELECT session_id, turn_index, COALESCE(seen_at,''), COALESCE(origin,'')
              FROM chat_turn_ledger ORDER BY session_id, turn_index;
            """)
            defer { sqlite3_finalize(stmt) }
            while try stepRowOrDone(stmt) {
                ledger.append((
                    sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
                    Int(sqlite3_column_int64(stmt, 1)),
                    sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "",
                    sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""))
            }
        }

        let dateRegex = try NSRegularExpression(pattern: #"codex-(\d{4}-\d{2}-\d{2})-"#)
        let compactRegex = try NSRegularExpression(
            pattern: #"codex-\S*?(\d{4})(\d{2})(\d{2})\b"#)
        let qoderRegex = try NSRegularExpression(pattern: #"-Qoder-(\d{4}-\d{2}-\d{2})-"#)
        let flatRegex = try NSRegularExpression(
            pattern: #"flat-export:(\d{4})(\d{2})(\d{2})_(\d{2})(\d{2})(\d{2})"#)

        func group(_ regex: NSRegularExpression, _ text: String, _ index: Int) -> String? {
            guard let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
                match.numberOfRanges > index,
                let r = Range(match.range(at: index), in: text) else { return nil }
            return String(text[r])
        }

        var hits: [String: Int] = [:]
        var misses: [String: Int] = [:]
        var missingSessions: [String: Int] = [:]
        var cache: [String: [String]?] = [:]
        var cursor: String?

        for row in ledger {
            let prefix: String
            if let colon = row.session.firstIndex(of: ":") {
                prefix = String(row.session[row.session.startIndex..<colon])
            } else if let dash = row.session.firstIndex(of: "-") {
                prefix = String(row.session[row.session.startIndex..<dash])
            } else {
                prefix = row.session
            }
            var when: String?
            if row.origin == "mcp" {
                // Live rows carry their own timestamp: the moment of the write is the
                // moment the turn happened, one per turn. Deriving from a session id or rollout
                // file yields a single session-level time for every turn.
                when = Self.coreDataToUTC(row.seenAt)
            } else {
            switch prefix {
            case "aistudio":
                let parts = row.session.split(separator: ":", maxSplits: 1)
                let title = parts.count > 1 ? String(parts[1]) : ""
                if row.session != cursor {
                    cursor = row.session
                }
                guard !title.isEmpty else { break }
                let times: [String]?
                if let cached = cache[title] {
                    times = cached
                } else if aistudioDirectories.isEmpty {
                    times = nil
                } else {
                    var found: [String]?
                    for dir in aistudioDirectories {
                        let path = dir.appendingPathComponent(title)
                        if FileManager.default.fileExists(atPath: path.path) {
                            found = Self.aistudioTimes(path)
                            break
                        }
                    }
                    cache[title] = found
                    times = found
                }
                if let times, row.turn >= 1, row.turn - 1 < times.count {
                    when = times[row.turn - 1]
                }
            case "deepseek":
                let parts = row.session.split(separator: ":", maxSplits: 1)
                let key = parts.count > 1 ? String(parts[1]) : ""
                if let times = deepseek[key], row.turn >= 1, row.turn - 1 < times.count {
                    when = times[row.turn - 1]
                }
            case "codex":
                if let day = group(dateRegex, row.session, 1) {
                    when = day
                } else if let match = rollouts.first(where: {
                    !$0.key.isEmpty && row.session.contains($0.key)
                }) {
                    when = Self.localToUTC(match.value)
                } else if let y = group(compactRegex, row.session, 1),
                    let m = group(compactRegex, row.session, 2),
                    let d = group(compactRegex, row.session, 3) {
                    when = Self.localToUTC("\(y)-\(m)-\(d)")
                }
                if when == nil { when = Self.coreDataToUTC(row.seenAt) }
            case "qoder":
                when = group(qoderRegex, row.session, 1)
                    ?? Self.coreDataToUTC(row.seenAt)
            case "flat-export":
                if let y = group(flatRegex, row.session, 1),
                    let mo = group(flatRegex, row.session, 2),
                    let d = group(flatRegex, row.session, 3),
                    let h = group(flatRegex, row.session, 4),
                    let mi = group(flatRegex, row.session, 5),
                    let s = group(flatRegex, row.session, 6) {
                    when = Self.localToUTC("\(y)-\(mo)-\(d)T\(h):\(mi):\(s)")
                }
            case "zcode":
                when = Self.coreDataToUTC(row.seenAt)
            default:
                // Unrecognized prefix: the source has no timestamp for it. Record a gap,
                // never pass off `seen_at` (the import moment) as conversation time.
                when = nil
            }
            }

            if let when {
                _ = try execBinding("""
                UPDATE chat_turn_ledger SET source_time=?
                 WHERE session_id=? AND turn_index=?
                   AND (? = 1 OR source_time IS NULL);
                """) {
                    try bind($0, 1, when)
                    try bind($0, 2, row.session)
                    try bind($0, 3, Int64(row.turn))
                    // Live rows rewrite from their own `seen_at` on every pass, so a
                    // session-level value cannot stick; imported rows only fill blanks.
                    try bind($0, 4, Int64(row.origin == "mcp" ? 1 : 0))
                }
                hits[prefix, default: 0] += 1
            } else {
                misses[prefix, default: 0] += 1
                missingSessions["\(prefix)·\(row.session)", default: 0] += 1
            }
        }

        return SourceTimeReport(
            updated: hits.values.reduce(0, +),
            missing: misses.values.reduce(0, +),
            hitByPrefix: hits, missByPrefix: misses,
            missingSessions: missingSessions)
    }


    // MARK: - ES demand / IS settlement seam

    public struct InformationDemandRow: Equatable, Sendable {
        public let demandID: String
        public let stateID: String?
        public let sessionID: String?
        public let continuityID: String?
        public let clientIdentityID: String?
        public let query: String
        public let inputDigest: String
        public let retrievalSettlementID: String?
        public let state: String
        /// The exact root scope used by the resolved IS retrieval (nil for non-retrieval demands).
        public let rootIDs: [String]?
    }

    public enum InformationDemandError: Error, Equatable {
        case missingDemand(String)
        case invalidTransition(demandID: String, from: String, to: String)
        case retrievalBindingMismatch(demandID: String, expected: String, actual: String)
        case retrievalSettlementUnavailable(String)
        case retrievalPayloadConflict(
            demandID: String, existingSHA256: String, requestedSHA256: String)
        /// The source a retrieval read is no longer the source the index holds:
        /// a root settlement committed between the read and this write. Nothing
        /// from the stale read is persisted; the caller must resolve again
        /// against the new revision.
        case sourceRevisionChanged(rootID: String, relativePath: String,
                                   expectedDigest: String, actualDigest: String?)
        case producerSettlementUnavailable(String)
        case advancementConflict(
            demandID: String, existingSettlementID: String, requestedSettlementID: String)
    }

    /// The settlement that most recently answered this exact question in this
    /// information scope, together with the retrieval settlement the demand was
    /// resolved against. Read-only: the protocol-layer gate decides whether the
    /// answer may be served without a model call.
    public struct AnsweredDemand: Equatable, Sendable {
        public let demandID: String
        public let answerSettlementID: String
        public let retrievalSettlementID: String?
        public let stateID: String
        public let advancedAt: String
    }

    /// The scope column of the `answeredDemand(s:)` family. The raw value is
    /// interpolated into the shared SELECT, so it is a closed enum rather than
    /// a caller string.
    private enum AnsweredDemandScope: String {
        case session = "session_id"
        case clientIdentity = "client_identity_id"
        case continuity = "continuity_id"
    }

    /// The shared engine of the `answeredDemand(s:)` family: one SELECT and one
    /// row mapping, with the scope column and the client-identity ownership
    /// guard as the only variables. Single mode surfaces an empty settlement
    /// identifier as "no answer"; list mode refuses it loudly (a published
    /// answer without its settlement is corruption, not absence).
    private func answeredDemandRows(
        _ scope: AnsweredDemandScope, scopeValue: String, query: String,
        requireSameIdentityOwner: Bool = false, single: Bool
    ) throws -> [AnsweredDemand] {
        let ownership = requireSameIdentityOwner ? """
          AND EXISTS (
              SELECT 1 FROM settlements s
              JOIN execution_states owner ON owner.state_id=s.state_id
              WHERE s.settlement_id=a.settlement_id
                AND owner.client_identity_id=d.client_identity_id)
        """ : ""
        let stmt = try prepare("""
        SELECT d.demand_id, a.settlement_id, d.retrieval_settlement_id,
               a.state_id, a.advanced_at
        FROM information_demands d
        JOIN information_advancements a ON a.demand_id=d.demand_id
        WHERE d.\(scope.rawValue)=? AND d.query=? AND d.state='ADVANCED'\(ownership)
        ORDER BY a.rowid DESC\(single ? " LIMIT 1" : "");
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, scopeValue)
        try bind(stmt, 2, query)
        var rows: [AnsweredDemand] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            let settlementID = text(1) ?? ""
            guard !settlementID.isEmpty else {
                if single { return rows }
                throw DatabaseError.sql(
                    "answeredDemands: published answer has an empty settlement identifier")
            }
            rows.append(AnsweredDemand(
                demandID: text(0) ?? "",
                answerSettlementID: settlementID,
                retrievalSettlementID: text(2), stateID: text(3) ?? "",
                advancedAt: text(4) ?? ""))
        }
        return rows
    }

    public func answeredDemand(sessionID: String, query: String) throws -> AnsweredDemand? {
        try answeredDemandRows(.session, scopeValue: sessionID, query: query, single: true).first
    }

    /// The latest answer across every Agent session belonging to one MCP client.
    /// This intentionally is not pinned to the current retrieval demand ID:
    /// the current demand proves what was searched now, while the older answer's
    /// reuse contract (query/root basis plus live source/dependency validity)
    /// decides whether it may be consumed. A changed chat watermark alone does
    /// not revoke an otherwise valid answer within this same MCP identity.
    public func answeredDemand(
        clientIdentityID: String, query: String
    ) throws -> AnsweredDemand? {
        try answeredDemandRows(
            .clientIdentity, scopeValue: clientIdentityID, query: query,
            requireSameIdentityOwner: true, single: true).first
    }

    /// The latest answer for one stable logical Agent continuity. The
    /// transient MCP session is deliberately absent from this lookup.
    public func answeredDemand(
        continuityID: String, query: String
    ) throws -> AnsweredDemand? {
        try answeredDemandRows(.continuity, scopeValue: continuityID, query: query, single: true).first
    }

    /// Every published answer for one exact session/question pair, in
    /// advancement order. Answer-reuse freshness excludes all of these
    /// answer summaries and their exact question/answer chat rows: after a
    /// replacement answer is committed, older answers must remain excluded too.
    public func answeredDemands(
        sessionID: String, query: String
    ) throws -> [AnsweredDemand] {
        try answeredDemandRows(.session, scopeValue: sessionID, query: query, single: false)
    }

    /// Every published answer in one stable logical continuity, newest first.
    public func answeredDemands(
        continuityID: String, query: String
    ) throws -> [AnsweredDemand] {
        try answeredDemandRows(.continuity, scopeValue: continuityID, query: query, single: false)
    }

    /// Publish the demand a settlement answers, so an exact repeat of the same
    /// question in the same session is serveable from the settlement without a
    /// model call. The advancement names the answer settlement and no retrieval
    /// settlement: a result produced without retrieval has no retrieval row, and
    /// the answer's own validity is then the whole dependency check.
    ///
    /// An invalid settlement is never published — a demand row must not outlive
    /// the validity of the result it points at.
    @discardableResult
    public func recordAnsweredDemand(
        stateID: String,
        sessionID: String,
        query: String,
        settlementID: String,
        actions: [String],
        continuityID: String? = nil,
        clientIdentityID: String? = ESISDatabase.ownerNamespace,
        advancedAt: Date = Date()
    ) throws -> String {
        let demandID = UUID().uuidString
        let advancementID = UUID().uuidString
        let requestIdentity = clientIdentityID.map { "client:\($0)" }
            ?? continuityID.map { "continuity:\($0)" }
            ?? "session:\(sessionID)"
        var scope: [String: String] = ["session_id": sessionID]
        if let continuityID { scope = ["continuity_id": continuityID] }
        if let clientIdentityID { scope = ["client_identity_id": clientIdentityID] }
        let inputDigest = NativeSHA256.hexDigest(
            Data((try Self.canonicalJSON(["query": query, "scope": scope])).utf8))
        let actionsJSON = (try? JSONSerialization.data(
            withJSONObject: actions, options: [.sortedKeys, .withoutEscapingSlashes]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let now = Self.stamp(advancedAt)

        if let hook = beforeAnsweredDemandTransactionForTesting {
            beforeAnsweredDemandTransactionForTesting = nil
            hook()
        }

        return try transactionResult {
            guard let receipt = try settlementReceipt(settlementID),
                  receipt.validity == "valid" else {
                throw DatabaseError.sql(
                    "settlement \(settlementID) is not valid; a demand cannot be published for it")
            }
            guard receipt.stateID == stateID else {
                throw DatabaseError.sql(
                    "settlement \(settlementID) is bound to state \(receipt.stateID ?? "<none>"), not \(stateID)")
            }
            let resultJSON = String(decoding: receipt.payload, as: UTF8.self)

            // Client-scoped retries are stable across Agent sessions.
            let existing = try prepare("""
            SELECT d.demand_id FROM information_demands d
            JOIN information_advancements a ON a.demand_id=d.demand_id
            WHERE d.request_identity=? AND d.query=? AND d.state='ADVANCED'
              AND a.settlement_id=?
            ORDER BY a.advanced_at DESC, a.advancement_id DESC LIMIT 1;
            """)
            defer { sqlite3_finalize(existing) }
            try bind(existing, 1, requestIdentity)
            try bind(existing, 2, query)
            try bind(existing, 3, settlementID)
            let found = try stepRowOrDone(existing)
            let existingDemandID = found
                ? sqlite3_column_text(existing, 0).map { String(cString: $0) } : nil
            try reset(existing)
            if let existingDemandID { return existingDemandID }

            try execBinding("""
            INSERT INTO information_demands(
                demand_id, state_id, session_id, continuation_point, query,
                required_item_ids_json, pending_obligations_json,
                continuation_conditions_json, input_digest, retrieval_demand_id,
                retrieval_settlement_id, state, created_at, request_identity,
                continuity_id, client_identity_id)
            VALUES(?,?,?,'settled-answer',?,'[]','[]','[]',?,NULL,NULL,'ADVANCED',?,?,?,?);
            """) { stmt in
                try bind(stmt, 1, demandID)
                try bind(stmt, 2, stateID)
                try bind(stmt, 3, sessionID)
                try bind(stmt, 4, query)
                try bind(stmt, 5, inputDigest)
                try bind(stmt, 6, now)
                try bind(stmt, 7, requestIdentity)
                try bind(stmt, 8, continuityID)
                try bind(stmt, 9, clientIdentityID)
            }
            try execBinding("""
            INSERT INTO information_advancements(
                advancement_id, demand_id, state_id, settlement_id,
                retrieval_settlement_id, actions_json, result_json, advanced_at)
            VALUES(?,?,?,?,NULL,?,?,?);
            """) { stmt in
                try bind(stmt, 1, advancementID)
                try bind(stmt, 2, demandID)
                try bind(stmt, 3, stateID)
                try bind(stmt, 4, settlementID)
                try bind(stmt, 5, actionsJSON)
                try bind(stmt, 6, resultJSON)
                try bind(stmt, 7, now)
            }
            return demandID
        }
    }

    // MARK: - Answer reuse record (zero-model-call turn)

    public struct InformationReuseEvent: Equatable, Sendable {
        public let reuseID: String
        public let sourceSettlementID: String
        public let sourceStateID: String
        public let demandID: String
        public let sessionID: String
        public let consumerStateID: String?
        public let canonicalDigest: String
        public let modelCalls: Int
        public let reusedAt: String
    }

    public enum InformationReuseError: Error, Equatable {
        case emptyField(String)
        case sourceNotValid(String)
        case sourceStateMismatch(String)
        case idempotencyConflict(String)
    }

    /// Commit the reused assistant transcript and the zero-model-call reuse
    /// event together. A reader cannot observe one without the other.
    @discardableResult
    public func commitReusedChatTurn(
        _ chatTurn: ChatTurnCommit,
        sourceSettlementID: String,
        sourceStateID: String,
        demandID: String,
        query: String,
        reusedAt: Date = Date()
    ) throws -> Int64 {
        try transactionResult {
            let assistantID = try insertChatTurnRows(chatTurn)
            _ = try insertInformationReuseEvent(
                sourceSettlementID: sourceSettlementID,
                sourceStateID: sourceStateID,
                demandID: demandID,
                sessionID: chatTurn.sessionID,
                query: query,
                consumerStateID: nil,
                reusedAt: reusedAt)
            return assistantID
        }
    }

    /// Record that `demandID` was answered by an ALREADY-SETTLED result with zero
    /// model calls. The lookup gate ran before generation; validity is re-read
    /// inside this write, so a settlement invalidated in between can never be
    /// recorded as reused. `(sessionID, query)` is the exact key the lookup used;
    /// only its digest is stored because the demand row already carries the text.
    /// Re-recording the same demand returns the existing row unchanged.
    @discardableResult
    public func recordInformationReuse(
        sourceSettlementID: String,
        sourceStateID: String,
        demandID: String,
        sessionID: String,
        query: String,
        consumerStateID: String? = nil,
        reusedAt: Date = Date()
    ) throws -> InformationReuseEvent {
        try transactionResult {
            try insertInformationReuseEvent(
                sourceSettlementID: sourceSettlementID,
                sourceStateID: sourceStateID,
                demandID: demandID,
                sessionID: sessionID,
                query: query,
                consumerStateID: consumerStateID,
                reusedAt: reusedAt)
        }
    }

    /// Caller owns the transaction, allowing a reuse event to commit together
    /// with the chat transcript that records the answer being served.
    private func insertInformationReuseEvent(
        sourceSettlementID: String,
        sourceStateID: String,
        demandID: String,
        sessionID: String,
        query: String,
        consumerStateID: String?,
        reusedAt: Date
    ) throws -> InformationReuseEvent {
        guard !demandID.isEmpty else {
            throw InformationReuseError.emptyField("demand_id")
        }
        guard !sourceSettlementID.isEmpty else {
            throw InformationReuseError.emptyField("source_settlement_id")
        }
        guard !sourceStateID.isEmpty else {
            throw InformationReuseError.emptyField("source_state_id")
        }
        guard !sessionID.isEmpty else {
            throw InformationReuseError.emptyField("session_id")
        }
        guard !query.isEmpty else {
            throw InformationReuseError.emptyField("query")
        }
        // Re-check the source even for an idempotent retry. Otherwise an event
        // created while the source was valid could bypass this validity check
        // after the source is invalidated between lookup and transport commit.
        guard let receipt = try settlementReceipt(sourceSettlementID),
            receipt.validity == "valid"
        else {
            throw InformationReuseError.sourceNotValid(sourceSettlementID)
        }
        guard receipt.stateID == sourceStateID else {
            throw InformationReuseError.sourceStateMismatch(sourceSettlementID)
        }
        let digest = NativeSHA256.hexDigest(Data("\(sessionID)|\(query)".utf8))
        if let existing = try informationReuseEvent(demandID: demandID) {
            // A demand is the idempotency key, not permission to silently change
            // which settled value (or which request scope) the event describes.
            // In particular, commitReusedChatTurn must not commit a new transcript
            // while leaving an older source settlement recorded for this demand.
            guard existing.sourceSettlementID == sourceSettlementID,
                existing.sourceStateID == sourceStateID,
                existing.sessionID == sessionID,
                existing.consumerStateID == consumerStateID,
                existing.canonicalDigest == digest,
                existing.modelCalls == 0
            else {
                throw InformationReuseError.idempotencyConflict(demandID)
            }
            return existing
        }
        let reuseID = UUID().uuidString
        let stamp = Self.stamp(reusedAt)
        try execBinding("""
        INSERT INTO information_reuse_events(
            reuse_id, source_settlement_id, source_state_id, demand_id,
            session_id, consumer_state_id, canonical_digest, model_calls,
            reused_at)
        VALUES(?,?,?,?,?,?,?,0,?);
        """) { stmt in
            try bind(stmt, 1, reuseID)
            try bind(stmt, 2, sourceSettlementID)
            try bind(stmt, 3, sourceStateID)
            try bind(stmt, 4, demandID)
            try bind(stmt, 5, sessionID)
            if let consumerStateID {
                try bind(stmt, 6, consumerStateID)
            } else {
                try bindNull(stmt, 6)
            }
            try bind(stmt, 7, digest)
            try bind(stmt, 8, stamp)
        }
        return InformationReuseEvent(
            reuseID: reuseID, sourceSettlementID: sourceSettlementID,
            sourceStateID: sourceStateID, demandID: demandID,
            sessionID: sessionID, consumerStateID: consumerStateID,
            canonicalDigest: digest, modelCalls: 0, reusedAt: stamp)
    }

    public func informationReuseEvent(demandID: String) throws -> InformationReuseEvent? {
        let stmt = try prepare("""
        SELECT reuse_id, source_settlement_id, source_state_id, demand_id,
               session_id, consumer_state_id, canonical_digest, model_calls,
               reused_at
        FROM information_reuse_events WHERE demand_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, demandID)
        guard try stepRowOrDone(stmt) else { return nil }
        func text(_ i: Int32) -> String {
            sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
        }
        return InformationReuseEvent(
            reuseID: text(0), sourceSettlementID: text(1), sourceStateID: text(2),
            demandID: text(3), sessionID: text(4),
            consumerStateID: sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : text(5),
            canonicalDigest: text(6),
            modelCalls: Int(sqlite3_column_int64(stmt, 7)),
            reusedAt: text(8))
    }

    public func informationDemand(demandID: String) throws -> InformationDemandRow? {
        let stmt = try prepare("""
        SELECT d.demand_id, d.state_id, d.session_id, d.query, d.input_digest,
               d.retrieval_settlement_id, d.state, d.continuity_id, d.client_identity_id,
               r.root_ids_json
        FROM information_demands d
        LEFT JOIN retrieval_settlements r ON r.demand_id=d.demand_id
        WHERE d.demand_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, demandID)
        guard try stepRowOrDone(stmt) else { return nil }
        func text(_ i: Int32) -> String? {
            sqlite3_column_text(stmt, i).map { String(cString: $0) }
        }
        return InformationDemandRow(
            demandID: text(0) ?? "", stateID: text(1), sessionID: text(2),
            continuityID: text(7), clientIdentityID: text(8),
            query: text(3) ?? "", inputDigest: text(4) ?? "",
            retrievalSettlementID: text(5), state: text(6) ?? "",
            rootIDs: text(9).flatMap {
                try? JSONDecoder().decode([String].self, from: Data($0.utf8))
            })
    }

    public struct InformationInput: Sendable {
        public let itemID: String
        public let contentAddress: String
        public init(itemID: String, contentAddress: String) {
            self.itemID = itemID
            self.contentAddress = contentAddress
        }
    }

    /// One physical source a retrieval actually read, with the digest that read
    /// was verified against. The digest is what makes the binding a claim about
    /// a *revision*: if the index has moved on by commit time, the claim is no
    /// longer true and the whole retrieval is refused rather than recorded.
    public struct SourceBinding: Sendable, Equatable {
        public let rootID: String
        public let relativePath: String
        public let binding: String
        public let expectedDigest: String
        /// Identity of the extracted/consumed item within the source dependency.
        /// The DB assigns an opaque source_item_id on first observation.
        public let itemKey: String?
        public let itemKeyword: String?
        /// Exact snippet delivered to the model, not the full source file.
        public let itemContent: String?
        /// Locator is diagnostic/re-extraction metadata, not source identity.
        public let itemLocator: String?

        public init(rootID: String, relativePath: String, binding: String = "content",
                    expectedDigest: String, itemKey: String? = nil,
                    itemKeyword: String? = nil, itemContent: String? = nil,
                    itemLocator: String? = nil) {
            self.rootID = rootID
            self.relativePath = relativePath
            self.binding = binding
            self.expectedDigest = expectedDigest
            self.itemKey = itemKey
            self.itemKeyword = itemKeyword
            self.itemContent = itemContent
            self.itemLocator = itemLocator
        }
    }

    /// A successfully reopened and digest-verified file plus the item-key
    /// population found for one query keyword scope. This is deliberately absent
    /// when the source was unavailable or its digest no longer matched.
    public struct SourceItemScopeObservation: Sendable, Equatable {
        public let rootID: String
        public let relativePath: String
        public let expectedDigest: String
        public let keywordIdentity: String
        public let itemKeyword: String
        public let presentItemKeys: [String]

        public init(rootID: String, relativePath: String, expectedDigest: String,
                    keywordIdentity: String, itemKeyword: String,
                    presentItemKeys: [String]) {
            self.rootID = rootID
            self.relativePath = relativePath
            self.expectedDigest = expectedDigest
            self.keywordIdentity = keywordIdentity
            self.itemKeyword = itemKeyword
            self.presentItemKeys = presentItemKeys
        }
    }

    public struct InformationRetrievalWrite: Sendable {
        public let demandID: String
        public let stateID: String?
        public let sessionID: String?
        public let continuityID: String?
        public let clientIdentityID: String?
        /// The demand's lifecycle identity. Two requests asking the same
        /// question share knowledge but never share request state, so this is
        /// what scopes the supersede rule below.
        public let requestIdentity: String?
        /// A demand this request already rendered into a model input; the
        /// supersede rule below must leave it alone (see `InformationLoop.Demand`).
        public let retainingDemandID: String?
        public let query: String
        public let rootIDs: [String]
        public let includeChat: Bool
        public let inputDigest: String
        public let payload: Data
        public let hitCount: Int
        public let itemIDs: [String]
        public let inputs: [InformationInput]
        /// Physical sources cited by this result. They are written inside the
        /// same transaction as the settlement, and each one is re-verified
        /// against `expectedDigest` first: a root settlement that committed
        /// between the read and this write invalidates the read, and an
        /// invalidation pass that ran in that gap would never see a binding
        /// written afterwards.
        public let sourceBindings: [SourceBinding]
        /// Successful per-file query-scope observations. These can establish
        /// that a consumed item is absent, but only after the exact source
        /// digest has been re-verified under the same write lock.
        public let sourceItemScopes: [SourceItemScopeObservation]
        /// Settlements cited by this result. Each is validated (own validity,
        /// payload digest, upstream closure) inside the write transaction, so
        /// the edge cannot be added after its dependency was invalidated.
        public let citedSettlements: [String]
        public let evaluatedAt: Date

        public init(demandID: String, stateID: String?, sessionID: String?,
                    continuityID: String? = nil,
                    clientIdentityID: String? = ESISDatabase.ownerNamespace,
                    requestIdentity: String? = nil,
                    retainingDemandID: String? = nil,
                    query: String, rootIDs: [String], includeChat: Bool,
                    inputDigest: String, payload: Data, hitCount: Int,
                    itemIDs: [String], inputs: [InformationInput],
                    sourceBindings: [SourceBinding] = [],
                    sourceItemScopes: [SourceItemScopeObservation] = [],
                    citedSettlements: [String] = [],
                    evaluatedAt: Date = Date()) {
            self.demandID = demandID; self.stateID = stateID
            self.sessionID = sessionID; self.continuityID = continuityID
            self.clientIdentityID = clientIdentityID
            self.requestIdentity = requestIdentity
            self.retainingDemandID = retainingDemandID
            self.query = query
            self.rootIDs = rootIDs; self.includeChat = includeChat
            self.inputDigest = inputDigest; self.payload = payload
            self.hitCount = hitCount; self.itemIDs = itemIDs
            self.inputs = inputs
            self.sourceBindings = sourceBindings
            self.sourceItemScopes = sourceItemScopes
            self.citedSettlements = citedSettlements
            self.evaluatedAt = evaluatedAt
        }
    }

    public struct InformationRetrievalCommit: Equatable, Sendable {
        public let retrievalSettlementID: String
        public let resultSHA256: String
        public let resultObjectID: String
    }

    /// Record one demand resolution as BOTH the IS retrieval settlement and the
    /// ES-visible settlement row, in a single transaction. The settlement row is
    /// `IS_RETRIEVAL` and carries no state: it is an IS-produced fact referenced
    /// by downstream model settlements through `dependency_edges`, never admitted
    /// as if a model had produced it.
    @discardableResult
    public func recordInformationRetrieval(
        _ write: InformationRetrievalWrite
    ) throws -> InformationRetrievalCommit {
        let resultSHA = NativeSHA256.hexDigest(write.payload)
        let settlementID = "is-retrieval:\(write.demandID)"
        var resultObjectID = ""
        let now = Self.stamp(write.evaluatedAt)
        try transaction {
            if let existing = try informationDemand(demandID: write.demandID) {
                guard existing.state == "RESOLVED" else {
                    throw InformationDemandError.invalidTransition(
                        demandID: write.demandID, from: existing.state, to: "RESOLVED")
                }
                guard existing.retrievalSettlementID == settlementID else {
                    throw InformationDemandError.retrievalBindingMismatch(
                        demandID: write.demandID,
                        expected: settlementID,
                        actual: existing.retrievalSettlementID ?? "")
                }
                // An invalidated or corrupt retrieval is not revived by writing
                // the same demand key again. A changed result must get a new id.
                guard let existingPayload = try informationRetrievalPayload(
                    demandID: write.demandID)
                else {
                    throw InformationDemandError.retrievalSettlementUnavailable(settlementID)
                }
                // One demand id names one immutable evaluation. A replay that
                // carries another payload — or another question, session or
                // basis under the same id — must not replace it: descendants
                // already depend on the settlement identity it published.
                guard existing.query == write.query,
                      existing.continuityID == write.continuityID,
                      existing.clientIdentityID == write.clientIdentityID,
                      write.clientIdentityID != nil || write.continuityID != nil
                        || existing.sessionID == write.sessionID,
                      existing.inputDigest == write.inputDigest,
                      existingPayload == write.payload else {
                    throw InformationDemandError.retrievalPayloadConflict(
                        demandID: write.demandID,
                        existingSHA256: NativeSHA256.hexDigest(existingPayload),
                        requestedSHA256: resultSHA)
                }
                // Exact replay is an idempotent read: do not append another
                // validity event/index entry or rewrite either settlement row.
                resultObjectID = resultSHA
                return
            }
            resultObjectID = try ensureObject(write.payload)
            try execBinding("""
            INSERT INTO settlements(settlement_id, state_id, schema_version, payload, payload_digest, signature, contract_version, settled_at, validation_status, payload_object_id)
            VALUES(?,NULL,?,?,?,NULL,?,?,?,?)
            ON CONFLICT(settlement_id) DO UPDATE SET
                schema_version=excluded.schema_version, payload_digest=excluded.payload_digest,
                settled_at=excluded.settled_at, validation_status=excluded.validation_status,
                payload_object_id=excluded.payload_object_id;
            """) { stmt in
                try bind(stmt, 1, settlementID)
                try bind(stmt, 2, "simigo.information-demand/v1")
                try bind(stmt, 3, Data())
                try bind(stmt, 4, resultSHA)
                try bind(stmt, 5, "simigo.is-retrieval/v1")
                try bind(stmt, 6, now)
                try bind(stmt, 7, "IS_RETRIEVAL")
                try bind(stmt, 8, resultObjectID)
            }
            try recordSettlementValidityEventInTransaction(
                settlementID: settlementID, validity: "valid", cause: nil, at: now)
            _ = try appendIndexEntryInTransaction(
                identity: "settlement:\(settlementID)", objectID: resultObjectID)
            _ = try appendIndexEntryInTransaction(
                identity: "demand:\(write.demandID)", objectID: resultObjectID)

            try execBinding("""
            INSERT INTO retrieval_settlements(
                demand_id, query, root_ids, root_ids_json, inputs_digest, result_sha256,
                result_json, hit_count, status, settled_at, result_object_id,
                include_chat, bridged_settlement_id)
            VALUES(?,?,?,?,?,?,'',?, 'valid',?,?,?,?)
            ON CONFLICT(demand_id) DO UPDATE SET
                query=excluded.query, root_ids=excluded.root_ids,
                root_ids_json=excluded.root_ids_json,
                inputs_digest=excluded.inputs_digest, result_sha256=excluded.result_sha256,
                result_json='', hit_count=excluded.hit_count, status='valid',
                settled_at=excluded.settled_at, result_object_id=excluded.result_object_id,
                include_chat=excluded.include_chat,
                bridged_settlement_id=excluded.bridged_settlement_id;
            """) { stmt in
                try bind(stmt, 1, write.demandID)
                try bind(stmt, 2, write.query)
                try bind(stmt, 3, write.rootIDs.joined(separator: ","))
                try bind(stmt, 4, try Self.canonicalJSON(Array(Set(write.rootIDs)).sorted()))
                try bind(stmt, 5, "v2:\(write.inputDigest)")
                try bind(stmt, 6, resultSHA)
                try bind(stmt, 7, Int64(write.hitCount))
                try bind(stmt, 8, now)
                try bind(stmt, 9, resultObjectID)
                try bind(stmt, 10, Int64(write.includeChat ? 1 : 0))
                try bind(stmt, 11, settlementID)
            }

            let itemsJSON = (try? JSONSerialization.data(
                withJSONObject: write.itemIDs, options: [.sortedKeys, .withoutEscapingSlashes]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            let demandRows = try execBinding("""
            INSERT INTO information_demands(
                demand_id, state_id, session_id, continuation_point, query,
                required_item_ids_json, pending_obligations_json,
                continuation_conditions_json, input_digest, retrieval_demand_id,
                retrieval_settlement_id, state, created_at, request_identity,
                continuity_id, client_identity_id)
            VALUES(?,?,?,'information-retrieval',?,?,'[]','[]',?,?,?,'RESOLVED',?,?,?,?)
            ON CONFLICT(demand_id) DO UPDATE SET
                state_id=excluded.state_id, session_id=excluded.session_id,
                continuity_id=excluded.continuity_id,
                client_identity_id=excluded.client_identity_id,
                query=excluded.query,
                required_item_ids_json=excluded.required_item_ids_json,
                input_digest=excluded.input_digest,
                retrieval_demand_id=excluded.retrieval_demand_id,
                retrieval_settlement_id=excluded.retrieval_settlement_id,
                request_identity=excluded.request_identity,
                state='RESOLVED'
            WHERE information_demands.state='RESOLVED';
            """) { stmt in
                try bind(stmt, 1, write.demandID)
                try bind(stmt, 2, write.stateID)
                try bind(stmt, 3, write.sessionID)
                try bind(stmt, 4, write.query)
                try bind(stmt, 5, itemsJSON)
                try bind(stmt, 6, write.inputDigest)
                try bind(stmt, 7, write.demandID)
                try bind(stmt, 8, settlementID)
                try bind(stmt, 9, now)
                try bind(stmt, 10, write.requestIdentity)
                try bind(stmt, 11, write.continuityID)
                try bind(stmt, 12, write.clientIdentityID)
            }
            guard demandRows == 1 else {
                let current = try informationDemand(demandID: write.demandID)?.state ?? "missing"
                throw InformationDemandError.invalidTransition(
                    demandID: write.demandID, from: current, to: "RESOLVED")
            }
            // A newer resolution of the same question IN THE SAME REQUEST
            // supersedes the old one. Knowledge is shared across sessions, but
            // request state is not: another request — including a no-session
            // call — must never supersede this demand.
            try execBinding("""
            UPDATE information_demands SET state='SUPERSEDED'
            WHERE (
                (client_identity_id IS NOT NULL AND client_identity_id IS ?)
                OR (client_identity_id IS NULL AND continuity_id IS NOT NULL
                    AND continuity_id IS ?)
                OR (client_identity_id IS NULL AND continuity_id IS NULL
                    AND session_id IS ?)
            ) AND request_identity IS ? AND query=?
              AND demand_id<>? AND demand_id<>? AND state='RESOLVED';
            """) { stmt in
                try bind(stmt, 1, write.clientIdentityID)
                try bind(stmt, 2, write.continuityID)
                try bind(stmt, 3, write.sessionID)
                try bind(stmt, 4, write.requestIdentity)
                try bind(stmt, 5, write.query)
                try bind(stmt, 6, write.demandID)
                try bind(stmt, 7, write.retainingDemandID ?? "")
            }
            // Candidates are not written to the dependency table: write.inputs is this
            // retrieval's candidate set, not a dependency of the result.
            // `settlement_bindings` and content-settle; a repeat adds hundreds of rows.
            // Sources and cited settlements are part of the same atomic claim
            // as the result itself. Writing them after COMMIT left a window in
            // which the source update could invalidate the (empty) closure and
            // then the bindings would land behind the invalidation, leaving a
            // stale answer advertised as valid forever.
            // A source-scope observation can establish item absence only
            // after its file bytes were re-read and matched to the expected
            // index digest. This all runs before inserting current item bindings.
            for scope in write.sourceItemScopes {
                try insertVerifiedSourceItemScopeInTransaction(scope)
            }
            for binding in write.sourceBindings {
                try insertVerifiedSourceBindingInTransaction(
                    settlementID: settlementID, binding: binding)
            }
            for cited in write.citedSettlements {
                try insertCitedSettlementEdgeInTransaction(
                    fromSettlement: settlementID, toSettlement: cited)
            }
        }
        return InformationRetrievalCommit(
            retrievalSettlementID: settlementID,
            resultSHA256: resultSHA, resultObjectID: resultObjectID)
    }

    /// Caller owns the transaction. Records the successful population for
    /// one query-keyword scope. Old item identities absent from this exact scope
    /// receive an append-only ABSENT value revision; only their dependency closure
    /// is invalidated. This must never be called for an unavailable or stale file.
    private func insertVerifiedSourceItemScopeInTransaction(
        _ observation: SourceItemScopeObservation
    ) throws {
        let stmt = try prepare("""
        SELECT COALESCE(e.status,'present'), e.content_digest
          FROM external_files e
         WHERE e.root_id=? AND e.relative_path=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, observation.rootID)
        try bind(stmt, 2, observation.relativePath)
        guard try stepRowOrDone(stmt) else {
            throw DatabaseError.sql("source item scope source is not indexed")
        }
        let digest = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
        // The caller already opened and verified these bytes. A legacy
        // persisted missing status cannot overrule this successful observation;
        // an actually unavailable source never reaches this writer.
        guard digest == observation.expectedDigest else {
            throw InformationDemandError.sourceRevisionChanged(
                rootID: observation.rootID, relativePath: observation.relativePath,
                expectedDigest: observation.expectedDigest, actualDigest: digest)
        }

        guard observation.keywordIdentity.count == 64,
              observation.keywordIdentity.allSatisfy({ $0.isHexDigit }),
              !observation.itemKeyword.isEmpty else {
            throw DatabaseError.sql("source item scope identity is malformed")
        }
        // v2 item keys carry an explicit scope-format prefix. Do not
        // reinterpret item identities written by the earlier matched-subset
        // scheme as members of this complete-query scope.
        let prefix = "scope-v2:" + observation.keywordIdentity.lowercased() + ":"
        var present = Set<String>()
        for key in observation.presentItemKeys {
            guard key.hasPrefix(prefix), key.count > prefix.count else {
                throw DatabaseError.sql("source item scope contains a foreign item key")
            }
            present.insert(key)
        }

        let dependencyID = try ensureExternalSourceDependencyInTransaction(
            rootID: observation.rootID, relativePath: observation.relativePath)
        let fileValueAddress: String
        if let carriedAddress = try fileContentObject(
            rootID: observation.rootID, relativePath: observation.relativePath) {
            fileValueAddress = carriedAddress
        } else {
            fileValueAddress = try ensureObject(Data(observation.expectedDigest.utf8))
        }
        _ = try recordExternalSourceContentObservationInTransaction(
            dependencyID: dependencyID, rootID: observation.rootID,
            relativePath: observation.relativePath,
            contentAddress: fileValueAddress,
            sourceDigest: observation.expectedDigest,
            reason: "source-item-scope-observation")
        let oldItems = try prepare("""
        SELECT source_item_id, item_key
          FROM external_source_items
         WHERE dependency_id=? AND substr(item_key,1,?)=?;
        """)
        defer { sqlite3_finalize(oldItems) }
        try bind(oldItems, 1, dependencyID)
        try bind(oldItems, 2, Int64(prefix.utf8.count))
        try bind(oldItems, 3, prefix)
        var absent: [String] = []
        while try stepRowOrDone(oldItems) {
            let sourceItemID = sqlite3_column_text(oldItems, 0)
                .map { String(cString: $0) } ?? ""
            let itemKey = sqlite3_column_text(oldItems, 1)
                .map { String(cString: $0) } ?? ""
            if !present.contains(itemKey), !sourceItemID.isEmpty {
                absent.append(sourceItemID)
            }
        }

        for sourceItemID in absent {
            let tombstone = try Self.canonicalJSON([
                "schema": "simigo.source-item-observation/v1",
                "source_item_id": sourceItemID,
                "availability": "absent",
                "keyword_identity": observation.keywordIdentity,
                "item_keyword": observation.itemKeyword,
            ])
            let address = try ensureObject(Data(tombstone.utf8))
            let itemDependencyID = "source-item:\(sourceItemID)"
            let result = try appendDependencyIfChangedInTransaction(
                dependencyID: itemDependencyID, contentAddress: address,
                reason: "source-item-absent")
            if result.changed {
                let affected = try affectedClosure(sourceItemID: sourceItemID)
                try markSettlementsInvalidInTransaction(
                    affected, cause: "source-item-absent:\(sourceItemID)")
            }
        }
    }

    /// A successfully read file that is not valid UTF-8 cannot contain any
    /// extracted textual item, so retire only those existing item identities:
    /// preserve their history and invalidate their consumers.
    /// Callers must have an observed byte read and a verified file digest;
    /// missing or unavailable files do not qualify.
    func markAllSourceItemsAbsentInTransaction(
        dependencyID: String, reason: String
    ) throws -> [String] {
        let stmt = try prepare("""
        SELECT source_item_id FROM external_source_items
         WHERE dependency_id=? ORDER BY source_item_id;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, dependencyID)
        var itemIDs: [String] = []
        while try stepRowOrDone(stmt) {
            let value = sqlite3_column_text(stmt, 0)
                .map { String(cString: $0) } ?? ""
            if !value.isEmpty { itemIDs.append(value) }
        }

        var invalidated = Set<String>()
        for sourceItemID in itemIDs {
            let tombstone = try Self.canonicalJSON([
                "schema": "simigo.source-item-observation/v1",
                "source_item_id": sourceItemID,
                "availability": "absent",
                "reason": reason,
            ])
            let address = try ensureObject(Data(tombstone.utf8))
            let itemDependencyID = "source-item:\(sourceItemID)"
            let result = try appendDependencyIfChangedInTransaction(
                dependencyID: itemDependencyID, contentAddress: address,
                reason: reason)
            if result.changed {
                let affected = try affectedClosure(sourceItemID: sourceItemID)
                try markSettlementsInvalidInTransaction(
                    affected, cause: "\(reason):\(sourceItemID)")
                invalidated.formUnion(affected)
            }
        }
        return Array(invalidated)
    }

    /// Caller owns the transaction. Inserts one source binding only after the
    /// indexed revision still matches the digest the retrieval actually read.
    private func insertVerifiedSourceBindingInTransaction(
        settlementID: String, binding: SourceBinding
    ) throws {
        let stmt = try prepare("""
        SELECT e.file_id, COALESCE(e.status,'present'), c.content_sha256
        FROM external_files e
        LEFT JOIN file_contents c
          ON c.root_id=e.root_id AND c.relative_path=e.relative_path
        WHERE e.root_id=? AND e.relative_path=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, binding.rootID)
        try bind(stmt, 2, binding.relativePath)
        guard try stepRowOrDone(stmt) else {
            throw DatabaseError.sql(
                "recordInformationRetrieval: source file not indexed: "
                    + "\(binding.rootID)/\(binding.relativePath)")
        }
        let fileID = sqlite3_column_int64(stmt, 0)
        let digest = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
        guard digest == binding.expectedDigest else {
            throw InformationDemandError.sourceRevisionChanged(
                rootID: binding.rootID, relativePath: binding.relativePath,
                expectedDigest: binding.expectedDigest, actualDigest: digest)
        }

        let dependencyID = try ensureExternalSourceDependencyInTransaction(
            rootID: binding.rootID, relativePath: binding.relativePath)
        if let address = try fileContentObject(
            rootID: binding.rootID, relativePath: binding.relativePath)
        {
            _ = try recordExternalSourceContentObservationInTransaction(
                dependencyID: dependencyID, rootID: binding.rootID,
                relativePath: binding.relativePath, contentAddress: address,
                sourceDigest: binding.expectedDigest,
                reason: "file-byte-observation")
        }

        if let itemKey = binding.itemKey,
           let itemKeyword = binding.itemKeyword,
           let itemContent = binding.itemContent,
           let itemLocator = binding.itemLocator,
           !itemKey.isEmpty, !itemKeyword.isEmpty, !itemContent.isEmpty {
            let itemData = Data(itemContent.utf8)
            let itemDigest = NativeSHA256.hexDigest(itemData)
            let itemAddress = try ensureObject(itemData)
            let sourceItemID: String
            let lookup = try prepare("""
            SELECT source_item_id FROM external_source_items
             WHERE dependency_id=? AND item_key=?;
            """)
            defer { sqlite3_finalize(lookup) }
            try bind(lookup, 1, dependencyID)
            try bind(lookup, 2, itemKey)
            if try stepRowOrDone(lookup) {
                sourceItemID = sqlite3_column_text(lookup, 0)
                    .map { String(cString: $0) } ?? ""
            } else {
                sourceItemID = UUID().uuidString.lowercased()
                try execBinding("""
                INSERT INTO external_source_items(
                    source_item_id, dependency_id, item_key, created_at)
                VALUES(?,?,?,?);
                """) { insert in
                    try bind(insert, 1, sourceItemID)
                    try bind(insert, 2, dependencyID)
                    try bind(insert, 3, itemKey)
                    try bind(insert, 4, Self.stamp(Date()))
                }
            }
            guard !sourceItemID.isEmpty else {
                throw DatabaseError.sql("source item identity could not be resolved")
            }
            let itemDependencyID = "source-item:\(sourceItemID)"
            let itemObservation = try appendDependencyIfChangedInTransaction(
                dependencyID: itemDependencyID,
                contentAddress: itemAddress,
                reason: "source-item-observation")
            if itemObservation.changed {
                let affected = try affectedClosure(sourceItemID: sourceItemID)
                try markSettlementsInvalidInTransaction(
                    affected, cause: "source-item-revision:\(sourceItemID)")
            }
            let itemRevision = itemObservation.revision
            try execBinding("""
            INSERT INTO settlement_source_item_bindings(
                settlement_id, dependency_id, source_item_id, item_content_address,
                item_digest, item_keyword, item_locator, revision, recorded_at)
            VALUES(?,?,?,?,?,?,?,?,?)
            ON CONFLICT(settlement_id, source_item_id) DO NOTHING;
            """) { insert in
                try bind(insert, 1, settlementID)
                try bind(insert, 2, dependencyID)
                try bind(insert, 3, sourceItemID)
                try bind(insert, 4, itemAddress)
                try bind(insert, 5, itemDigest)
                try bind(insert, 6, itemKeyword)
                try bind(insert, 7, itemLocator)
                try bind(insert, 8, Int64(itemRevision))
                try bind(insert, 9, Self.stamp(Date()))
            }
            try execBinding("""
            INSERT INTO settlement_bindings(
                settlement_id, name, value_digest, source_root_id, source_file_id,
                source_dependency_id)
            VALUES(?,?,?,?,?,?);
            """) { insert in
                try bind(insert, 1, settlementID)
                try bind(insert, 2, "source-item:\(sourceItemID)")
                try bind(insert, 3, itemDigest)
                try bind(insert, 4, binding.rootID)
                try bind(insert, 5, fileID)
                try bind(insert, 6, dependencyID)
            }
        } else {
            // Backwards-compatible file-level binding for callers that do not
            // yet supply an extracted-item identity.
            try execBinding("""
            INSERT INTO settlement_bindings(
                settlement_id, name, value_digest, source_root_id, source_file_id,
                source_dependency_id)
            VALUES(?,?,'source',?,?,?);
            """) { insert in
                try bind(insert, 1, settlementID)
                try bind(insert, 2, binding.binding)
                try bind(insert, 3, binding.rootID)
                try bind(insert, 4, fileID)
                try bind(insert, 5, dependencyID)
            }
        }
    }

    /// Caller owns the transaction. Validates the cited settlement under the
    /// same write lock that records the edge, so an upstream invalidation can
    /// neither precede the check nor slip in before the edge exists.
    private func insertCitedSettlementEdgeInTransaction(
        fromSettlement: String, toSettlement: String, kind: String = "citation"
    ) throws {
        let address = try validatedSettlementDependencyObjectID(toSettlement)
        try execBinding("""
        INSERT INTO dependency_edges(from_settlement, to_settlement, kind)
        SELECT ?,?,?
        WHERE NOT EXISTS (
            SELECT 1 FROM dependency_edges
            WHERE from_settlement=? AND to_settlement=? AND kind=?);
        """) { stmt in
            try bind(stmt, 1, fromSettlement)
            try bind(stmt, 2, toSettlement)
            try bind(stmt, 3, kind)
            try bind(stmt, 4, fromSettlement)
            try bind(stmt, 5, toSettlement)
            try bind(stmt, 6, kind)
        }
        _ = try appendDependencyInTransaction(
            dependencyID: "settlement:\(fromSettlement) -> settlement:\(toSettlement)",
            contentAddress: address, reason: kind)
    }

    /// The verified result payload of a recorded demand, or nil when the demand
    /// or its payload object is missing. Digest is re-checked against the row.
    /// A settlement invalidated by an upstream source change is never returned:
    /// the reader must re-execute against the new content revision.
    public func informationRetrievalPayload(demandID: String) throws -> Data? {
        let stmt = try prepare("""
        SELECT s.payload_digest, s.payload_object_id
        FROM retrieval_settlements r
        JOIN settlements s ON s.settlement_id=r.bridged_settlement_id
        JOIN settlement_current_validity v ON v.settlement_id=s.settlement_id
        WHERE r.demand_id=? AND r.status='valid'
          AND v.validity='valid' AND v.invalidated_at IS NULL;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, demandID)
        guard try stepRowOrDone(stmt) else { return nil }
        let digest = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
        guard let objectText = sqlite3_column_text(stmt, 1) else { return nil }
        let objectID = String(cString: objectText)
        let data = try readObject(objectID)
        guard NativeSHA256.hexDigest(data) == digest else {
            throw DatabaseError.sql(
                "informationRetrievalPayload: payload digest mismatch for demand \(demandID)")
        }
        return data
    }

    public struct InformationAdvancementWrite: Sendable {
        public let demandID: String
        public let stateID: String
        public let settlementID: String
        public let retrievalSettlementID: String
        public let actions: [String]
        public let result: Data
        public let advancedAt: Date

        public init(demandID: String, stateID: String, settlementID: String,
                    retrievalSettlementID: String, actions: [String],
                    result: Data, advancedAt: Date = Date()) {
            self.demandID = demandID; self.stateID = stateID
            self.settlementID = settlementID
            self.retrievalSettlementID = retrievalSettlementID
            self.actions = actions; self.result = result
            self.advancedAt = advancedAt
        }
    }

    /// Mark a demand advanced by a settled model result: links the settlement to
    /// the retrieval settlement it depends on, so invalidating retrieved inputs
    /// cascades into every result derived from them.
    @discardableResult
    public func recordInformationAdvancement(
        _ write: InformationAdvancementWrite
    ) throws -> String {
        let advancementID = UUID().uuidString
        return try transactionResult {
            try insertInformationAdvancementRows(write, advancementID: advancementID)
        }
    }

    /// Commit a Responses continuation whose child settlement already exists.
    /// Chat, advancement, the session link and summary are committed together
    /// against that exact valid settlement.
    @discardableResult
    public func commitChatTurnWithExistingSettlement(
        _ chatTurn: ChatTurnCommit, settlementID: String, stateID: String,
        modelIdentity: String, demandID: String, retrievalSettlementID: String,
        actions: [String], query: String
    ) throws -> Int64 {
        guard !settlementID.isEmpty, !stateID.isEmpty,
              !demandID.isEmpty, !retrievalSettlementID.isEmpty else {
            throw DatabaseError.sql("existing-settlement chat commit requires complete identity")
        }
        return try transactionResult {
            guard let producer = try settlementReceipt(settlementID),
                  producer.validity == "valid", producer.stateID == stateID else {
                throw DatabaseError.sql("existing Responses settlement is missing, invalid or bound to another state")
            }
            guard let retrieval = try settlementReceipt(retrievalSettlementID),
                  retrieval.validity == "valid",
                  retrieval.validationStatus == "IS_RETRIEVAL" else {
                throw DatabaseError.sql("Responses retrieval settlement is missing, invalid or not an IS retrieval")
            }
            let assistantID = try insertChatTurnRows(chatTurn)
            _ = try insertInformationAdvancementRows(.init(
                demandID: demandID, stateID: stateID, settlementID: settlementID,
                retrievalSettlementID: retrievalSettlementID,
                actions: actions, result: producer.payload))
            try insertChatSessionLink(
                sessionID: chatTurn.sessionID, stateID: stateID, modelIdentity: modelIdentity)
            _ = try recordSettlementSummaryInTransaction(
                settlementID: settlementID, sessionID: chatTurn.sessionID,
                query: query, settledAt: chatTurn.createdAt)
            return assistantID
        }
    }

    /// Caller owns the transaction so advancement can commit atomically with the
    /// settlement and child state that produced it.
    @discardableResult
    func insertInformationAdvancementRows(
        _ write: InformationAdvancementWrite,
        advancementID: String = UUID().uuidString
    ) throws -> String {
        let actionsJSON = (try? JSONSerialization.data(
            withJSONObject: write.actions, options: [.sortedKeys, .withoutEscapingSlashes]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let resultJSON = String(decoding: write.result, as: UTF8.self)
        let now = Self.stamp(write.advancedAt)

        guard let demand = try informationDemand(demandID: write.demandID) else {
            throw InformationDemandError.missingDemand(write.demandID)
        }
        guard demand.retrievalSettlementID == write.retrievalSettlementID else {
            throw InformationDemandError.retrievalBindingMismatch(
                demandID: write.demandID,
                expected: demand.retrievalSettlementID ?? "",
                actual: write.retrievalSettlementID)
        }
        guard let retrieval = try settlementReceipt(write.retrievalSettlementID),
              retrieval.validity == "valid",
              retrieval.validationStatus == "IS_RETRIEVAL",
              try informationRetrievalPayload(demandID: write.demandID) != nil else {
            throw InformationDemandError.retrievalSettlementUnavailable(
                write.retrievalSettlementID)
        }
        guard let producer = try settlementReceipt(write.settlementID),
              producer.validity == "valid",
              producer.stateID == write.stateID else {
            throw InformationDemandError.producerSettlementUnavailable(write.settlementID)
        }

        func commitAdvancement(_ id: String) throws {
            try execBinding("""
            INSERT INTO information_advancements(
                advancement_id, demand_id, state_id, settlement_id,
                retrieval_settlement_id, actions_json, result_json, advanced_at)
            VALUES(?,?,?,?,?,?,?,?);
            """) { stmt in
                try bind(stmt, 1, id)
                try bind(stmt, 2, write.demandID)
                try bind(stmt, 3, write.stateID)
                try bind(stmt, 4, write.settlementID)
                try bind(stmt, 5, write.retrievalSettlementID)
                try bind(stmt, 6, actionsJSON)
                try bind(stmt, 7, resultJSON)
                try bind(stmt, 8, now)
            }
            try execBinding("""
            INSERT INTO dependency_edges(from_settlement, to_settlement, kind)
            SELECT ?,?,?
            WHERE NOT EXISTS (
                SELECT 1 FROM dependency_edges
                WHERE from_settlement=? AND to_settlement=? AND kind='information-demand');
            """) { stmt in
                try bind(stmt, 1, write.settlementID)
                try bind(stmt, 2, write.retrievalSettlementID)
                try bind(stmt, 3, "information-demand")
                try bind(stmt, 4, write.settlementID)
                try bind(stmt, 5, write.retrievalSettlementID)
            }
            if let address = try settlementPayloadObject(write.retrievalSettlementID) {
                _ = try appendDependencyInTransaction(
                    dependencyID: "settlement:\(write.settlementID) -> settlement:\(write.retrievalSettlementID)",
                    contentAddress: address,
                    reason: "information-demand")
            }
        }

        // A retry of the same answer is idempotent. A DIFFERENT child of the
        // same demand is a fork, not a conflict: the demand's parent (the
        // retrieval settlement, already pinned by the binding guard above)
        // stays, and a tool continuation advances from it to a new child. The
        // reader takes the newest row (`answeredDemand`, `ORDER BY rowid DESC`).
        let existing = try prepare("""
        SELECT advancement_id, state_id, settlement_id,
               retrieval_settlement_id, actions_json, result_json
        FROM information_advancements
        WHERE demand_id=? ORDER BY rowid DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(existing) }
        try bind(existing, 1, write.demandID)
        if try stepRowOrDone(existing) {
            func text(_ index: Int32) -> String {
                sqlite3_column_text(existing, index)
                    .map { String(cString: $0) } ?? ""
            }
            let existingID = text(0)
            let existingState = text(1)
            let existingSettlement = text(2)
            let existingRetrieval = text(3)
            let existingActions = text(4)
            let existingResult = text(5)
            if demand.state == "ADVANCED",
               existingState == write.stateID,
               existingSettlement == write.settlementID,
               existingRetrieval == write.retrievalSettlementID,
               existingActions == actionsJSON,
               existingResult == resultJSON {
                return existingID
            }
            guard demand.state == "ADVANCED",
                  existingRetrieval == write.retrievalSettlementID else {
                throw InformationDemandError.advancementConflict(
                    demandID: write.demandID,
                    existingSettlementID: existingSettlement,
                    requestedSettlementID: write.settlementID)
            }
            try commitAdvancement(advancementID)
            return advancementID
        }
        guard demand.state == "RESOLVED" else {
            throw InformationDemandError.invalidTransition(
                demandID: write.demandID, from: demand.state, to: "ADVANCED")
        }
        let changed = try execBinding("""
        UPDATE information_demands SET state='ADVANCED'
        WHERE demand_id=? AND state='RESOLVED' AND retrieval_settlement_id=?;
        """) { stmt in
            try bind(stmt, 1, write.demandID)
            try bind(stmt, 2, write.retrievalSettlementID)
        }
        guard changed == 1 else {
            let current = try informationDemand(demandID: write.demandID)?.state ?? "missing"
            throw InformationDemandError.invalidTransition(
                demandID: write.demandID, from: current, to: "ADVANCED")
        }
        try commitAdvancement(advancementID)
        return advancementID
    }

    // MARK: - Settlement consumption (Stage B)

    /// Everything the write half of a consumption needs. The caller (see
    /// `SettlementConsumption`) has already re-admitted the named source
    /// and re-checked the contract/canonical basis INSIDE the same transaction;
    /// this plan is only the set of rows to commit.
    struct SettlementConsumptionPlan {
        let consumptionID: String
        let sourceSettlementID: String
        let sourcePayloadDigest: String
        let consumerState: ChildExecutionState
        let consumerIdentity: SettlementIdentityBinding.Identity
        let sessionID: String?
        let continuityID: String?
        let clientIdentityID: String?
        let consumerResultContractJSON: Data
        let consumedValue: String
        let demandID: String
        let query: String
        let rootIDs: [String]
        let canonicalText: String
        let canonicalDigest: String
        let contractID: String
        let demandClass: String
        let contractVersion: String
        let requiredIdentityJSON: String
        let extractField: String
        let basisJSON: Data
        let consumedAt: Date
    }

    struct SettlementConsumptionCommit: Equatable, Sendable {
        let consumptionID: String
        let consumerSettlementID: String
        let advancementID: String
        let demandID: String
    }

    /// Write one consumption as a single authoritative unit. Caller owns the
    /// transaction, so the source re-admission and every row below either commit
    /// together or roll back together.
    ///
    /// The consumer settlement is `DERIVED_CONSUMPTION`: it carries the consumed
    /// value sealed under the consumer's result contract, binds the CONSUMER's
    /// identity (never the producer's), records no KV representation, and is
    /// linked to the source through both `dependency_edges` and the append-only
    /// dependency ledger. It is therefore chainable but never mistakable for a
    /// model generation.
    func recordSettlementConsumption(
        _ plan: SettlementConsumptionPlan
    ) throws -> SettlementConsumptionCommit {
        let settled = try SettlementAuthority.authorize(
            generatedText: plan.consumedValue,
            contractJSON: plan.consumerResultContractJSON,
            verifiedBindings: [:],
            settledAt: plan.consumedAt)
        let consumerSettlementID = UUID().uuidString
        let advancementID = UUID().uuidString

        try insertExecutionStateRow(
            id: plan.consumerState.id, parentID: plan.consumerState.parentID,
            modelIdentity: plan.consumerState.modelIdentity,
            tokenizerIdentity: plan.consumerIdentity.tokenizer,
            position: plan.consumerState.position,
            continuationID: plan.consumerState.continuationID,
            anchor: plan.consumerState.anchor,
            lifecycle: "active", createdAt: plan.consumerState.createdAt,
            nextInput: plan.consumerState.nextInput,
            prefixJSON: plan.consumerState.prefixJSON,
            continuityID: plan.continuityID,
            branchID: plan.consumerState.branchID,
            clientIdentityID: plan.clientIdentityID)

        try insertNativeSettlementRows(
            settled, settlementID: consumerSettlementID,
            stateID: plan.consumerState.id,
            validationStatusOverride: "DERIVED_CONSUMPTION")
        try insertDerivedBindingRows(
            settlementID: consumerSettlementID,
            rows: SettlementIdentityBinding.consumerBindings(
                for: plan.consumerIdentity))

        try execBinding("""
        INSERT INTO settlement_consumptions(
            consumption_id, source_settlement_id, consumer_state_id,
            consumer_settlement_id, demand_id, contract_id, demand_class,
            contract_version, canonical_digest, basis_json, model_calls, created_at)
        VALUES(?,?,?,?,?,?,?,?,?,?,0,?);
        """) { stmt in
            try bind(stmt, 1, plan.consumptionID)
            try bind(stmt, 2, plan.sourceSettlementID)
            try bind(stmt, 3, plan.consumerState.id)
            try bind(stmt, 4, consumerSettlementID)
            try bind(stmt, 5, plan.demandID)
            try bind(stmt, 6, plan.contractID)
            try bind(stmt, 7, plan.demandClass)
            try bind(stmt, 8, plan.contractVersion)
            try bind(stmt, 9, plan.canonicalDigest)
            try bind(stmt, 10, plan.basisJSON)
            try bind(stmt, 11, Self.stamp(plan.consumedAt))
        }

        try execBinding("""
        INSERT INTO dependency_edges(from_settlement, to_settlement, kind)
        SELECT ?,?,?
        WHERE NOT EXISTS (
            SELECT 1 FROM dependency_edges
            WHERE from_settlement=? AND to_settlement=? AND kind='settlement-consumption');
        """) { stmt in
            try bind(stmt, 1, consumerSettlementID)
            try bind(stmt, 2, plan.sourceSettlementID)
            try bind(stmt, 3, "settlement-consumption")
            try bind(stmt, 4, consumerSettlementID)
            try bind(stmt, 5, plan.sourceSettlementID)
        }
        if let address = try settlementPayloadObject(plan.sourceSettlementID) {
            _ = try appendDependencyInTransaction(
                dependencyID: "settlement:\(consumerSettlementID) -> settlement:\(plan.sourceSettlementID)",
                contentAddress: address,
                reason: "settlement-consumption")
        }

        let itemsJSON = "[]"
        let demandRows = try execBinding("""
        INSERT INTO information_demands(
            demand_id, state_id, session_id, continuation_point, query,
            required_item_ids_json, pending_obligations_json,
            continuation_conditions_json, input_digest, retrieval_demand_id,
            retrieval_settlement_id, state, created_at, continuity_id,
            client_identity_id)
        VALUES(?,?,?,'settlement-consumption',?,?,'[]','[]',?,NULL,NULL,'ADVANCED',?,?,?)
        ON CONFLICT(demand_id) DO UPDATE SET
            state_id=excluded.state_id, session_id=excluded.session_id,
            continuity_id=excluded.continuity_id, query=excluded.query,
            input_digest=excluded.input_digest, state='ADVANCED'
        WHERE information_demands.state='ADVANCED'
          AND information_demands.client_identity_id IS excluded.client_identity_id
          AND information_demands.continuity_id IS excluded.continuity_id;
        """) { stmt in
            try bind(stmt, 1, plan.demandID)
            try bind(stmt, 2, plan.consumerState.id)
            try bind(stmt, 3, plan.sessionID)
            try bind(stmt, 4, plan.query)
            try bind(stmt, 5, itemsJSON)
            try bind(stmt, 6, plan.canonicalDigest)
            try bind(stmt, 7, Self.stamp(plan.consumedAt))
            try bind(stmt, 8, plan.continuityID)
            try bind(stmt, 9, plan.clientIdentityID)
        }
        guard demandRows == 1 else {
            let current = try informationDemand(demandID: plan.demandID)?.state ?? "missing"
            throw InformationDemandError.invalidTransition(
                demandID: plan.demandID, from: current, to: "ADVANCED")
        }
        try execBinding("""
        INSERT INTO information_advancements(
            advancement_id, demand_id, state_id, settlement_id,
            retrieval_settlement_id, actions_json, result_json, advanced_at)
        VALUES(?,?,?,?,NULL,?,?,?);
        """) { stmt in
            try bind(stmt, 1, advancementID)
            try bind(stmt, 2, plan.demandID)
            try bind(stmt, 3, plan.consumerState.id)
            try bind(stmt, 4, consumerSettlementID)
            try bind(stmt, 5, "[\"consume-settlement\"]")
            try bind(stmt, 6, String(decoding: settled.validatedPayload, as: UTF8.self))
            try bind(stmt, 7, Self.stamp(plan.consumedAt))
        }

        // A derived result is citable downstream, but only with its provenance.
        // The summary reads the consumption row written above.
        _ = try recordSettlementSummaryInTransaction(
            settlementID: consumerSettlementID, sessionID: nil,
            query: plan.query, settledAt: plan.consumedAt)

        return SettlementConsumptionCommit(
            consumptionID: plan.consumptionID,
            consumerSettlementID: consumerSettlementID,
            advancementID: advancementID,
            demandID: plan.demandID)
    }

    // MARK: - Settlement reuse declaration (Stage B)

    /// The reuse terms a settlement publishes at settlement time. A settlement
    /// without this row is NOT consumable: reusability is a declared property of
    /// the settled result, never inferred from text similarity.
    public struct SettlementReuseDeclaration: Equatable, Sendable {
        public let settlementID: String
        public let contractID: String
        public let demandClass: String
        public let contractVersion: String
        public let query: String
        public let rootIDs: [String]
        public let canonicalText: String
        public let canonicalDigest: String
        public let requiredIdentityJSON: String
        public let extractField: String
        public let declaredAt: String
    }

    /// Declare that `settlementID` may be consumed verbatim for exactly the
    /// canonical input basis computed here. Runs in its own write transaction,
    /// so the recorded basis is the basis at declaration time. Re-declaring the
    /// same terms is idempotent; changing them is refused rather than silently
    /// rewriting terms a consumer may already have relied on.
    @discardableResult
    public func declareSettlementReuseContract(
        settlementID: String,
        contractID: String,
        demandClass: String,
        contractVersion: String,
        query: String,
        rootIDs: [String]? = nil,
        extractField: String = "content",
        requiredConsumerIdentity: SettlementIdentityBinding.Identity? = nil,
        declaredAt: Date = Date()
    ) throws -> SettlementReuseDeclaration {
        try transactionResult {
            guard let row = try settlementAdmissionRow(settlementID: settlementID) else {
                throw SettlementConsumption.Refusal.unknownSource(settlementID)
            }
            guard row.validationStatus != "MIGRATED_LEGACY" else {
                throw SettlementConsumption.Refusal.unknownSource(settlementID)
            }
            guard row.validity == "valid" else {
                throw SettlementConsumption.Refusal.sourceNotValid(settlementID)
            }
            guard SettlementAuthority.payloadDigestMatches(
                row.payload, recordedDigest: row.recordedPayloadDigest)
            else {
                throw SettlementConsumption.Refusal.sourceTampered(settlementID)
            }
            let canonical = try canonicalDemandInput(query: query, rootIDs: rootIDs)
            // The declared root set is what the demand NAMED, not only the roots
            // that currently carry files: an extra empty root must still count as
            // a different demand.
            let requestedRoots = (rootIDs?.isEmpty == false)
                ? Array(Set(rootIDs!)).sorted()
                : canonical.rootIDs
            // Engine identity is provenance by default. It becomes a reuse
            // restriction only when the task explicitly declares the consumer
            // identity as semantically material.
            let identityJSON: String
            if let requiredConsumerIdentity {
                guard requiredConsumerIdentity.isSpecified else {
                    throw SettlementConsumption.Refusal.identityUndeclared(settlementID)
                }
                identityJSON = try Self.canonicalJSON([
                    "kind": "consumer",
                    "model": SettlementIdentityBinding.digest(requiredConsumerIdentity.model),
                    "tokenizer": SettlementIdentityBinding.digest(requiredConsumerIdentity.tokenizer),
                ])
            } else {
                identityJSON = "{}"
            }
            let rootsJSON = try Self.canonicalJSON(requestedRoots)

            if let existing = try settlementReuseContract(settlementID: settlementID) {
                let same = existing.contractID == contractID
                    && existing.demandClass == demandClass
                    && existing.contractVersion == contractVersion
                    && existing.query == query
                    && existing.rootIDs == requestedRoots
                    && existing.canonicalDigest == canonical.digest
                    // Omitting an option preserves an existing declaration's
                    // identity constraint; only an explicit replacement is compared.
                    && (requiredConsumerIdentity == nil
                        || existing.requiredIdentityJSON == identityJSON)
                    && existing.extractField == extractField
                guard same else {
                    throw SettlementConsumption.Refusal.contractMismatch(
                        field: "declaration", expected: existing.contractID,
                        actual: contractID)
                }
                return existing
            }

            let stamp = Self.stamp(declaredAt)
            try execBinding("""
            INSERT INTO settlement_reuse_contracts(
                settlement_id, contract_id, demand_class, contract_version,
                query, root_ids_json, canonical_text, canonical_digest,
                required_identity_json, extract_field, declared_at)
            VALUES(?,?,?,?,?,?,?,?,?,?,?);
            """) { stmt in
                try bind(stmt, 1, settlementID)
                try bind(stmt, 2, contractID)
                try bind(stmt, 3, demandClass)
                try bind(stmt, 4, contractVersion)
                try bind(stmt, 5, query)
                try bind(stmt, 6, rootsJSON)
                try bind(stmt, 7, canonical.canonical)
                try bind(stmt, 8, canonical.digest)
                try bind(stmt, 9, identityJSON)
                try bind(stmt, 10, extractField)
                try bind(stmt, 11, stamp)
            }
            return SettlementReuseDeclaration(
                settlementID: settlementID, contractID: contractID,
                demandClass: demandClass, contractVersion: contractVersion,
                query: query, rootIDs: requestedRoots,
                canonicalText: canonical.canonical,
                canonicalDigest: canonical.digest,
                requiredIdentityJSON: identityJSON,
                extractField: extractField, declaredAt: stamp)
        }
    }

    public func settlementReuseContract(
        settlementID: String
    ) throws -> SettlementReuseDeclaration? {
        let stmt = try prepare("""
        SELECT settlement_id, contract_id, demand_class, contract_version, query,
               root_ids_json, canonical_text, canonical_digest,
               required_identity_json, extract_field, declared_at
        FROM settlement_reuse_contracts WHERE settlement_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        func text(_ i: Int32) -> String {
            sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
        }
        let roots = try JSONDecoder().decode([String].self, from: Data(text(5).utf8))
        guard roots == Array(Set(roots)).sorted() else {
            throw DatabaseError.sql(
                "settlementReuseContract: root_ids_json is not a canonical sorted unique array")
        }
        return SettlementReuseDeclaration(
            settlementID: text(0), contractID: text(1), demandClass: text(2),
            contractVersion: text(3), query: text(4), rootIDs: roots,
            canonicalText: text(6), canonicalDigest: text(7),
            requiredIdentityJSON: text(8), extractField: text(9),
            declaredAt: text(10))
    }

    public struct SettlementConsumptionRow: Equatable, Sendable {
        public let consumptionID: String
        public let sourceSettlementID: String
        public let consumerStateID: String
        public let consumerSettlementID: String
        public let demandID: String
        public let contractID: String
        public let demandClass: String
        public let contractVersion: String
        public let canonicalDigest: String
        public let basisJSON: Data
        public let modelCalls: Int
        public let createdAt: String
    }

    public func settlementConsumption(
        sourceSettlementID: String, consumerStateID: String, demandID: String
    ) throws -> SettlementConsumptionRow? {
        let stmt = try prepare("""
        SELECT consumption_id, source_settlement_id, consumer_state_id,
               consumer_settlement_id, demand_id, contract_id, demand_class,
               contract_version, canonical_digest, basis_json, model_calls, created_at
        FROM settlement_consumptions
        WHERE source_settlement_id=? AND consumer_state_id=? AND demand_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sourceSettlementID)
        try bind(stmt, 2, consumerStateID)
        try bind(stmt, 3, demandID)
        guard try stepRowOrDone(stmt) else { return nil }
        return Self.consumptionRow(stmt)
    }

    public func settlementConsumptions(
        consumerStateID: String
    ) throws -> [SettlementConsumptionRow] {
        let stmt = try prepare("""
        SELECT consumption_id, source_settlement_id, consumer_state_id,
               consumer_settlement_id, demand_id, contract_id, demand_class,
               contract_version, canonical_digest, basis_json, model_calls, created_at
        FROM settlement_consumptions WHERE consumer_state_id=?
        ORDER BY created_at, consumption_id;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, consumerStateID)
        var out: [SettlementConsumptionRow] = []
        while try stepRowOrDone(stmt) {
            out.append(Self.consumptionRow(stmt))
        }
        return out
    }

    private static func consumptionRow(
        _ stmt: OpaquePointer
    ) -> SettlementConsumptionRow {
        func text(_ i: Int32) -> String {
            sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
        }
        let bytes = Int(sqlite3_column_bytes(stmt, 9))
        let basis = sqlite3_column_blob(stmt, 9).map {
            Data(bytes: $0, count: bytes)
        } ?? Data()
        return SettlementConsumptionRow(
            consumptionID: text(0), sourceSettlementID: text(1),
            consumerStateID: text(2), consumerSettlementID: text(3),
            demandID: text(4), contractID: text(5), demandClass: text(6),
            contractVersion: text(7), canonicalDigest: text(8),
            basisJSON: basis, modelCalls: Int(sqlite3_column_int64(stmt, 10)),
            createdAt: text(11))
    }

    static func canonicalJSON(_ object: Any) throws -> String {
        let data = try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Chat session ↔ ES link

    /// Caller owns the transaction when this helper is part of a larger write.
    private func insertChatSessionLink(
        sessionID: String, stateID: String, modelIdentity: String
    ) throws {
        try execBinding("""
        INSERT INTO chat_execution_links(session_id, current_state_id, model_identity, updated_at)
        VALUES(?,?,?,?)
        ON CONFLICT(session_id) DO UPDATE SET
            current_state_id=excluded.current_state_id,
            model_identity=excluded.model_identity,
            updated_at=excluded.updated_at;
        """) { stmt in
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, stateID)
            try bind(stmt, 3, modelIdentity)
            try bind(stmt, 4, Self.stamp(Date()))
        }
    }

    public func currentChatStateID(sessionID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT current_state_id FROM chat_execution_links WHERE session_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0)
        else { return nil }
        return String(cString: c)
    }

    /// The engine an execution state was begun under, or nil when no such state
    /// exists. A settle submitted later can only match it: replacing the engine
    /// mid-execution is a new state, not an identity swap on the same one.
    public func executionStateModelIdentity(_ stateID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT model_identity FROM execution_states WHERE state_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0)
        else { return nil }
        return String(cString: c)
    }

    /// Tokenizer identity fixed when an MCP execution state is first begun.
    /// Nil means legacy or non-MCP state; MCP settle/resume must fail closed.
    public func executionStateTokenizerIdentity(_ stateID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT tokenizer_identity FROM execution_states WHERE state_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0)
        else { return nil }
        return String(cString: c)
    }

    /// Register a server-generated client capability digest. The bearer token
    /// itself is never written to the database.
    public func registerMCPClientIdentity(_ clientIdentityID: String, createdAt: Date = Date()) throws {
        guard clientIdentityID.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
            throw DatabaseError.sql("client_identity_id must be a SHA-256 digest")
        }
        try execBinding("""
        INSERT OR IGNORE INTO mcp_client_identities(client_identity_id, created_at, revoked_at)
        VALUES(?,?,NULL);
        """) { stmt in
            try bind(stmt, 1, clientIdentityID)
            try bind(stmt, 2, Self.stamp(createdAt))
        }
    }

    public func isActiveMCPClientIdentity(_ clientIdentityID: String) throws -> Bool {
        let stmt = try prepare("""
        SELECT 1 FROM mcp_client_identities
        WHERE client_identity_id=? AND revoked_at IS NULL LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, clientIdentityID)
        return try stepRowOrDone(stmt)
    }

    public func revokeMCPClientIdentity(_ clientIdentityID: String, at: Date = Date()) throws -> Bool {
        let changed = try execBinding("""
        UPDATE mcp_client_identities SET revoked_at=?
        WHERE client_identity_id=? AND revoked_at IS NULL;
        """) { stmt in
            try bind(stmt, 1, Self.stamp(at))
            try bind(stmt, 2, clientIdentityID)
        }
        return changed == 1
    }

    /// Generic API/MCP Client credential registry. Keep the historical table
    /// name so v47/v48 rows and their revocation history remain authoritative.
    public func registerClientIdentity(_ clientID: String, createdAt: Date = Date()) throws {
        try registerMCPClientIdentity(clientID, createdAt: createdAt)
    }

    public func isActiveClientIdentity(_ clientID: String) throws -> Bool {
        try isActiveMCPClientIdentity(clientID)
    }

    @discardableResult
    public func revokeClientIdentity(_ clientID: String, at: Date = Date()) throws -> Bool {
        try revokeMCPClientIdentity(clientID, at: at)
    }

    public func executionStateClientIdentityID(_ stateID: String) throws -> String? {
        let stmt = try prepare("SELECT client_identity_id FROM execution_states WHERE state_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    public struct ClientExecutionState: Equatable, Sendable {
        public let stateID: String
        public let parentStateID: String?
        public let modelIdentity: String?
        public let position: Int
        public let lifecycle: String
        public let createdAt: String
        public let settlementID: String?
    }

    public func executionStates(
        clientIdentityID: String, limit: Int = 100,
        includeDiscarded: Bool = false
    ) throws -> [ClientExecutionState] {
        let stmt = try prepare("""
        SELECT e.state_id, e.parent_id, e.model_identity, e.position, e.lifecycle, e.created_at,
               (SELECT s.settlement_id FROM settlements s WHERE s.state_id=e.state_id
                ORDER BY s.settled_at DESC, s.settlement_id DESC LIMIT 1)
        FROM execution_states e
        WHERE e.client_identity_id=? AND (? OR e.lifecycle<>'discarded')
        ORDER BY e.created_at DESC, e.state_id DESC LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, clientIdentityID)
        try bind(stmt, 2, Int64(includeDiscarded ? 1 : 0))
        try bind(stmt, 3, Int64(max(1, min(limit, 500))))
        func text(_ i: Int32) -> String? {
            sqlite3_column_text(stmt, i).map { String(cString: $0) }
        }
        var rows: [ClientExecutionState] = []
        while try stepRowOrDone(stmt) {
            rows.append(ClientExecutionState(
                stateID: text(0) ?? "", parentStateID: text(1), modelIdentity: text(2),
                position: Int(sqlite3_column_int64(stmt, 3)), lifecycle: text(4) ?? "",
                createdAt: text(5) ?? "", settlementID: text(6)))
        }
        return rows
    }

    /// All recorded Agent session ids owned by a single MCP client. MCP
    /// namespacing is applied at the protocol boundary; SQL only selects the
    /// owner's prefix and never accepts a caller-selected foreign session.
    public func chatSessionIDs(clientIdentityID: String) throws -> [String] {
        let isOwner = clientIdentityID == Self.ownerNamespace
        let stmt = try prepare(isOwner ? """
        SELECT DISTINCT session_id FROM chat_messages
        WHERE session_id NOT LIKE 'mcp-%'
        ORDER BY session_id COLLATE BINARY;
        """ : """
        SELECT DISTINCT session_id FROM chat_messages
        WHERE session_id LIKE ? ESCAPE '\\'
        ORDER BY session_id COLLATE BINARY;
        """)
        defer { sqlite3_finalize(stmt) }
        if !isOwner { try bind(stmt, 1, "mcp-\(clientIdentityID)-%") }
        var values: [String] = []
        while try stepRowOrDone(stmt) {
            if let c = sqlite3_column_text(stmt, 0) {
                values.append(String(cString: c))
            }
        }
        return values
    }

    /// Whether a settlement identifier resolves to any persisted settlement source.
    /// Kept separate from settlementClientIdentityID because a real legacy row
    /// may have a NULL identity, while a missing row also yields nil identity.
    public func settlementRecordExists(_ settlementID: String) throws -> Bool {
        let stmt = try prepare("""
        SELECT EXISTS (
            SELECT 1 FROM settlements WHERE settlement_id=?
            UNION ALL
            SELECT 1 FROM information_demands WHERE retrieval_settlement_id=?
            UNION ALL
            SELECT 1 FROM information_advancements WHERE settlement_id=?
        );
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        try bind(stmt, 2, settlementID)
        try bind(stmt, 3, settlementID)
        guard try stepRowOrDone(stmt) else {
            throw DatabaseError.sql("settlementRecordExists: EXISTS returned no row")
        }
        return sqlite3_column_int(stmt, 0) != 0
    }

    public func settlementClientIdentityID(_ settlementID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT COALESCE(
            (SELECT e.client_identity_id
             FROM settlements s JOIN execution_states e ON e.state_id=s.state_id
             WHERE s.settlement_id=?),
            (SELECT d.client_identity_id
             FROM information_demands d
             WHERE d.retrieval_settlement_id=? LIMIT 1),
            (SELECT d.client_identity_id
             FROM information_advancements a
             JOIN information_demands d ON d.demand_id=a.demand_id
             WHERE a.settlement_id=? LIMIT 1));
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        try bind(stmt, 2, settlementID)
        try bind(stmt, 3, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// Stable logical Agent continuity recorded when an external MCP ES begins.
    public func executionStateContinuityID(_ stateID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT continuity_id FROM execution_states WHERE state_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// Bind an unbound execution state exactly once. A different continuity
    /// can never take ownership of an already-bound ES.
    public func bindExecutionStateContinuityID(
        _ continuityID: String, to stateID: String
    ) throws {
        guard !continuityID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DatabaseError.sql("continuity_id must be non-empty")
        }
        if let existing = try executionStateContinuityID(stateID) {
            guard existing == continuityID else {
                throw DatabaseError.sql(
                    "execution \(stateID) belongs to continuity \(existing), not \(continuityID)")
            }
            return
        }
        let changed = try execBinding("""
        UPDATE execution_states SET continuity_id=?
        WHERE state_id=? AND continuity_id IS NULL;
        """) { stmt in
            try bind(stmt, 1, continuityID)
            try bind(stmt, 2, stateID)
        }
        if changed == 0 {
            guard try executionStateContinuityID(stateID) == continuityID else {
                throw DatabaseError.sql(
                    "execution \(stateID) could not be bound to continuity \(continuityID)")
            }
        }
    }

    /// The parent edge a state was begun with, or nil for a root state / an
    /// unknown state. Read back so a settle cannot silently drop the edge.
    public func executionStateParentID(_ stateID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT parent_id FROM execution_states WHERE state_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    public func executionStatePosition(_ stateID: String) throws -> Int? {
        let stmt = try prepare("""
        SELECT position FROM execution_states WHERE state_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        guard try stepRowOrDone(stmt) else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Read the persisted lifecycle of one execution state. Managed continuation
    /// checks this both before generation and again under the P2 write transaction.
    public func executionStateLifecycle(_ stateID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT lifecycle FROM execution_states WHERE state_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// Retire an execution that never settled. A settled state is immutable
    /// history and is refused; a saved/restored state is a managed
    /// continuation, not a failed begin. Returns false when nothing was
    /// eligible (never begun, already discarded, or not active).
    @discardableResult
    public func discardExecutionState(_ stateID: String) throws -> Bool {
        var updated = false
        try transaction {
            guard try executionStateLifecycle(stateID) == "active",
                  try latestSettlementID(forStateID: stateID) == nil else { return }
            let changed = try execBinding("""
            UPDATE execution_states SET lifecycle='discarded'
            WHERE state_id=? AND lifecycle='active';
            """) { stmt in
                try bind(stmt, 1, stateID)
            }
            updated = changed == 1
        }
        return updated
    }

    /// Register or refresh an external root. Idempotent upsert keyed on root_id.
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

    // MARK: - G2 dual-source dependency + local invalidation behavior
    //
    // The IS layer must do more than pass integrity_check: it has to carry TWO
    // information sources (external work files + agent sessions), link settled
    // information objects to their sources and to each other, and support LOCAL
    // dynamic invalidation — when a source changes, only the affected dependency
    // closure is invalidated and unrelated valid results are preserved. Nothing
    // here copies external file bytes; the DB stores digests and references only.

    /// Append one location event. Store location history as path snapshots,
    /// not a foreign key to external_files: deleting or rebuilding the inventory
    /// must never erase the identity's observed locations.
    private func appendExternalSourceLocationEventInTransaction(
        dependencyID: String, rootID: String, relativePath: String,
        contentDigest: String?, action: String, reason: String
    ) throws {
        guard action == "attach" || action == "detach" else {
            throw DatabaseError.sql("external source location action is invalid")
        }
        try execBinding("""
        INSERT INTO external_source_location_events(
            dependency_id, root_id, relative_path, content_digest,
            action, reason, recorded_at)
        VALUES(?,?,?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, dependencyID)
            try bind(stmt, 2, rootID)
            try bind(stmt, 3, relativePath)
            try bind(stmt, 4, contentDigest)
            try bind(stmt, 5, action)
            try bind(stmt, 6, reason)
            try bind(stmt, 7, Self.stamp(Date()))
        }
    }

    private func latestExternalSourceLocationForFile(
        rootID: String, relativePath: String
    ) throws -> (dependencyID: String, contentDigest: String?, action: String)? {
        let stmt = try prepare("""
        SELECT dependency_id, content_digest, action
          FROM external_source_location_events
         WHERE root_id=? AND relative_path=?
         ORDER BY event_id DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        try bind(stmt, 2, relativePath)
        guard try stepRowOrDone(stmt) else { return nil }
        return (
            sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            sqlite3_column_text(stmt, 1).map { String(cString: $0) },
            sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "")
    }

    private func latestExternalSourceLocationForDependency(
        dependencyID: String
    ) throws -> (rootID: String, relativePath: String, contentDigest: String?, action: String)? {
        let stmt = try prepare("""
        SELECT root_id, relative_path, content_digest, action
          FROM external_source_location_events
         WHERE dependency_id=? ORDER BY event_id DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, dependencyID)
        guard try stepRowOrDone(stmt) else { return nil }
        return (
            sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
            sqlite3_column_text(stmt, 2).map { String(cString: $0) },
            sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "")
    }

    func ensureExternalSourceDependencyInTransaction(
        rootID: String, relativePath: String
    ) throws -> String {
        let fileStmt = try prepare("""
        SELECT COALESCE(status,'present'), content_digest
          FROM external_files WHERE root_id=? AND relative_path=?;
        """)
        defer { sqlite3_finalize(fileStmt) }
        try bind(fileStmt, 1, rootID)
        try bind(fileStmt, 2, relativePath)
        guard try stepRowOrDone(fileStmt) else {
            throw DatabaseError.sql("external source is not indexed")
        }
        let status = sqlite3_column_text(fileStmt, 0).map { String(cString: $0) } ?? "present"
        let digest = sqlite3_column_text(fileStmt, 1).map { String(cString: $0) }
        if let current = try latestExternalSourceLocationForFile(
            rootID: rootID, relativePath: relativePath), current.action == "attach" {
            return current.dependencyID
        }
        guard status != "missing" else {
            throw DatabaseError.sql("cannot assign a new source identity to an unobserved missing path")
        }
        let dependencyID = UUID().uuidString.lowercased()
        try execBinding("""
        INSERT INTO external_source_dependencies(dependency_id, created_at)
        VALUES(?,?);
        """) { stmt in
            try bind(stmt, 1, dependencyID)
            try bind(stmt, 2, Self.stamp(Date()))
        }
        try appendExternalSourceLocationEventInTransaction(
            dependencyID: dependencyID, rootID: rootID, relativePath: relativePath,
            contentDigest: digest, action: "attach", reason: "first-observation")
        return dependencyID
    }

    /// Stable source identity assigned at first observation. It is not derived
    /// from path, inode, timestamp or content. A copied file gets a new ID.
    public func externalSourceDependencyID(
        rootID: String, relativePath: String
    ) throws -> String {
        try transactionResult {
            try ensureExternalSourceDependencyInTransaction(
                rootID: rootID, relativePath: relativePath)
        }
    }

    /// Record an agent-declared move of one stable source identity to an
    /// already indexed destination. A location change is not a content revision:
    /// do not compare whole-file digests here and do not invalidate any binding.
    /// The previous digest is carried into the new location event as the last
    /// observed value. The next successful source consumption re-reads the file,
    /// appends a file revision if its bytes differ, and compares only the items
    /// actually pinned by each settlement before invalidating anything.
    public func moveExternalSourceDependency(
        dependencyID: String, toRootID: String, toRelativePath: String,
        reason: String
    ) throws {
        let detail = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dependencyID.isEmpty, !detail.isEmpty else {
            throw DatabaseError.sql("moveExternalSourceDependency requires identity and reason")
        }
        try transaction {
            guard let current = try latestExternalSourceLocationForDependency(
                dependencyID: dependencyID), current.action == "attach" else {
                throw DatabaseError.sql("source dependency has no current location")
            }
            guard try externalFileID(
                rootID: toRootID, relativePath: toRelativePath) != nil else {
                throw DatabaseError.sql("source move destination is not indexed")
            }
            let destinationStatus = try externalFileStatus(
                rootID: toRootID, relativePath: toRelativePath)
            guard destinationStatus != nil, destinationStatus != "missing" else {
                throw DatabaseError.sql("source move destination is unavailable")
            }
            if current.rootID == toRootID && current.relativePath == toRelativePath { return }
            let occupied = try latestExternalSourceLocationForFile(
                rootID: toRootID, relativePath: toRelativePath)
            if let occupied, occupied.action == "attach",
               occupied.dependencyID != dependencyID {
                // A freshly indexed destination receives a provisional stable ID.
                // An explicit agent-confirmed move may retire that provisional
                // location only while it has never been pinned by a settlement.
                // Its own observed digest, not the moved source's digest, is kept
                // on the detached provisional identity.
                let usage = try prepare("""
                SELECT
                    (SELECT COUNT(*) FROM settlement_bindings
                      WHERE source_dependency_id=?) +
                    (SELECT COUNT(*) FROM settlement_source_item_bindings
                      WHERE dependency_id=?);
                """)
                defer { sqlite3_finalize(usage) }
                try bind(usage, 1, occupied.dependencyID)
                try bind(usage, 2, occupied.dependencyID)
                guard try stepRowOrDone(usage),
                      sqlite3_column_int64(usage, 0) == 0 else {
                    throw DatabaseError.sql(
                        "source move destination identity is already pinned by a settlement")
                }
                try appendExternalSourceLocationEventInTransaction(
                    dependencyID: occupied.dependencyID,
                    rootID: toRootID, relativePath: toRelativePath,
                    contentDigest: occupied.contentDigest, action: "detach",
                    reason: "superseded-by-explicit-move:\(dependencyID)")
            }
            // Preserve the last observed digest on the new attach event. If the
            // destination's bytes differ, the next actual read will observe that
            // difference through recordExternalSourceContentObservationInTransaction.
            // A digest mismatch here alone is not proof that a pinned item changed.
            try appendExternalSourceLocationEventInTransaction(
                dependencyID: dependencyID, rootID: current.rootID,
                relativePath: current.relativePath, contentDigest: current.contentDigest,
                action: "detach", reason: detail)
            try appendExternalSourceLocationEventInTransaction(
                dependencyID: dependencyID, rootID: toRootID,
                relativePath: toRelativePath, contentDigest: current.contentDigest,
                action: "attach", reason: detail)
        }
    }

    private func externalFileStatus(rootID: String, relativePath: String) throws -> String? {
        let stmt = try prepare("""
        SELECT COALESCE(status,'present') FROM external_files
         WHERE root_id=? AND relative_path=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        try bind(stmt, 2, relativePath)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "present"
    }

    public struct ExternalSourceLocationEvent: Equatable, Sendable {
        public let dependencyID: String
        public let rootID: String
        public let relativePath: String
        public let action: String
        public let reason: String
        public let recordedAt: String
    }

    public func externalSourceLocationHistory(
        dependencyID: String
    ) throws -> [ExternalSourceLocationEvent] {
        let stmt = try prepare("""
        SELECT dependency_id, root_id, relative_path, action, reason, recorded_at
          FROM external_source_location_events
         WHERE dependency_id=? ORDER BY event_id;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, dependencyID)
        var rows: [ExternalSourceLocationEvent] = []
        while try stepRowOrDone(stmt) {
            func text(_ index: Int32) -> String {
                sqlite3_column_text(stmt, index).map { String(cString: $0) } ?? ""
            }
            rows.append(ExternalSourceLocationEvent(
                dependencyID: text(0), rootID: text(1), relativePath: text(2),
                action: text(3), reason: text(4), recordedAt: text(5)))
        }
        return rows
    }

    public struct SourceItemBindingRow: Equatable, Sendable {
        public let settlementID: String
        public let dependencyID: String
        public let sourceItemID: String
        public let itemContentAddress: String
        public let itemDigest: String
        public let itemKeyword: String
        public let itemLocator: String
        public let revision: Int
    }

    public func settlementSourceItemBindings(
        settlementID: String
    ) throws -> [SourceItemBindingRow] {
        let stmt = try prepare("""
        SELECT settlement_id, dependency_id, source_item_id, item_content_address,
               item_digest, item_keyword, item_locator, revision
          FROM settlement_source_item_bindings
         WHERE settlement_id=? ORDER BY binding_id;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        var rows: [SourceItemBindingRow] = []
        while try stepRowOrDone(stmt) {
            func text(_ index: Int32) -> String {
                sqlite3_column_text(stmt, index).map { String(cString: $0) } ?? ""
            }
            rows.append(SourceItemBindingRow(
                settlementID: text(0), dependencyID: text(1), sourceItemID: text(2),
                itemContentAddress: text(3), itemDigest: text(4), itemKeyword: text(5),
                itemLocator: text(6), revision: Int(sqlite3_column_int64(stmt, 7))))
        }
        return rows
    }

    /// Resolve an indexed external file row id by root + relative path (nil if absent).
    private func externalFileID(rootID: String, relativePath: String) throws -> Int64? {
        let stmt = try prepare("SELECT file_id FROM external_files WHERE root_id=? AND relative_path=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        try bind(stmt, 2, relativePath)
        if try stepRowOrDone(stmt) { return sqlite3_column_int64(stmt, 0) }
        return nil
    }

    /// Read the stored content digest for an indexed external file (nil if absent).
    public func externalFileDigest(rootID: String, relativePath: String) throws -> String? {
        let stmt = try prepare("SELECT content_digest FROM external_files WHERE root_id=? AND relative_path=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        try bind(stmt, 2, relativePath)
        if try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0) {
            return String(cString: c)
        }
        return nil
    }

    /// Re-index an external file, reporting whether its content digest CHANGED.
    /// Callers invalidate only on a real change, which is what keeps updates local
    /// (proportional) rather than a full re-scan rebuild. Re-scanning an unchanged
    /// file returns false and touches no validity state (idempotent).
    @discardableResult
    public func reindexExternalFile(rootID: String, category: String = "work",
                                    relativePath: String, kind: String?, size: Int64?,
                                    modifiedAt: String?, contentDigest: String?,
                                    status: String = "present") throws -> Bool {
        let previous = try externalFileDigest(rootID: rootID, relativePath: relativePath)
        try indexExternalFile(rootID: rootID, category: category, relativePath: relativePath,
                              kind: kind, size: size, modifiedAt: modifiedAt,
                              contentDigest: contentDigest, status: status)
        return previous != contentDigest
    }

    /// Link a settlement to the external work file its IS value was derived from,
    /// resolving the source_file_id from the index. The DB still stores only the
    /// reference + digest, never the file bytes.
    public func linkSettlementToExternalFile(settlementID: String, binding: String,
                                             rootID: String, relativePath: String) throws {
        guard let fileID = try externalFileID(rootID: rootID, relativePath: relativePath) else {
            throw DatabaseError.sql("linkSettlementToExternalFile: source file not indexed: \(relativePath)")
        }
        try transaction {
            let sourceDependencyID = try ensureExternalSourceDependencyInTransaction(
                rootID: rootID, relativePath: relativePath)
            try execBinding("""
            INSERT INTO settlement_bindings(
                settlement_id, name, value_digest, source_root_id, source_file_id,
                source_dependency_id)
            VALUES(?,?,'source',?,?,?);
            """) { stmt in
                try bind(stmt, 1, settlementID)
                try bind(stmt, 2, binding)
                try bind(stmt, 3, rootID)
                try bind(stmt, 4, fileID)
                try bind(stmt, 5, sourceDependencyID)
            }
            if let address = try fileContentObject(rootID: rootID, relativePath: relativePath) {
                _ = try recordExternalSourceContentObservationInTransaction(
                    dependencyID: sourceDependencyID, rootID: rootID,
                    relativePath: relativePath, contentAddress: address,
                    sourceDigest: try externalFileDigest(
                        rootID: rootID, relativePath: relativePath) ?? address,
                    reason: "source-binding:\(binding)")
            }
        }
    }

    /// Record that `fromSettlement` depends on `toSettlement`. Invalidating a
    /// depended-on settlement cascades to its (transitive) dependents.
    ///
    /// Low-level entry: it performs no lifecycle check, so prefer the two
    /// internal writers (`insertInformationAdvancementRows` for
    /// information-demand, `recordSettlementConsumption` for
    /// settlement-consumption) on the paths they own. Repeating the same
    /// (from, to, kind) is a no-op, which keeps in-degree equal to the number of
    /// distinct dependencies.
    public func addDependency(
        fromSettlement: String, toSettlement: String, kind: String = "depends",
        scope: SettlementDependency.Scope = .sharedBase
    ) throws {
        try transaction {
            let consumerBranch = try settlementExecutionStateBranchID(fromSettlement)
            if scope == .branchLocal {
                let producerBranch = try settlementExecutionStateBranchID(toSettlement)
                guard let consumerBranch, let producerBranch,
                      consumerBranch == producerBranch else {
                    throw DatabaseError.sql(
                        "branch-local dependency requires producer and consumer in the same ES branch")
                }
            }
            let existingScope: (scope: String, branch: String?)? = try {
                let stmt = try prepare("""
                SELECT dependency_scope, branch_id FROM dependency_edges
                WHERE from_settlement=? AND to_settlement=? AND kind=? LIMIT 1;
                """)
                defer { sqlite3_finalize(stmt) }
                try bind(stmt, 1, fromSettlement)
                try bind(stmt, 2, toSettlement)
                try bind(stmt, 3, kind)
                guard try stepRowOrDone(stmt) else { return nil }
                let storedScope = sqlite3_column_text(stmt, 0)
                    .map { String(cString: $0) } ?? "shared_base"
                let storedBranch = sqlite3_column_text(stmt, 1)
                    .map { String(cString: $0) }
                return (storedScope, storedBranch)
            }()
            if let existingScope {
                let requestedBranch = scope == .branchLocal ? consumerBranch : nil
                guard existingScope.scope == scope.rawValue,
                      existingScope.branch == requestedBranch else {
                    throw DatabaseError.sql("dependency edge already exists with a different scope")
                }
            } else {
                try execBinding("""
                INSERT INTO dependency_edges(
                    from_settlement, to_settlement, kind, dependency_scope, branch_id)
                VALUES(?,?,?,?,?);
                """) { stmt in
                    try bind(stmt, 1, fromSettlement)
                    try bind(stmt, 2, toSettlement)
                    try bind(stmt, 3, kind)
                    try bind(stmt, 4, scope.rawValue)
                    try bind(stmt, 5, scope == .branchLocal ? consumerBranch : nil)
                }
            }
            if let address = try settlementPayloadObject(toSettlement) {
                _ = try appendDependencyInTransaction(
                    dependencyID: "settlement:\(fromSettlement) -> settlement:\(toSettlement)",
                    contentAddress: address,
                    reason: kind)
            }
        }
    }

    /// Content address of a settlement's payload, when the settlement is carried.
    private func settlementPayloadObject(_ settlementID: String) throws -> String? {
        let stmt = try prepare("SELECT payload_object_id FROM settlements WHERE settlement_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        return String(cString: c)
    }

    /// Validate an upstream settlement under the caller's write transaction and
    /// return its content-addressed payload object. This closes the admission /
    /// child-commit race: invalidation cannot slip between this check and edge
    /// insertion, and a later invalidation follows the persisted edge.
    ///
    /// Default fail-closed entry: refuses on any unmet precondition.
    private func validatedSettlementDependencyObjectID(_ settlementID: String) throws -> String {
        var notices: [SettlementRiskNotice] = []
        return try validatedSettlementDependencyObjectID(
            settlementID, acceptInvalidated: false, notices: &notices)
    }

    /// Risk-aware variant. The integrity of the settlement's
    /// OWN sealed object — admission row present and not MIGRATED_LEGACY, payload
    /// digest matching, payload object present — is ALWAYS fail-closed; an explicit
    /// acceptance never bypasses it. When `acceptInvalidated` is true the freshness
    /// gates (own validity, and upstream closure members that are invalid OR
    /// missing) become risk notices appended to `notices` instead of refusals, so
    /// a deliberate, risk-acknowledged write may proceed against a preserved but
    /// stale result. Default false preserves the original fail-closed behavior.
    /// The one gate core shared by the IS read side (ISAdmission.admit) and the
    /// consumption write side (validatedSettlementDependencyObjectID): one
    /// evaluation, one order — admission row (present, not MIGRATED_LEGACY),
    /// sealed payload digest, own validity, then the full upstream closure.
    /// Integrity findings stop immediately with the row nil and the refusal
    /// returned; no acceptance bypasses them. A freshness finding either appends
    /// its risk notice (acceptInvalidated) or stops evaluation and returns as
    /// `refusal` for the caller's own refusal vocabulary. Storage I/O failures
    /// still throw.
    func settlementFreshnessGate(
        settlementID: String,
        acceptInvalidated: Bool,
        notices: inout [SettlementRiskNotice]
    ) throws -> (row: SettlementAdmissionRow?, refusal: SettlementFreshnessFinding?) {
        guard let row = try settlementAdmissionRow(settlementID: settlementID),
            row.validationStatus != "MIGRATED_LEGACY"
        else {
            return (nil, SettlementFreshnessFinding(
                kind: .unknownSettlement, settlementID: settlementID))
        }
        guard SettlementAuthority.payloadDigestMatches(
            row.payload, recordedDigest: row.recordedPayloadDigest)
        else {
            return (row, SettlementFreshnessFinding(
                kind: .payloadDigestMismatch, settlementID: settlementID))
        }
        if row.validity != "valid" {
            guard acceptInvalidated else {
                return (row, SettlementFreshnessFinding(
                    kind: .invalidated, settlementID: settlementID,
                    detail: try settlementInvalidationCause(settlementID) ?? ""))
            }
            notices.append(SettlementRiskNotice(
                code: SettlementRiskNotice.invalidated, settlementID: settlementID,
                detail: try settlementInvalidationCause(settlementID) ?? ""))
        }
        for upstream in try upstreamDependencyClosure(ofSettlement: settlementID) {
            guard let validity = try settlementValidityIfPresent(upstream) else {
                guard acceptInvalidated else {
                    return (row, SettlementFreshnessFinding(
                        kind: .upstreamMissing, settlementID: upstream))
                }
                notices.append(SettlementRiskNotice(
                    code: SettlementRiskNotice.upstreamMissing, settlementID: upstream))
                continue
            }
            if validity != "valid" {
                guard acceptInvalidated else {
                    return (row, SettlementFreshnessFinding(
                        kind: .upstreamInvalidated, settlementID: upstream,
                        detail: try settlementInvalidationCause(upstream) ?? ""))
                }
                notices.append(SettlementRiskNotice(
                    code: SettlementRiskNotice.upstreamInvalidated, settlementID: upstream,
                    detail: try settlementInvalidationCause(upstream) ?? ""))
            }
        }
        return (row, nil)
    }

    private func validatedSettlementDependencyObjectID(
        _ settlementID: String,
        acceptInvalidated: Bool,
        notices: inout [SettlementRiskNotice]
    ) throws -> String {
        let (_, refusal) = try settlementFreshnessGate(
            settlementID: settlementID, acceptInvalidated: acceptInvalidated,
            notices: &notices)
        if let refusal {
            switch refusal.kind {
            case .unknownSettlement:
                throw DatabaseError.sql("settlement dependency is unavailable: \(settlementID)")
            case .payloadDigestMismatch:
                throw DatabaseError.sql("settlement dependency payload digest mismatch: \(settlementID)")
            case .invalidated:
                throw DatabaseError.sql("settlement dependency is invalid: \(settlementID)")
            case .upstreamMissing:
                throw DatabaseError.sql(
                    "settlement dependency closure contains missing member: \(refusal.settlementID)")
            case .upstreamInvalidated:
                throw DatabaseError.sql(
                    "settlement dependency closure contains invalid member: \(refusal.settlementID)")
            }
        }
        guard let objectID = try settlementPayloadObject(settlementID),
              !objectID.isEmpty, try objectRow(objectID) != nil else {
            throw DatabaseError.sql("settlement dependency payload object is missing: \(settlementID)")
        }
        return objectID
    }

    /// Content address of a settled file, when its bytes are carried.
    private func fileContentObject(rootID: String, relativePath: String) throws -> String? {
        let stmt = try prepare("""
        SELECT object_id FROM file_contents WHERE root_id=? AND relative_path=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        try bind(stmt, 2, relativePath)
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        return String(cString: c)
    }

    /// A citable conclusion may only ride along while its provenance still
    /// stands for the bytes this evaluation observes. When an upstream
    /// retrieval is pinned to a source item whose content address no longer
    /// matches the indexed digest, this demand's own commit is about to
    /// invalidate that chain: collecting the summary here would both serve a
    /// stale line and cite a settlement this very resolve invalidates.
    ///
    /// This per-settlement form is the semantic reference; resolve consults
    /// the batch form `provenanceMismatchAffectedSet()` once per stream, and
    /// the contract anchor asserts the two agree member-for-member.
    func summaryProvenanceMatchesCurrentSources(settlementID: String) throws -> Bool {
        let upstreams = try upstreamDependencyClosure(ofSettlement: settlementID)
        let ids = [settlementID] + upstreams
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        let stmt = try prepare("""
        SELECT 1
          FROM settlement_source_item_bindings sb
          JOIN external_source_location_events l
            ON l.dependency_id = sb.dependency_id
          JOIN (
              SELECT dependency_id, MAX(event_id) AS event_id
                FROM external_source_location_events
               GROUP BY dependency_id
          ) latest ON latest.event_id = l.event_id
          JOIN file_contents fc
            ON fc.root_id = l.root_id AND fc.relative_path = l.relative_path
         WHERE l.action = 'attach'
           AND sb.settlement_id IN (\(placeholders))
           AND fc.content_sha256 <> sb.item_content_address
         LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        for (index, id) in ids.enumerated() {
            try bind(stmt, Int32(index + 1), id)
        }
        return try stepRowOrDone(stmt) == false
    }

    /// Batch form of `summaryProvenanceMatchesCurrentSources`: every settlement
    /// whose own provenance — or any upstream dependency's — is pinned to a
    /// source item whose content address no longer matches the indexed digest.
    /// One latest-event aggregation and one reverse closure for the whole
    /// stream, instead of one closure + aggregation per summary.
    ///
    /// Membership is exactly `!summaryProvenanceMatchesCurrentSources(id)`:
    /// a mismatched seed reaches a settlement iff that settlement's upstream
    /// closure (from→to, unfiltered) contains the seed, so walking the same
    /// edges backwards (to→from, unfiltered) from every seed enumerates
    /// precisely the affected settlements. `transitiveDependents` is NOT
    /// reusable here: it filters by scope/branch, which the upstream closure
    /// does not.
    func provenanceMismatchAffectedSet() throws -> Set<String> {
        let stmt = try prepare("""
        WITH RECURSIVE affected(id) AS (
            SELECT DISTINCT sb.settlement_id
              FROM settlement_source_item_bindings sb
              JOIN external_source_location_events l
                ON l.dependency_id = sb.dependency_id
              JOIN (
                  SELECT dependency_id, MAX(event_id) AS event_id
                    FROM external_source_location_events
                   GROUP BY dependency_id
              ) latest ON latest.event_id = l.event_id
              JOIN file_contents fc
                ON fc.root_id = l.root_id AND fc.relative_path = l.relative_path
             WHERE l.action = 'attach'
               AND fc.content_sha256 <> sb.item_content_address
            UNION
            SELECT d.from_settlement
              FROM dependency_edges d JOIN affected a ON d.to_settlement = a.id
        )
        SELECT DISTINCT id FROM affected;
        """)
        defer { sqlite3_finalize(stmt) }
        var out: Set<String> = []
        while try stepRowOrDone(stmt) {
            guard let c = sqlite3_column_text(stmt, 0) else {
                throw DatabaseError.sql("provenanceMismatchAffectedSet: NULL identifier")
            }
            out.insert(String(cString: c))
        }
        return out
    }

    /// The transitive closure of settlements affected by a source-file change:
    /// settlements directly bound to the file, plus everything that (transitively)
    /// depends on them via dependency_edges.
    func affectedClosure(rootID: String, relativePath: String) throws -> [String] {
        let stmt = try prepare("""
        SELECT DISTINCT b.settlement_id
          FROM settlement_bindings b
          JOIN external_files f ON f.file_id=b.source_file_id AND f.root_id=b.source_root_id
         WHERE b.source_root_id=? AND f.relative_path=?
           AND (b.name IS NULL OR b.name NOT LIKE 'source-item:%')
        UNION
        SELECT DISTINCT b.settlement_id
          FROM settlement_bindings b
          JOIN external_source_location_events l
            ON l.dependency_id=b.source_dependency_id
          JOIN (
              SELECT dependency_id, MAX(event_id) AS event_id
                FROM external_source_location_events
               GROUP BY dependency_id
          ) latest ON latest.event_id=l.event_id
         WHERE l.action='attach' AND l.root_id=? AND l.relative_path=?
           AND (b.name IS NULL OR b.name NOT LIKE 'source-item:%');
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        try bind(stmt, 2, relativePath)
        try bind(stmt, 3, rootID)
        try bind(stmt, 4, relativePath)
        var seeds: [String] = []
        while try stepRowOrDone(stmt) {
            guard let c = sqlite3_column_text(stmt, 0) else {
                throw DatabaseError.sql("affectedClosure: NULL identifier")
            }
            seeds.append(String(cString: c))
        }
        return try transitiveDependents(seeds: seeds)
    }

    /// Transitive dependents of one extracted source item. Item-level
    /// settlements are intentionally excluded from file-level affectedClosure:
    /// their validity changes only when this specific item's observation changes.
    func affectedClosure(sourceItemID: String) throws -> [String] {
        let stmt = try prepare("""
        SELECT DISTINCT settlement_id
          FROM settlement_source_item_bindings
         WHERE source_item_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sourceItemID)
        var seeds: [String] = []
        while try stepRowOrDone(stmt) {
            guard let value = sqlite3_column_text(stmt, 0) else {
                throw DatabaseError.sql("affectedClosure(item): NULL settlement id")
            }
            seeds.append(String(cString: value))
        }
        return try transitiveDependents(seeds: seeds)
    }

    /// Invalidate the transitive dependency closure rooted at settlements bound to
    /// the given external file, flipping only those rows to 'invalid' in a single
    /// transaction. Returns the invalidated settlement ids. Unrelated settlements
    /// keep validity='valid'. A change with no dependents invalidates nothing.
    @discardableResult
    public func invalidateSourceFile(rootID: String, relativePath: String) throws -> [String] {
        // Acquire the writer lock before reading the dependency closure. Otherwise
        // a concurrent binding/edge can be committed after the snapshot and remain
        // valid even though its source is being invalidated.
        return try transactionResult {
            let ids = try affectedClosure(rootID: rootID, relativePath: relativePath)
            try markSettlementsInvalidInTransaction(
                ids, cause: "source-file:\(rootID)/\(relativePath)")
            return ids
        }
    }

    /// Caller owns the transaction. Flips only valid rows so repeated
    /// invalidation is idempotent and never rewrites an earlier timestamp.
    func markSettlementsInvalidInTransaction(_ ids: [String],
                                                     cause: String) throws {
        guard !ids.isEmpty else { return }
        let now = Self.stamp(Date())
        for id in ids {
            try recordSettlementValidityEventInTransaction(
                settlementID: id, validity: "invalid", cause: cause, at: now)
            // A bridged retrieval row is the demand-side view of the same
            // settlement. Leaving it 'valid' would advertise reuse to every
            // reader that keys on status alone.
            try execBinding("""
            UPDATE retrieval_settlements SET status='invalidated'
            WHERE bridged_settlement_id=? AND status='valid';
            """) { stmt in
                try bind(stmt, 1, id)
            }
        }
    }

    /// Append one validity event unless the settlement is already in that
    /// state. This is the only way validity changes; the settlement row itself
    /// is never rewritten for it. The ledger is the record and
    /// `settlement_current_validity` is the derived read.
    private func recordSettlementValidityEventInTransaction(
        settlementID: String, validity: String, cause: String?, at stamp: String
    ) throws {
        try execBinding("""
        INSERT INTO settlement_validity_events(
            settlement_id, validity, cause, recorded_at)
        SELECT ?,?,?,?
         WHERE NOT EXISTS (
            SELECT 1 FROM settlement_validity_events
             WHERE settlement_id=? AND validity=?);
        """) { stmt in
            try bind(stmt, 1, settlementID)
            try bind(stmt, 2, validity)
            try bind(stmt, 3, cause)
            try bind(stmt, 4, stamp)
            try bind(stmt, 5, settlementID)
            try bind(stmt, 6, validity)
        }
    }

    /// Caller owns the transaction. A demand is stale when its recorded input
    /// basis contains the changed file's previous address. The demand id itself
    /// will differ after the change; this only makes the recorded state honest.
    ///
    /// The two needles below match only rows whose basis is stored in the
    /// legacy shape — the canonical string and filename list written by
    /// `executeInformationDemand`. Rows written by `recordInformationRetrieval`
    /// carry `v2:<demand hash>`, which contains neither needle, so they are
    /// invalidated through their bridged settlement instead (see
    /// `markSettlementsInvalidInTransaction`). Both routes are needed while
    /// legacy databases exist; neither is a substitute for the other.
    func invalidateRetrievalSettlementsInTransaction(
        rootID: String, relativePath: String, oldDigest: String
    ) throws {
        // File-content rows contribute their previous digest to the canonical
        // input string. Filename-only candidates (binary/oversized files) have
        // no such digest, so their canonical root/path token must also invalidate
        // the retrieval that cited the filename.
        if !oldDigest.isEmpty {
            let digestNeedle = "\(rootID)/\(relativePath)=\(oldDigest)"
            try execBinding("""
            UPDATE retrieval_settlements SET status='invalidated'
            WHERE status='valid' AND instr(inputs_digest, ?) > 0;
            """) { stmt in
                try bind(stmt, 1, digestNeedle)
            }
        }
        let filenameNeedle = try Self.canonicalJSON([
            "root_id": rootID,
            "relative_path": relativePath,
        ])
        try execBinding("""
        UPDATE retrieval_settlements SET status='invalidated'
        WHERE status='valid' AND instr(inputs_digest, ?) > 0;
        """) { stmt in
            try bind(stmt, 1, filenameNeedle)
        }
        // Legacy v1 demand rows stored only the content digest string and did
        // not persist filename-only candidates or explicit root scope. Their
        // provenance cannot prove that a filename-only source was absent, so
        // invalidate these legacy rows on any source-path change rather than
        // leaving an unverifiable retrieval advertised as valid.
        try execBinding("""
        UPDATE retrieval_settlements SET status='invalidated'
        WHERE status='valid' AND inputs_digest LIKE 'legacy-v1:%';
        """) { _ in }
    }

    /// Legacy compatibility entry point. Absence from a directory inventory
    /// is not a source observation and cannot prove deletion or content change.
    /// D2/D9 require unavailability to be reported by the consuming call only:
    /// no persistent missing status, dependency revision, or settlement
    /// invalidation is written from an incomplete directory listing.
    ///
    /// New callers should use the observed file read and item-level comparison
    /// path. This API intentionally performs no write and returns no invalidations.
    @discardableResult
    public func reconcileRoot(rootID: String, seenRelativePaths: Set<String>) throws -> [String] {
        _ = rootID
        _ = seenRelativePaths
        return []
    }

    /// Transitive dependents of a seed settlement set: the seeds themselves plus
    /// every settlement that (directly or indirectly) depends on them.
    private func transitiveDependents(seeds: [String]) throws -> [String] {
        guard !seeds.isEmpty else { return [] }
        let joined = seeds
            .map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" }
            .joined(separator: ",")
        let stmt = try prepare("""
        WITH RECURSIVE closure(id, branch_id) AS (
            SELECT s.settlement_id, e.branch_id
              FROM settlements s
              LEFT JOIN execution_states e ON e.state_id=s.state_id
             WHERE s.settlement_id IN (\(joined))
            UNION
            SELECT d.from_settlement, consumer_state.branch_id
              FROM dependency_edges d
              JOIN closure c ON d.to_settlement=c.id
              JOIN settlements consumer ON consumer.settlement_id=d.from_settlement
              LEFT JOIN execution_states consumer_state ON consumer_state.state_id=consumer.state_id
             WHERE d.dependency_scope='shared_base'
                OR (d.dependency_scope='branch_local' AND d.branch_id=c.branch_id)
        )
        SELECT DISTINCT id FROM closure;
        """)
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while try stepRowOrDone(stmt) {
            guard let c = sqlite3_column_text(stmt, 0) else {
                throw DatabaseError.sql("transitiveDependents: NULL identifier")
            }
            out.append(String(cString: c))
        }
        return out
    }

    /// Invalidate a settlement and everything that (transitively) depends on it.
    /// This is the source-change path for information that is NOT an external file
    /// row — e.g. an agent session version change invalidates the settlement
    /// derived from that session and cascades to its dependents, while unrelated
    /// valid results are preserved.
    @discardableResult
    public func invalidateSettlement(_ settlementID: String) throws -> [String] {
        // The dependency closure and validity updates are one serialized unit,
        // matching reconcileRoot and preventing a new dependent edge from racing
        // between the closure read and BEGIN IMMEDIATE.
        return try transactionResult {
            let ids = try transitiveDependents(seeds: [settlementID])
            try markSettlementsInvalidInTransaction(
                ids, cause: "upstream:\(settlementID)")
            return ids
        }
    }

    /// Data-ownership introspection: does the given table store any BLOB column?
    /// The external-file index must hold only digest + metadata — NEVER the file
    /// bytes — so this must be false for `external_files`.
    public func tableHasBlobColumn(_ table: String) throws -> Bool {
        let stmt = try prepare("SELECT type FROM pragma_table_info(?);")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, table)
        while try stepRowOrDone(stmt) {
            guard let c = sqlite3_column_text(stmt, 0) else {
                throw DatabaseError.sql("tableHasBlobColumn: NULL column type")
            }
            if String(cString: c).uppercased().contains("BLOB") { return true }
        }
        return false
    }

    /// Current validity of a settlement ('valid' or 'invalid'), derived from the
    /// append-only validity ledger. The settlement row carries no mutable
    /// validity state of its own.
    /// Current validity when the settlement exists. A missing row is nil;
    /// prepare/bind/step failures remain typed SQLite errors.
    func settlementValidityIfPresent(_ settlementID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT validity FROM settlement_current_validity WHERE settlement_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else {
            throw Self.sqliteFailure(handle, resultCode: rc)
        }
        guard let c = sqlite3_column_text(stmt, 0) else {
            throw DatabaseError.sql("settlementValidity: NULL validity for \(settlementID)")
        }
        return String(cString: c)
    }

    public func settlementValidity(_ settlementID: String) throws -> String {
        guard let validity = try settlementValidityIfPresent(settlementID) else {
            throw DatabaseError.sql("settlementValidity: unknown settlement \(settlementID)")
        }
        return validity
    }

    /// Recorded invalidation cause for a settlement, when present. Surfaced in
    /// risk notices so a human sees WHY a result is stale (e.g. the changed source).
    func settlementInvalidationCause(_ settlementID: String) throws -> String? {
        let stmt = try prepare(
            "SELECT invalidated_cause FROM settlement_current_validity WHERE settlement_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// Append risk notices accepted on a settlement write. Append-only:
    /// a notice annotates the preserved result, never rewrites it. Caller owns the
    /// transaction. No-op when there are no notices.
    func recordRiskNoticesInTransaction(
        _ notices: [SettlementRiskNotice], forSettlementID settlementID: String
    ) throws {
        guard !notices.isEmpty else { return }
        let now = Self.stamp(Date())
        for notice in notices {
            try execBinding("""
            INSERT INTO settlement_risk_notices(
                settlement_id, code, target_settlement_id, detail, recorded_at)
            VALUES(?,?,?,?,?);
            """) { stmt in
                try bind(stmt, 1, settlementID)
                try bind(stmt, 2, notice.code)
                try bind(stmt, 3, notice.settlementID)
                try bind(stmt, 4, notice.detail)
                try bind(stmt, 5, now)
            }
        }
    }

    /// Read-only risk report: the preserved value plus validity and
    /// risk notices. The settlement's own payload digest and non-legacy status are
    /// still mandatory; only freshness / dependency-lineage warnings are surfaced
    /// without blocking the historical read. This performs no write.
    public func settlementRiskReport(
        settlementID: String, valueField: String = "content"
    ) throws -> SettlementRiskReport {
        // Historical reads may bypass freshness warnings, never the integrity of
        // the settlement's own sealed object. In particular, a missing row,
        // migrated legacy payload, or digest mismatch must not be presented as
        // a preserved result in a risk report.
        guard let row = try settlementAdmissionRow(settlementID: settlementID) else {
            throw DatabaseError.sql(
                "settlementRiskReport: unknown settlement \(settlementID)")
        }
        guard row.validationStatus != "MIGRATED_LEGACY" else {
            throw DatabaseError.sql(
                "settlementRiskReport: migrated legacy settlement is not verifiable: \(settlementID)")
        }
        guard SettlementAuthority.payloadDigestMatches(
            row.payload, recordedDigest: row.recordedPayloadDigest)
        else {
            throw DatabaseError.sql(
                "settlementRiskReport: payload digest mismatch for settlement \(settlementID)")
        }

        let validity = row.validity
        var notices: [SettlementRiskNotice] = []
        if validity != "valid" {
            notices.append(SettlementRiskNotice(
                code: SettlementRiskNotice.invalidated, settlementID: settlementID,
                detail: try settlementInvalidationCause(settlementID) ?? ""))
        }
        for upstream in try upstreamDependencyClosure(ofSettlement: settlementID) {
            guard let v = try settlementValidityIfPresent(upstream) else {
                notices.append(SettlementRiskNotice(
                    code: SettlementRiskNotice.upstreamMissing, settlementID: upstream))
                continue
            }
            if v != "valid" {
                notices.append(SettlementRiskNotice(
                    code: SettlementRiskNotice.upstreamInvalidated, settlementID: upstream,
                    detail: try settlementInvalidationCause(upstream) ?? ""))
            }
        }
        let value = Self.riskReportValue(from: row.payload, field: valueField)
        return SettlementRiskReport(
            settlementID: settlementID, validity: validity, value: value, notices: notices)
    }

    private static func riskReportValue(from payload: Data, field: String) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            return nil
        }
        if let direct = obj[field] as? String { return direct }
        if let inner = obj["values"] as? [String: Any] {
            if let value = inner[field] as? String { return value }
            if let wrapped = inner[field] as? [String: Any],
               let value = wrapped["value"] as? String { return value }
        }
        return nil
    }

    /// Number of MODEL-PRODUCED settlements currently valid. Derived
    /// consumption rows are valid and chainable, but counting them as model
    /// output would overstate how much work the engine actually did.
    public func validSettlementCount() throws -> Int {
        let stmt = try prepare("""
        SELECT COUNT(*) FROM settlements s
        JOIN settlement_current_validity v ON v.settlement_id=s.settlement_id
        WHERE v.validity='valid'
          AND ifnull(s.validation_status,'')<>'DERIVED_CONSUMPTION';
        """)
        defer { sqlite3_finalize(stmt) }
        if try stepRowOrDone(stmt) { return Int(sqlite3_column_int64(stmt, 0)) }
        return 0
    }

    /// The minimal row admission-by-id needs: sealed payload, recorded digest,
    /// validity and producer/derivation status. Targeted so an admission inside
    /// a consumption transaction does not read every settlement payload.
    public struct SettlementAdmissionRow: Equatable, Sendable {
        public let settlementID: String
        public let stateID: String?
        public let payload: Data
        public let recordedPayloadDigest: String
        public let validationStatus: String?
        public let validity: String
    }

    public func settlementAdmissionRow(
        settlementID: String
    ) throws -> SettlementAdmissionRow? {
        let stmt = try prepare("""
        SELECT s.state_id, s.payload, s.payload_digest, s.validation_status,
               v.validity, s.payload_object_id
        FROM settlements s
        JOIN settlement_current_validity v ON v.settlement_id=s.settlement_id
        WHERE s.settlement_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        func text(_ i: Int32) -> String? {
            sqlite3_column_text(stmt, i).map { String(cString: $0) }
        }
        let objectID = text(5) ?? ""
        let payload: Data
        if !objectID.isEmpty {
            payload = try readObject(objectID)
        } else {
            let bytes = Int(sqlite3_column_bytes(stmt, 1))
            if let base = sqlite3_column_blob(stmt, 1), bytes > 0 {
                payload = Data(bytes: base, count: bytes)
            } else {
                payload = Data()
            }
        }
        return SettlementAdmissionRow(
            settlementID: settlementID,
            stateID: text(0),
            payload: payload,
            recordedPayloadDigest: text(2) ?? "",
            validationStatus: text(3),
            validity: text(4) ?? "valid")
    }

    /// A settlement read back from Information Space: the verified payload
    /// object, its producer/constraint bindings, and every dependency revision
    /// recorded for it. This is what an execution period consumes when it
    /// re-uses a settled result.
    public struct SettlementReceiptRecord: Equatable, Sendable {
        public let settlementID: String
        public let stateID: String?
        public let payloadObjectID: String?
        public let payloadSHA256: String
        public let payload: Data
        public let schemaVersion: String?
        public let contractVersion: String?
        public let settledAt: String?
        public let validationStatus: String?
        public let validity: String
        public let invalidatedAt: String?
        public let bindings: [String: String]
        public let dependencies: [DependencyEntry]
        /// Freshness and upstream-lineage warnings. Integrity failures never
        /// produce a receipt; stale-but-sealed history remains readable with notices.
        public let riskNotices: [SettlementRiskNotice]
        /// Distilled, reusable projection of this settlement, when one exists.
        public let summary: SettlementSummaryRecord?
    }

    public func settlementReceipt(_ settlementID: String) throws -> SettlementReceiptRecord? {
        var stateID: String?
        var payloadLegacy = Data()
        var payloadObjectID: String?
        var schemaVersion: String?
        var contractVersion: String?
        var settledAt: String?
        var validationStatus: String?
        var recordedPayloadDigest = ""
        var validity = "valid"
        var invalidatedAt: String?
        var found = false

        let stmt = try prepare("""
        SELECT s.state_id, s.payload, s.schema_version, s.contract_version,
               s.settled_at, s.validation_status, v.validity, v.invalidated_at,
               s.payload_object_id, s.payload_digest
        FROM settlements s
        JOIN settlement_current_validity v ON v.settlement_id=s.settlement_id
        WHERE s.settlement_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        if try stepRowOrDone(stmt) {
            found = true
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            stateID = text(0)
            let bytes = Int(sqlite3_column_bytes(stmt, 1))
            if let base = sqlite3_column_blob(stmt, 1), bytes > 0 {
                payloadLegacy = Data(bytes: base, count: bytes)
            }
            schemaVersion = text(2)
            contractVersion = text(3)
            settledAt = text(4)
            validationStatus = text(5)
            validity = text(6) ?? "valid"
            invalidatedAt = text(7)
            payloadObjectID = text(8)
            recordedPayloadDigest = text(9) ?? ""
        }
        try reset(stmt)
        guard found else { return nil }

        guard validationStatus != "MIGRATED_LEGACY" else {
            throw DatabaseError.sql(
                "settlementReceipt: migrated legacy settlement is not verifiable: \(settlementID)")
        }

        let payload: Data
        if let payloadObjectID, !payloadObjectID.isEmpty {
            // Throws on a corrupt object: a receipt must not be handed out with
            // bytes that no longer match their address.
            payload = try readObject(payloadObjectID)
        } else {
            payload = payloadLegacy
        }
        guard SettlementAuthority.payloadDigestMatches(
            payload, recordedDigest: recordedPayloadDigest)
        else {
            throw DatabaseError.sql(
                "settlementReceipt: payload digest mismatch for settlement \(settlementID)")
        }
        // Keep the regular receipt surface aligned with the historical-risk
        // reader: freshness may be stale, but only a sealed, non-legacy payload
        // can be returned, and its upstream risks must travel with the value.
        let riskNotices = try settlementRiskReport(
            settlementID: settlementID).notices

        return SettlementReceiptRecord(
            settlementID: settlementID,
            stateID: stateID,
            payloadObjectID: payloadObjectID,
            payloadSHA256: NativeSHA256.hexDigest(payload),
            payload: payload,
            schemaVersion: schemaVersion,
            contractVersion: contractVersion,
            settledAt: settledAt,
            validationStatus: validationStatus,
            validity: validity,
            invalidatedAt: invalidatedAt,
            bindings: try settlementBindings(settlementID: settlementID),
            dependencies: try settlementDependencies(settlementID: settlementID),
            riskNotices: riskNotices,
            summary: try settlementSummary(settlementID: settlementID))
    }

    // MARK: - Settlement summaries (post-settlement distillation)

    /// One distilled settlement. `summarySHA256` is the digest of `summary`
    /// itself, and `summaryObjectID` carries the sealed `Summary` JSON. Reads
    /// re-verify object bytes against that address, so a summary is only ever
    /// handed out with the bytes it was sealed with.
    public struct SettlementSummaryRecord: Equatable, Sendable {
        public let settlementID: String
        public let sessionID: String?
        /// Only the head of the question (see
        /// `SettlementSummaryPolicy.queryExcerptCharacters`); the full text is
        /// in the summary object and is restored by `verified(_:)`.
        public let query: String
        /// True when `query` is an excerpt. A non-excerpt row must match the
        /// object byte for byte; an excerpt must be a prefix of it.
        public let queryTruncated: Bool
        public let summary: String
        public let summarySHA256: String
        public let summaryObjectID: String
        public let sourcePayloadDigest: String
        public let createdAt: String
        /// `DERIVED_CONSUMPTION` when the summary describes a consumed value
        /// rather than model output; nil for a model-produced settlement.
        public let derivationType: String?
        /// The settlement this derived summary ultimately came from.
        public let sourceSettlementID: String?
    }

    /// Distill the settlement's own sealed payload and record the result. The
    /// caller passes only the settlement identity plus the query it answered;
    /// text always comes from the stored payload, never from a second copy.
    /// Returns nil when the settlement is unknown or has nothing to distill.
    @discardableResult
    public func recordSettlementSummary(
        settlementID: String,
        sessionID: String?,
        query: String,
        settledAt: Date = Date()
    ) throws -> SettlementSummaryRecord? {
        var record: SettlementSummaryRecord?
        try transaction {
            record = try recordSettlementSummaryInTransaction(
                settlementID: settlementID, sessionID: sessionID,
                query: query, settledAt: settledAt)
        }
        return record
    }

    /// Caller owns the transaction.
    private func recordSettlementSummaryInTransaction(
        settlementID: String,
        sessionID: String?,
        query: String,
        settledAt: Date
    ) throws -> SettlementSummaryRecord? {
        var payloadDigest = ""
        var payload = Data()
        var validationStatus: String?
        let stmt = try prepare("""
        SELECT payload_digest, payload, payload_object_id, validation_status
        FROM settlements WHERE settlement_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        if let c = sqlite3_column_text(stmt, 0) { payloadDigest = String(cString: c) }
        if let object = sqlite3_column_text(stmt, 2).map({ String(cString: $0) }),
            !object.isEmpty {
            payload = try readObject(object)
        } else {
            let bytes = Int(sqlite3_column_bytes(stmt, 1))
            if let base = sqlite3_column_blob(stmt, 1), bytes > 0 {
                payload = Data(bytes: base, count: bytes)
            }
        }
        validationStatus = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
        guard !payloadDigest.isEmpty else { return nil }

        let text = SettlementSummaryPolicy.distill(
            SettlementSummaryPolicy.text(fromPayload: payload))
        guard !text.isEmpty else { return nil }

        let derived = validationStatus == "DERIVED_CONSUMPTION"
        let provenance = derived ? try consumptionSource(
            consumerSettlementID: settlementID) : nil
        let sealed = SettlementSummaryPolicy.Summary(
            settlementID: settlementID, sessionID: sessionID,
            query: query, text: text, sourcePayloadDigest: payloadDigest,
            derivationType: derived ? "DERIVED_CONSUMPTION" : nil,
            sourceSettlementID: provenance)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(sealed)
        let objectID = try ensureObject(bytes)
        let summarySHA = NativeSHA256.hexDigest(Data(text.utf8))
        let stamp = Self.stamp(settledAt)
        let storedQuery = SettlementSummaryPolicy.queryExcerpt(query)
        let queryTruncated = storedQuery != query

        try execBinding("""
        INSERT INTO settlement_summaries(
            settlement_id, session_id, query, query_truncated, summary, summary_sha256,
            summary_object_id, source_payload_digest, created_at,
            derivation_type, provenance_settlement_id)
        VALUES(?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(settlement_id) DO UPDATE SET
            session_id=excluded.session_id, query=excluded.query,
            query_truncated=excluded.query_truncated,
            summary=excluded.summary, summary_sha256=excluded.summary_sha256,
            summary_object_id=excluded.summary_object_id,
            source_payload_digest=excluded.source_payload_digest,
            created_at=excluded.created_at,
            derivation_type=excluded.derivation_type,
            provenance_settlement_id=excluded.provenance_settlement_id;
        """) { stmt in
            try bind(stmt, 1, settlementID)
            try bind(stmt, 2, sessionID)
            try bind(stmt, 3, storedQuery)
            try bind(stmt, 4, queryTruncated ? 1 : 0)
            try bind(stmt, 5, text)
            try bind(stmt, 6, summarySHA)
            try bind(stmt, 7, objectID)
            try bind(stmt, 8, payloadDigest)
            try bind(stmt, 9, stamp)
            try bind(stmt, 10, derived ? "DERIVED_CONSUMPTION" : nil)
            try bind(stmt, 11, provenance)
        }
        _ = try appendIndexEntryInTransaction(
            identity: "settlement-summary:\(settlementID)", objectID: objectID)

        return SettlementSummaryRecord(
            settlementID: settlementID, sessionID: sessionID, query: query,
            queryTruncated: queryTruncated, summary: text, summarySHA256: summarySHA,
            summaryObjectID: objectID, sourcePayloadDigest: payloadDigest,
            createdAt: stamp,
            derivationType: derived ? "DERIVED_CONSUMPTION" : nil,
            sourceSettlementID: provenance)
    }

    /// Read one summary back with its object bytes verified against the address.
    public func settlementSummary(settlementID: String) throws -> SettlementSummaryRecord? {
        let stmt = try prepare("""
        SELECT settlement_id, session_id, query, query_truncated, summary, summary_sha256,
               summary_object_id, source_payload_digest, created_at,
               derivation_type, provenance_settlement_id
        FROM settlement_summaries WHERE settlement_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        func text(_ i: Int32) -> String {
            sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
        }
        let record = SettlementSummaryRecord(
            settlementID: text(0),
            sessionID: sqlite3_column_text(stmt, 1).map { String(cString: $0) },
            query: text(2), queryTruncated: sqlite3_column_int(stmt, 3) != 0,
            summary: text(4), summarySHA256: text(5),
            summaryObjectID: text(6), sourcePayloadDigest: text(7),
            createdAt: text(8),
            derivationType: sqlite3_column_text(stmt, 9).map { String(cString: $0) },
            sourceSettlementID: sqlite3_column_text(stmt, 10).map { String(cString: $0) })
        return try verified(record)
    }

    /// Summaries a later demand may cite: still valid, never a retrieval result
    /// or a migrated legacy row, and not the demand's own conversation. A
    /// `DERIVED_CONSUMPTION` summary IS citable, but it carries its derivation
    /// type and source settlement so a consumer cannot present it as independent
    /// generation evidence. Newest first.
    /// Every valid, model-produced settlement summary in scope. There is no
    /// per-question dedup: two mutually exclusive answers to the same question
    /// are returned side by side, each under its own `settlement:<id>`. Picking
    /// one would be a truth judgement, which the IS does not make.
    /// Stream every valid, model-produced summary in the requested scope. Unlike
    /// the bounded snapshot API below, this path has no recency cap: a matching
    /// older conclusion remains part of InformationLoop's complete input basis.
    func forEachCitableSettlementSummary(
        sessionID: String?, clientIdentityID: String? = nil,
        _ body: (SettlementSummaryRecord) throws -> Void
    ) throws {
        let stmt = try prepare("""
        SELECT m.settlement_id, m.session_id, m.query, m.query_truncated,
               m.summary, m.summary_sha256,
               m.summary_object_id, m.source_payload_digest, m.created_at,
               m.derivation_type, m.provenance_settlement_id
        FROM settlement_summaries m
        JOIN settlements s ON s.settlement_id=m.settlement_id
        JOIN settlement_current_validity v ON v.settlement_id=s.settlement_id
        WHERE v.validity='valid' AND v.invalidated_at IS NULL
          AND ifnull(s.validation_status,'') NOT IN ('IS_RETRIEVAL','MIGRATED_LEGACY')
          AND (m.session_id IS NULL OR m.session_id<>?)
          AND (? IS NULL OR EXISTS (
              SELECT 1 FROM execution_states owner
              WHERE owner.state_id=s.state_id
                AND owner.client_identity_id=?))
        ORDER BY m.settlement_id COLLATE BINARY;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID ?? "")
        try bind(stmt, 2, clientIdentityID)
        try bind(stmt, 3, clientIdentityID)
        while try stepRowOrDone(stmt) {
            try checkInformationScanCancellation()
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            let record = SettlementSummaryRecord(
                settlementID: text(0),
                sessionID: sqlite3_column_text(stmt, 1).map { String(cString: $0) },
                query: text(2), queryTruncated: sqlite3_column_int(stmt, 3) != 0,
                summary: text(4), summarySHA256: text(5),
                summaryObjectID: text(6), sourcePayloadDigest: text(7),
                createdAt: text(8),
                derivationType: sqlite3_column_text(stmt, 9).map { String(cString: $0) },
                sourceSettlementID: sqlite3_column_text(stmt, 10).map { String(cString: $0) })
            if let verified = try verified(record) {
                try body(verified)
            }
        }
    }

    public func citableSettlementSummaries(
        sessionID: String?, limit: Int = 200
    ) throws -> [SettlementSummaryRecord] {
        let stmt = try prepare("""
        SELECT m.settlement_id, m.session_id, m.query, m.query_truncated,
               m.summary, m.summary_sha256,
               m.summary_object_id, m.source_payload_digest, m.created_at,
               m.derivation_type, m.provenance_settlement_id
        FROM settlement_summaries m
        JOIN settlements s ON s.settlement_id=m.settlement_id
        JOIN settlement_current_validity v ON v.settlement_id=s.settlement_id
        WHERE v.validity='valid' AND v.invalidated_at IS NULL
          AND ifnull(s.validation_status,'') NOT IN ('IS_RETRIEVAL','MIGRATED_LEGACY')
          AND (m.session_id IS NULL OR m.session_id<>?)
        -- created_at 是 %.17g 的 date.timeIntervalSinceReferenceDate，文本序
        -- 在 2001 年之前（负值）和跨位数时与数值序不一致，这里按数值排。
        ORDER BY CAST(m.created_at AS REAL) DESC, m.settlement_id
        LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID ?? "")
        try bind(stmt, 2, Int64(max(1, min(limit, 2000))))
        var out: [SettlementSummaryRecord] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            let record = SettlementSummaryRecord(
                settlementID: text(0),
                sessionID: sqlite3_column_text(stmt, 1).map { String(cString: $0) },
                query: text(2), queryTruncated: sqlite3_column_int(stmt, 3) != 0,
                summary: text(4), summarySHA256: text(5),
                summaryObjectID: text(6), sourcePayloadDigest: text(7),
                createdAt: text(8),
                derivationType: sqlite3_column_text(stmt, 9).map { String(cString: $0) },
                sourceSettlementID: sqlite3_column_text(stmt, 10).map { String(cString: $0) })
            if let verified = try verified(record) { out.append(verified) }
        }
        return out
    }

    /// A summary is usable only when its text still hashes to the recorded
    /// digest, its object decodes, and it names the settlement it is filed
    /// under. Any drift disqualifies it instead of being cited.
    private func verified(
        _ record: SettlementSummaryRecord
    ) throws -> SettlementSummaryRecord? {
        guard NativeSHA256.hexDigest(Data(record.summary.utf8)) == record.summarySHA256
        else { return nil }
        let data = try readObject(record.summaryObjectID)
        guard let sealed = try? JSONDecoder().decode(
            SettlementSummaryPolicy.Summary.self, from: data)
        else { return nil }
        // The column holds either the whole question or its head. Both are
        // checked against the object, so a rewritten or swapped excerpt is
        // refused instead of being cited as the question that was asked.
        let queryIntact = record.queryTruncated
            ? sealed.query.hasPrefix(record.query)
            : sealed.query == record.query
        guard queryIntact,
            sealed.settlementID == record.settlementID,
            sealed.text == record.summary,
            sealed.sourcePayloadDigest == record.sourcePayloadDigest,
            sealed.derivationType == record.derivationType,
            sealed.sourceSettlementID == record.sourceSettlementID
        else { return nil }
        // Callers get the question in full; only the stored row is shortened.
        guard record.queryTruncated else { return record }
        return SettlementSummaryRecord(
            settlementID: record.settlementID, sessionID: record.sessionID,
            query: sealed.query, queryTruncated: true, summary: record.summary,
            summarySHA256: record.summarySHA256,
            summaryObjectID: record.summaryObjectID,
            sourcePayloadDigest: record.sourcePayloadDigest,
            createdAt: record.createdAt, derivationType: record.derivationType,
            sourceSettlementID: record.sourceSettlementID)
    }

    /// The settlement a derived consumption record consumed. Stamp the summary's
    /// provenance chain in the SAME transaction as the consumption so neither
    /// record can exist without the other.
    private func consumptionSource(consumerSettlementID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT source_settlement_id FROM settlement_consumptions
        WHERE consumer_settlement_id=? ORDER BY created_at LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, consumerSettlementID)
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0)
        else { return nil }
        return String(cString: c)
    }

    /// Summarize model-produced settlements that predate v10 (or that were
    /// written by a path which had no query to record). Idempotent.
    @discardableResult
    public func backfillSettlementSummaries() throws -> Int {
        var count = 0
        try transaction {
            count = try backfillSettlementSummariesInTransaction()
        }
        return count
    }

    /// Caller owns the transaction.
    private func backfillSettlementSummariesInTransaction() throws -> Int {
        let stmt = try prepare("""
        SELECT s.settlement_id, s.settled_at, s.validation_status
        FROM settlements s
        LEFT JOIN settlement_summaries m ON m.settlement_id=s.settlement_id
        WHERE m.settlement_id IS NULL
          AND ifnull(s.validation_status,'') NOT IN ('IS_RETRIEVAL','MIGRATED_LEGACY')
        ORDER BY s.settled_at, s.settlement_id;
        """)
        defer { sqlite3_finalize(stmt) }
        var pending: [(id: String, settledAt: String, status: String?)] = []
        while try stepRowOrDone(stmt) {
            let id = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let settledAt = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let status = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
            if !id.isEmpty { pending.append((id, settledAt, status)) }
        }
        try reset(stmt)

        var written = 0
        for row in pending {
            var query = ""
            var sessionID: String?
            let ctx = try prepare("""
            SELECT d.query, d.session_id
            FROM information_advancements a
            JOIN information_demands d ON d.demand_id=a.demand_id
            WHERE a.settlement_id=?
            ORDER BY a.advanced_at DESC LIMIT 1;
            """)
            defer { sqlite3_finalize(ctx) }
            try bind(ctx, 1, row.id)
            if try stepRowOrDone(ctx) {
                query = sqlite3_column_text(ctx, 0).map { String(cString: $0) } ?? ""
                sessionID = sqlite3_column_text(ctx, 1).map { String(cString: $0) }
            }
            try reset(ctx)
            if let record = try recordSettlementSummaryInTransaction(
                settlementID: row.id, sessionID: sessionID, query: query,
                settledAt: parseISO8601(row.settledAt) ?? Date()),
                record.summary.isEmpty == false {
                written += 1
            }
        }
        return written
    }

    /// Every dependency revision whose identity starts with
    /// `settlement:<id> -> ` (sources and downstream results), oldest first.
    public func settlementDependencies(settlementID: String) throws -> [DependencyEntry] {
        let prefix = "settlement:\(settlementID) -> "
        let stmt = try prepare("""
        SELECT append_order, dependency_id, content_address, revision, reason, recorded_at
        FROM is_dependency_entries
        WHERE substr(dependency_id, 1, ?) = ?
        ORDER BY append_order ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, Int64(prefix.utf8.count))
        try bind(stmt, 2, prefix)
        var out: [DependencyEntry] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            out.append(DependencyEntry(
                appendOrder: Int(sqlite3_column_int64(stmt, 0)),
                dependencyID: text(1),
                contentAddress: text(2),
                revision: Int(sqlite3_column_int64(stmt, 3)),
                reason: text(4),
                recordedAt: text(5)))
        }
        // v50 moved source observations under each file's stable dependency
        // identity. Surface the current entry of every dependency the
        // settlement is bound to (legacy file bindings and item bindings) so a
        // receipt keeps reporting what the settlement consumed.
        let boundStmt = try prepare("""
        SELECT DISTINCT dependency_id FROM (
            SELECT b.source_dependency_id AS dependency_id
              FROM settlement_bindings b
             WHERE b.settlement_id=? AND b.source_dependency_id IS NOT NULL
            UNION
            SELECT sb.dependency_id AS dependency_id
              FROM settlement_source_item_bindings sb
             WHERE sb.settlement_id=?
        );
        """)
        defer { sqlite3_finalize(boundStmt) }
        try bind(boundStmt, 1, settlementID)
        try bind(boundStmt, 2, settlementID)
        var boundIDs: [String] = []
        while try stepRowOrDone(boundStmt) {
            guard let c = sqlite3_column_text(boundStmt, 0) else { continue }
            boundIDs.append(String(cString: c))
        }
        for dependencyID in boundIDs
        where !out.contains(where: { $0.dependencyID == dependencyID }) {
            guard let entry = try currentDependency(dependencyID) else { continue }
            out.append(DependencyEntry(
                appendOrder: (out.map { $0.appendOrder }.max() ?? 0) + 1,
                dependencyID: entry.dependencyID,
                contentAddress: entry.contentAddress,
                revision: entry.revision,
                reason: entry.reason,
                recordedAt: entry.recordedAt))
        }
        return out
    }

    /// A settled file's carried bytes, read back and verified through its
    /// object. Legacy rows without an object fall back to their inline text.
    public struct CarriedFileContent: Equatable, Sendable {
        public let rootID: String
        public let relativePath: String
        public let contentSHA256: String
        public let objectID: String?
        public let settledAt: String
        public let content: Data
        public let status: String?
    }

    public func carriedFileContent(
        rootID: String, relativePath: String
    ) throws -> CarriedFileContent? {
        var digest = ""
        var objectID: String?
        var settledAt = ""
        var legacy = Data()
        var status: String?
        var indexedSize: Int64?
        var found = false

        let stmt = try prepare("""
        SELECT f.content_sha256, f.object_id, f.settled_at, f.content, e.status, e.size
        FROM file_contents f
        LEFT JOIN external_files e
          ON e.root_id=f.root_id AND e.relative_path=f.relative_path
        WHERE f.root_id=? AND f.relative_path=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        try bind(stmt, 2, relativePath)
        if try stepRowOrDone(stmt) {
            found = true
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            digest = text(0) ?? ""
            objectID = text(1)
            settledAt = text(2) ?? ""
            let bytes = Int(sqlite3_column_bytes(stmt, 3))
            if let base = sqlite3_column_blob(stmt, 3), bytes > 0 {
                legacy = Data(bytes: base, count: bytes)
            }
            status = text(4)
            indexedSize = sqlite3_column_type(stmt, 5) == SQLITE_NULL
                ? nil : sqlite3_column_int64(stmt, 5)
        }
        try reset(stmt)
        guard found else { return nil }

        func matchesIndexedDigest(_ data: Data) -> Bool {
            if NativeSHA256.hexDigest(data) == digest { return true }
            guard let indexedSize, indexedSize >= 0 else { return false }
            return NativeSHA256.hexDigest(
                Data("tail:\(indexedSize):".utf8) + data) == digest
        }

        let content: Data
        if let objectID, !objectID.isEmpty {
            content = try readObject(objectID)
            guard matchesIndexedDigest(content) else {
                throw DatabaseError.sql(
                    "carriedFileContent: stored object digest mismatch for \(rootID)/\(relativePath)")
            }
        } else if !legacy.isEmpty {
            content = legacy
            guard matchesIndexedDigest(content) else {
                throw DatabaseError.sql(
                    "carriedFileContent: legacy content digest mismatch for \(rootID)/\(relativePath)")
            }
        } else {
            // Index-only rows carry a metadata object describing whether the
            // digest covers the whole file or a bounded tail window. Never read
            // an arbitrarily large source merely to answer this content query.
            guard let indexedContent = try indexOnlySourceData(
                rootID: rootID, relativePath: relativePath,
                digest: digest, indexedSize: indexedSize,
                context: .contentQuery)
            else { return nil }
            content = indexedContent
        }
        return CarriedFileContent(
            rootID: rootID, relativePath: relativePath,
            contentSHA256: digest, objectID: objectID,
            settledAt: settledAt, content: content, status: status)
    }

    /// The transitive UPSTREAM dependency closure of a settlement: every
    /// settlement it depends on, directly (dependency_edges.from_settlement =
    /// seed) or through the chain, excluding the seed itself.
    ///
    /// `affectedClosure` and `transitiveDependents` only walk the DOWNSTREAM
    /// (dependents) direction, so this is the missing half required by IS
    /// admission: before a consumer trusts a settled value it must confirm the
    /// whole closure the value was derived from is still present and valid.
    /// Returns an empty array when the settlement has no dependencies.
    public func upstreamDependencyClosure(ofSettlement settlementID: String) throws -> [String] {
        let stmt = try prepare("""
        WITH RECURSIVE upstream(id) AS (
            SELECT d.to_settlement FROM dependency_edges d WHERE d.from_settlement=?
            UNION
            SELECT d.to_settlement FROM dependency_edges d JOIN upstream u ON d.from_settlement=u.id
        )
        SELECT id FROM upstream;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        var out: [String] = []
        while try stepRowOrDone(stmt) {
            guard let c = sqlite3_column_text(stmt, 0) else {
                throw DatabaseError.sql("upstreamDependencyClosure: NULL identifier")
            }
            out.append(String(cString: c))
        }
        return out
    }

    // MARK: - Legacy JSON graph migration

    /// Mirror of the app's persisted `ExecutionGraphDocument`. Decoded directly so
    /// the database layer stays independent of SwiftUI/app types.
    private struct LegacyGraphDocument: Codable {
        struct State: Codable {
            let id: String; let parentID: String?; let modelIdentity: String
            let createdAt: Date; var position: Int; var continuationID: String
            var nextInput: String; var anchor: String; var prefix: [String]
            var lifecycle: String; let checkpointIDs: [UUID]; let branchID: String?
        }
        struct Checkpoint: Codable {
            let id: UUID; let stateID: String; let modelIdentity: String; let position: Int
            let continuationID: String; let nextInput: String; let anchor: String
            let prefix: [String]; let createdAt: Date; let checksum: String
        }
        let contractVersion: String
        let representationID: String
        let states: [State]
        let checkpoints: [Checkpoint]
    }

    public struct LegacyImportOutcome: Equatable {
        public let statesImported: Int
        public let settlementsImported: Int
        public let contractVersion: String
    }

    /// Import a legacy JSON execution graph into SQLite inside ONE transaction,
    /// validate it field-by-field on read-back, then write a migration receipt.
    /// On any failure the transaction rolls back and the source file is untouched,
    /// so no half-written authority remains and nothing is double-written.
    @discardableResult
    public func importLegacyGraph(jsonData: Data, sourceLabel: String, contractVersion expected: String = "v1.0-amended") throws -> LegacyImportOutcome {
        let decoder = JSONDecoder()
        let doc: LegacyGraphDocument
        do { doc = try decoder.decode(LegacyGraphDocument.self, from: jsonData) }
        catch { throw DatabaseError.notADatabase("legacy graph decode failed: \(error)") }

        guard doc.contractVersion == expected else {
            throw DatabaseError.contractVersionMismatch(doc.contractVersion)
        }

        var outcome = LegacyImportOutcome(statesImported: 0, settlementsImported: 0, contractVersion: doc.contractVersion)

        var legacyStatesByID: [String: LegacyGraphDocument.State] = [:]
        for state in doc.states {
            guard legacyStatesByID.updateValue(state, forKey: state.id) == nil else {
                throw DatabaseError.migrationMismatch("duplicate legacy execution state: \(state.id)")
            }
        }
        func resolveLegacyBranch(_ stateID: String, visiting: Set<String> = []) throws -> String {
            guard !visiting.contains(stateID) else {
                throw DatabaseError.migrationMismatch("cycle in legacy execution graph at \(stateID)")
            }
            guard let state = legacyStatesByID[stateID] else {
                return try executionStateBranchID(stateID) ?? stateID
            }
            if let explicit = state.branchID?.trimmingCharacters(in: .whitespacesAndNewlines) {
                guard !explicit.isEmpty else {
                    throw DatabaseError.migrationMismatch("empty legacy branch ID: \(stateID)")
                }
                return explicit
            }
            if let parentID = state.parentID {
                if legacyStatesByID[parentID] != nil {
                    return try resolveLegacyBranch(parentID, visiting: visiting.union([stateID]))
                }
                return try executionStateBranchID(parentID) ?? parentID
            }
            return stateID
        }
        var legacyBranchIDs: [String: String] = [:]
        for state in doc.states {
            legacyBranchIDs[state.id] = try resolveLegacyBranch(state.id)
        }

        let enc = JSONEncoder()
        func jsonText(_ value: some Encodable) -> String {
            String(data: (try? enc.encode(value)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
        }
        try transaction {
            // Import the FULL representation so retiring the legacy JSON after a
            // validated hand-off is loss-free: next_input, prefix and checkpoint
            // links land in the same v2 columns `writeGraph` uses.
            for s in doc.states {
                try execBinding("""
                INSERT INTO execution_states(state_id, parent_id, model_identity, position, continuation_id, anchor, lifecycle, created_at, next_input, prefix_json, checkpoint_ids_json, client_identity_id, branch_id)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?);
                """) { stmt in
                    try bind(stmt, 1, s.id)
                    try bind(stmt, 2, s.parentID)
                    try bind(stmt, 3, s.modelIdentity)
                    try bind(stmt, 4, Int64(s.position))
                    try bind(stmt, 5, s.continuationID)
                    try bind(stmt, 6, s.anchor)
                    try bind(stmt, 7, s.lifecycle)
                    try bind(stmt, 8, Self.stamp( s.createdAt))
                    try bind(stmt, 9, s.nextInput)
                    try bind(stmt, 10, jsonText(s.prefix))
                    try bind(stmt, 11, jsonText(s.checkpointIDs.map { $0.uuidString }))
                    try bind(stmt, 12, Self.ownerNamespace)
                    try bind(stmt, 13, legacyBranchIDs[s.id])
                }
            }
            for c in doc.checkpoints {
                let canonical = (try? enc.encode(c.prefix)) ?? Data()
                let payloadObject = try ensureObject(canonical)
                try execBinding("""
                INSERT INTO settlements(settlement_id, state_id, schema_version, payload, payload_digest, signature, contract_version, settled_at, validation_status, payload_object_id)
                VALUES(?,?,?,?,?,?,?,?,?,?);
                """) { stmt in
                    try bind(stmt, 1, c.id.uuidString)
                    try bind(stmt, 2, c.stateID)
                    try bind(stmt, 3, doc.representationID)
                    try bind(stmt, 4, Data())
                    try bind(stmt, 5, c.checksum)
                    try bind(stmt, 6, String?.none)
                    try bind(stmt, 7, doc.contractVersion)
                    try bind(stmt, 8, Self.stamp( c.createdAt))
                    try bind(stmt, 9, "MIGRATED_LEGACY")
                    try bind(stmt, 10, payloadObject)
                }
                try recordSettlementValidityEventInTransaction(
                    settlementID: c.id.uuidString, validity: "valid", cause: nil,
                    at: Self.stamp(c.createdAt))
                _ = try appendIndexEntryInTransaction(
                    identity: "settlement:\(c.id.uuidString)", objectID: payloadObject)
                // Also land the checkpoint in the ES-owned checkpoints table so a
                // post-retirement readGraph() reproduces the graph, not only the
                // settlement receipts.
                try execBinding("""
                INSERT INTO checkpoints(checkpoint_id, state_id, model_identity, position, continuation_id, next_input, anchor, prefix_json, created_at, checksum)
                VALUES(?,?,?,?,?,?,?,?,?,?);
                """) { stmt in
                    try bind(stmt, 1, c.id.uuidString)
                    try bind(stmt, 2, c.stateID)
                    try bind(stmt, 3, c.modelIdentity)
                    try bind(stmt, 4, Int64(c.position))
                    try bind(stmt, 5, c.continuationID)
                    try bind(stmt, 6, c.nextInput)
                    try bind(stmt, 7, c.anchor)
                    try bind(stmt, 8, jsonText(c.prefix))
                    try bind(stmt, 9, Self.stamp( c.createdAt))
                    try bind(stmt, 10, c.checksum)
                }
            }

            // Read-back verification, field by field.
            try verifyReadBack(doc: doc, expectedBranchIDs: legacyBranchIDs)

            try execBinding("INSERT INTO migration_receipts(source_kind, source_digest, result, rows_imported, completed_at) VALUES(?,?,?,?,?);") { stmt in
                try bind(stmt, 1, "legacy_execution_graph")
                try bind(stmt, 2, sourceLabel)
                try bind(stmt, 3, "ok")
                try bind(stmt, 4, Int64(doc.states.count + doc.checkpoints.count))
                try bind(stmt, 5, Self.stamp( Date()))
            }
            outcome = LegacyImportOutcome(statesImported: doc.states.count,
                                          settlementsImported: doc.checkpoints.count,
                                          contractVersion: doc.contractVersion)
        }
        return outcome
    }

    private func verifyReadBack(
        doc: LegacyGraphDocument, expectedBranchIDs: [String: String]
    ) throws {
        let dec = JSONDecoder()
        for s in doc.states {
            let stmt = try prepare("SELECT position, continuation_id, anchor, lifecycle, next_input, prefix_json, checkpoint_ids_json, branch_id FROM execution_states WHERE state_id=?;")
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, s.id)
            guard try stepRowOrDone(stmt) else {
                throw DatabaseError.migrationMismatch("state not read back: \(s.id)")
            }
            let pos = Int(sqlite3_column_int64(stmt, 0))
            let cont = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let anchor = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            let nextInput = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
            let prefixText = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? "[]"
            let cpText = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? "[]"
            let branchID = sqlite3_column_text(stmt, 7).map { String(cString: $0) } ?? ""
            let prefixRead = try dec.decode([String].self, from: Data(prefixText.utf8))
            let cpStrings = try dec.decode([String].self, from: Data(cpText.utf8))
            let cpRead = try cpStrings.map { value -> UUID in
                guard let id = UUID(uuidString: value) else {
                    throw DatabaseError.migrationMismatch(
                        "invalid checkpoint UUID in state \(s.id): \(value)")
                }
                return id
            }
            guard pos == s.position, cont == s.continuationID, anchor == s.anchor,
                  nextInput == s.nextInput, prefixRead == s.prefix,
                  cpRead == s.checkpointIDs, branchID == expectedBranchIDs[s.id] else {
                throw DatabaseError.migrationMismatch("state field drift: \(s.id)")
            }
        }
        // Checkpoints must also be present in the ES-owned table for a loss-free
        // post-retirement graph read, not only as settlement receipts.
        for c in doc.checkpoints {
            let stmt = try prepare("SELECT checksum, state_id, prefix_json FROM checkpoints WHERE checkpoint_id=?;")
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, c.id.uuidString)
            guard try stepRowOrDone(stmt) else {
                throw DatabaseError.migrationMismatch("checkpoint not read back: \(c.id)")
            }
            let sum = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let state = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let prefixText = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "[]"
            let prefixRead = try dec.decode([String].self, from: Data(prefixText.utf8))
            guard sum == c.checksum, state == c.stateID, prefixRead == c.prefix else {
                throw DatabaseError.migrationMismatch("checkpoint field drift: \(c.id)")
            }
        }
        for c in doc.checkpoints {
            let stmt = try prepare("SELECT payload_digest, state_id FROM settlements WHERE settlement_id=?;")
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, c.id.uuidString)
            guard try stepRowOrDone(stmt) else {
                throw DatabaseError.migrationMismatch("settlement not read back: \(c.id)")
            }
            let digest = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let state = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            guard digest == c.checksum, state == c.stateID else {
                throw DatabaseError.migrationMismatch("settlement field drift: \(c.id)")
            }
        }
    }

    // MARK: - Authoritative graph round-trip (ES read/write authority)

    /// A full execution state, including the representation fields (nextInput,
    /// prefix, checkpoint links) needed to rebuild the app's live graph from
    /// SQLite alone. This is the read-authority shape.
    public struct GraphState {
        public let id: String
        public let parentID: String?
        public let modelIdentity: String
        public let createdAt: Date
        public let position: Int
        public let continuationID: String
        public let nextInput: String
        public let anchor: String
        public let prefix: [String]
        public let lifecycle: String
        public let checkpointIDs: [UUID]
        public let branchID: String?
        public init(id: String, parentID: String?, modelIdentity: String, createdAt: Date,
                    position: Int, continuationID: String, nextInput: String, anchor: String,
                    prefix: [String], lifecycle: String, checkpointIDs: [UUID],
                    branchID: String? = nil) {
            self.id = id; self.parentID = parentID; self.modelIdentity = modelIdentity
            self.createdAt = createdAt; self.position = position
            self.continuationID = continuationID; self.nextInput = nextInput
            self.anchor = anchor; self.prefix = prefix; self.lifecycle = lifecycle
            self.checkpointIDs = checkpointIDs
            self.branchID = branchID
        }
    }

    /// A durable checkpoint (representation closure) of a state.
    public struct GraphCheckpoint {
        public let id: UUID
        public let stateID: String
        public let modelIdentity: String
        public let position: Int
        public let continuationID: String
        public let nextInput: String
        public let anchor: String
        public let prefix: [String]
        public let createdAt: Date
        public let checksum: String
        public init(id: UUID, stateID: String, modelIdentity: String, position: Int,
                    continuationID: String, nextInput: String, anchor: String,
                    prefix: [String], createdAt: Date, checksum: String) {
            self.id = id; self.stateID = stateID; self.modelIdentity = modelIdentity
            self.position = position; self.continuationID = continuationID
            self.nextInput = nextInput; self.anchor = anchor; self.prefix = prefix
            self.createdAt = createdAt; self.checksum = checksum
        }
    }

    /// Rewrite the live execution graph (states + checkpoints) into the
    /// authoritative store inside ONE transaction. Settlements are NEVER touched —
    /// they belong to the native settlement gate. States that are still referenced
    /// by a settlement are kept (no cascade into IS); genuinely-removed states are
    /// deleted only when nothing references them. Idempotent and crash-safe: a
    /// failure rolls the whole transaction back and leaves the prior graph intact.
    public func writeGraph(states: [GraphState], checkpoints: [GraphCheckpoint]) throws {
        let enc = JSONEncoder()
        let dec = JSONDecoder()
        try transaction {
            var stateByID: [String: GraphState] = [:]
            for state in states {
                guard stateByID.updateValue(state, forKey: state.id) == nil else {
                    throw DatabaseError.sql("writeGraph: duplicate state ID \(state.id)")
                }
            }
            func resolveGraphBranch(_ stateID: String, visiting: Set<String> = []) throws -> String {
                guard !visiting.contains(stateID) else {
                    throw DatabaseError.sql("writeGraph: execution graph cycle at \(stateID)")
                }
                guard let state = stateByID[stateID] else {
                    return try executionStateBranchID(stateID) ?? stateID
                }
                if let explicit = state.branchID?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    guard !explicit.isEmpty else {
                        throw DatabaseError.sql("writeGraph: empty branch ID for state \(stateID)")
                    }
                    return explicit
                }
                if let parentID = state.parentID {
                    return try resolveGraphBranch(parentID, visiting: visiting.union([stateID]))
                }
                return stateID
            }
            var resolvedBranchIDs: [String: String] = [:]
            for state in states {
                resolvedBranchIDs[state.id] = try resolveGraphBranch(state.id)
            }
            // Upsert every incoming state with the full representation.
            for st in states {
                let prefixJSON = String(data: (try? enc.encode(st.prefix)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
                let cpJSON = String(data: (try? enc.encode(st.checkpointIDs.map { $0.uuidString })) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
                let changed = try execBinding("""
                INSERT INTO execution_states(state_id, parent_id, model_identity, position, continuation_id, anchor, lifecycle, created_at, next_input, prefix_json, checkpoint_ids_json, graph_managed, client_identity_id, branch_id)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,1,?,?)
                ON CONFLICT(state_id) DO UPDATE SET
                    parent_id=excluded.parent_id, model_identity=excluded.model_identity, position=excluded.position,
                    continuation_id=excluded.continuation_id, anchor=excluded.anchor, lifecycle=excluded.lifecycle,
                    created_at=excluded.created_at, next_input=excluded.next_input,
                    prefix_json=excluded.prefix_json, checkpoint_ids_json=excluded.checkpoint_ids_json,
                    graph_managed=1,
                    client_identity_id=COALESCE(execution_states.client_identity_id, excluded.client_identity_id),
                    branch_id=COALESCE(execution_states.branch_id, excluded.branch_id)
                WHERE (execution_states.client_identity_id IS NULL
                       OR execution_states.client_identity_id=excluded.client_identity_id)
                  AND (execution_states.branch_id IS NULL
                       OR execution_states.branch_id=excluded.branch_id);
                """) { stmt in
                    try bind(stmt, 1, st.id)
                    try bind(stmt, 2, st.parentID)
                    try bind(stmt, 3, st.modelIdentity)
                    try bind(stmt, 4, Int64(st.position))
                    try bind(stmt, 5, st.continuationID)
                    try bind(stmt, 6, st.anchor)
                    try bind(stmt, 7, st.lifecycle)
                    try bind(stmt, 8, Self.stamp( st.createdAt))
                    try bind(stmt, 9, st.nextInput)
                    try bind(stmt, 10, prefixJSON ?? "[]")
                    try bind(stmt, 11, cpJSON)
                    try bind(stmt, 12, Self.ownerNamespace)
                    try bind(stmt, 13, resolvedBranchIDs[st.id])
                }
                guard changed == 1 else {
                    if let existingNamespace = try executionStateClientIdentityID(st.id),
                       existingNamespace != Self.ownerNamespace {
                        throw DatabaseError.sql(
                            "writeGraph: refusing cross-namespace upsert for state \(st.id) owned by \(existingNamespace)")
                    }
                    let existingBranch = try executionStateBranchID(st.id) ?? "unknown"
                    throw DatabaseError.sql(
                        "writeGraph: state \(st.id) conflicts with ES branch \(existingBranch)")
                }
            }
            // Reconcile removals: delete states absent from the incoming set, but
            // only those not referenced by any settlement (protect IS authority).
            let keep = Set(states.map { $0.id })
            let existing = try fetchColumn(
                "SELECT state_id FROM execution_states "
                    + "WHERE graph_managed=1 AND client_identity_id='owner';")
            for sid in existing where !keep.contains(sid) {
                let ref = try isReferencedBySettlement(sid)
                if !ref {
                    try execBinding("DELETE FROM execution_states WHERE state_id=?;") { try bind($0, 1, sid) }
                }
            }
            // Checkpoints own table (no FK): rebuild it wholesale for the kept set.
            try rawExec( "DELETE FROM checkpoints;")
            for cp in checkpoints {
                let prefixJSON = String(data: (try? enc.encode(cp.prefix)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
                try execBinding("""
                INSERT INTO checkpoints(checkpoint_id, state_id, model_identity, position, continuation_id, next_input, anchor, prefix_json, created_at, checksum)
                VALUES(?,?,?,?,?,?,?,?,?,?);
                """) { stmt in
                    try bind(stmt, 1, cp.id.uuidString)
                    try bind(stmt, 2, cp.stateID)
                    try bind(stmt, 3, cp.modelIdentity)
                    try bind(stmt, 4, Int64(cp.position))
                    try bind(stmt, 5, cp.continuationID)
                    try bind(stmt, 6, cp.nextInput)
                    try bind(stmt, 7, cp.anchor)
                    try bind(stmt, 8, prefixJSON)
                    try bind(stmt, 9, Self.stamp( cp.createdAt))
                    try bind(stmt, 10, cp.checksum)
                }
            }
            _ = dec // decoder used on read side only; silence unused in write path
        }
    }

    /// Rebuild the live execution graph (states + checkpoints) from the
    /// authoritative store. This is the read path that makes SQLite, not JSON,
    /// the source of truth for the app on open.
    public func readGraph() throws -> (states: [GraphState], checkpoints: [GraphCheckpoint]) {
        let enc = JSONEncoder()
        let dec = JSONDecoder()
        _ = enc
        var states: [GraphState] = []
        let sstmt = try prepare("""
        SELECT state_id, parent_id, model_identity, created_at, position, continuation_id,
               anchor, lifecycle, next_input, prefix_json, checkpoint_ids_json, branch_id
        FROM execution_states
        WHERE client_identity_id='owner'
        ORDER BY created_at, state_id;
        """)
        defer { sqlite3_finalize(sstmt) }
        func txt(_ stmt: OpaquePointer, _ i: Int32) -> String {
            sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
        }
        func opt(_ stmt: OpaquePointer, _ i: Int32) -> String? {
            sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : txt(stmt, i)
        }
        while try stepRowOrDone(sstmt) {
            let stateID = txt(sstmt, 0)
            let lifecycle = txt(sstmt, 7)
            guard Self.isValidExecutionLifecycle(lifecycle) else {
                throw DatabaseError.invalidExecutionLifecycle(lifecycle)
            }
            let prefixJSON = txt(sstmt, 9)
            let checkpointJSON = txt(sstmt, 10)
            // These columns are authoritative serialized state. An empty,
            // NULL, or malformed value is corruption; never reconstruct an
            // apparently complete graph by silently substituting empty arrays.
            let prefix = try dec.decode([String].self, from: Data(prefixJSON.utf8))
            let checkpointStrings = try dec.decode(
                [String].self, from: Data(checkpointJSON.utf8))
            let checkpointIDs = try checkpointStrings.map { value -> UUID in
                guard let id = UUID(uuidString: value) else {
                    throw DatabaseError.sql(
                        "readGraph: invalid checkpoint UUID '\(value)' for state \(stateID)")
                }
                return id
            }
            guard let created = parseISO8601(txt(sstmt, 3)) else {
                throw DatabaseError.sql("readGraph: invalid created_at for state \(stateID)")
            }
            states.append(GraphState(
                id: stateID, parentID: opt(sstmt, 1), modelIdentity: txt(sstmt, 2),
                createdAt: created, position: Int(sqlite3_column_int64(sstmt, 4)),
                continuationID: txt(sstmt, 5), nextInput: txt(sstmt, 8),
                anchor: txt(sstmt, 6), prefix: prefix, lifecycle: lifecycle,
                checkpointIDs: checkpointIDs, branchID: opt(sstmt, 11)))
        }
        var cps: [GraphCheckpoint] = []
        let cstmt = try prepare("""
        SELECT checkpoint_id, state_id, model_identity, position, continuation_id,
               next_input, anchor, prefix_json, created_at, checksum
        FROM checkpoints c
        WHERE EXISTS (
            SELECT 1 FROM execution_states e
            WHERE e.state_id=c.state_id AND e.client_identity_id='owner')
        ORDER BY created_at;
        """)
        defer { sqlite3_finalize(cstmt) }
        while try stepRowOrDone(cstmt) {
            let checkpointIDText = txt(cstmt, 0)
            guard let uuid = UUID(uuidString: checkpointIDText) else {
                throw DatabaseError.sql(
                    "readGraph: invalid checkpoint identifier '\(checkpointIDText)'")
            }
            let prefix = try dec.decode([String].self, from: Data(txt(cstmt, 7).utf8))
            guard let created = parseISO8601(txt(cstmt, 8)) else {
                throw DatabaseError.sql(
                    "readGraph: invalid created_at for checkpoint \(checkpointIDText)")
            }
            cps.append(GraphCheckpoint(
                id: uuid, stateID: txt(cstmt, 1), modelIdentity: txt(cstmt, 2),
                position: Int(sqlite3_column_int64(cstmt, 3)), continuationID: txt(cstmt, 4),
                nextInput: txt(cstmt, 5), anchor: txt(cstmt, 6), prefix: prefix,
                createdAt: created, checksum: txt(cstmt, 9)))
        }
        return (states, cps)
    }

    public func hasExecutionStates() throws -> Bool {
        let stmt = try prepare(
            "SELECT COUNT(*) FROM execution_states WHERE client_identity_id='owner';")
        defer { sqlite3_finalize(stmt) }
        guard try stepRowOrDone(stmt) else { return false }
        return sqlite3_column_int64(stmt, 0) > 0
    }

    /// A durable settlement (IS) read back for the app's UI projection. Excludes
    /// `MIGRATED_LEGACY` rows (legacy checkpoints imported into the settlement
    /// table by the v1 path) so they never surface as live receipts.
    public struct SettlementReceiptRow {
        public let id: UUID
        public let stateID: String
        public let schemaVersion: String
        public let payload: Data
        public let payloadDigest: String
        public let settledAt: Date
    }

    public func readSettlementReceipts() throws -> [SettlementReceiptRow] {
        let stmt = try prepare("""
        SELECT settlement_id, state_id, schema_version, payload, payload_digest, settled_at,
               payload_object_id
        FROM settlements
        WHERE (validation_status IS NULL
           OR validation_status NOT IN ('MIGRATED_LEGACY','IS_RETRIEVAL'))
          AND (state_id IS NULL OR EXISTS (
              SELECT 1 FROM execution_states e
              WHERE e.state_id=settlements.state_id
                AND e.client_identity_id='owner'))
        ORDER BY settled_at, settlement_id;
        """)
        defer { sqlite3_finalize(stmt) }
        func t(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
        var out: [SettlementReceiptRow] = []
        while try stepRowOrDone(stmt) {
            guard let uuid = UUID(uuidString: t(0)) else {
                throw DatabaseError.sql("readSettlementReceipts: invalid settlement UUID '\(t(0))'")
            }
            let objectID = t(6)
            let payload: Data
            if !objectID.isEmpty {
                payload = try readObject(objectID)
            } else {
                let bytes = Int(sqlite3_column_bytes(stmt, 3))
                if let base = sqlite3_column_blob(stmt, 3), bytes > 0 {
                    payload = Data(bytes: base, count: bytes)
                } else { payload = Data() }
            }
            guard NativeSHA256.hexDigest(payload) == t(4) else {
                throw DatabaseError.sql(
                    "readSettlementReceipts: payload digest mismatch for \(uuid)")
            }
            guard let settledAt = parseISO8601(t(5)) else {
                throw DatabaseError.sql(
                    "readSettlementReceipts: invalid settled_at for \(uuid)")
            }
            out.append(SettlementReceiptRow(
                id: uuid, stateID: t(1), schemaVersion: t(2), payload: payload,
                payloadDigest: t(4), settledAt: settledAt))
        }
        return out
    }

    private func fetchColumn(_ sql: String) throws -> [String] {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while try stepRowOrDone(stmt) {
            if let c = sqlite3_column_text(stmt, 0) { out.append(String(cString: c)) }
        }
        return out
    }

    private func isReferencedBySettlement(_ stateID: String) throws -> Bool {
        let stmt = try prepare("SELECT 1 FROM settlements WHERE state_id=? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        return try stepRowOrDone(stmt)
    }

    /// Lossless timestamp codec for the authoritative store. A stored timestamp
    /// must not lose sub-second precision, or a graph rebuilt via `readGraph()`
    /// would drift from the live in-memory document (the durable-persist
    /// contract). Persist `timeIntervalSinceReferenceDate` — the exact value
    /// `Date.==` compares — as a 17-significant-digit string and reconstruct via
    /// `Date(timeIntervalSinceReferenceDate:)`, so the round-trip is bit-identical.
    /// 1970-relative seconds are NOT safe: the constant epoch offset is not
    /// bit-exact for ~1.7e9 values, so equal 1970 seconds can hide unequal
    /// reference bits and `Date ==` fails. ISO-8601 rows still parse, so existing
    /// databases keep loading.
    static func stamp(_ date: Date) -> String {
        String(format: "%.17g", date.timeIntervalSinceReferenceDate)
    }

    func parseISO8601(_ text: String) -> Date? {
        if let t = Double(text) { return Date(timeIntervalSinceReferenceDate: t) }
        return ISO8601DateFormatter().date(from: text)
    }
}
