import Foundation
import CSQLite

extension ESISDatabase {
    // MARK: - Chat session ↔ ES link

    /// Caller owns the transaction when this helper is part of a larger write.
    func insertChatSessionLink(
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

    /// The question this session stored last. A title/suggestion call re-sends
    /// it verbatim beside the conversation, which is what separates that call
    /// from a real turn whose leading system prompt simply changed. Internal
    /// rows are this process's own digest prompts, not anything the client
    /// asked, so they are excluded.
    public func latestUserQuestionText(sessionID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT o.content FROM chat_messages m
        JOIN is_objects o ON o.object_id = m.content_object_id
        WHERE m.session_id=? AND m.role='user' AND m.source_kind='local'
          AND m.turn_state != 'internal'
        ORDER BY m.id DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        guard try stepRowOrDone(stmt) else { return nil }
        let bytes = sqlite3_column_blob(stmt, 0)
        let count = Int(sqlite3_column_bytes(stmt, 0))
        guard let bytes, count > 0 else { return "" }
        return String(decoding: Data(bytes: bytes, count: count), as: UTF8.self)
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
    public func execStateTokenizerIdentity(_ stateID: String) throws -> String? {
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
}
