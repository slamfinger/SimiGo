import Foundation
import CSQLite

extension ESISDatabase {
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
                    try bind(stmt, 10, prefixJSON)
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
        /// False when the stored bytes no longer match the recorded digest.
        /// The row is still returned (R-42); callers log the drift.
        public let payloadDigestMatches: Bool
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
            // readObject verifies the bytes against their content address; a
            // recorded-digest drift is a revised result, not a missing one (R-42).
            guard let settledAt = parseISO8601(t(5)) else {
                throw DatabaseError.sql(
                    "readSettlementReceipts: invalid settled_at for \(uuid)")
            }
            out.append(SettlementReceiptRow(
                id: uuid, stateID: t(1), schemaVersion: t(2), payload: payload,
                payloadDigest: t(4),
                payloadDigestMatches: NativeSHA256.hexDigest(payload) == t(4),
                settledAt: settledAt))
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
