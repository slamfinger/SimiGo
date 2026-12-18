import Foundation
import CSQLite

/// Chat-turn persistence (Information Space): eligibility/state types, append,
/// commit, close, no-reply, stranded sweep and the chat-message insert. Split
/// verbatim from ESISInfoSpace.swift along its existing MARK sections; no
/// logic change.

extension ESISDatabase {
    // MARK: - Conversation Persistence (Information Space: a conversation is information)

    /// Semantic standing of a chat turn. `ordinary` is the user's conversation;
    /// `internalOperation` is client bookkeeping (rollout analysis, title
    /// generation, memory extraction) that is kept as a record but never
    /// becomes a retrieval source or a settled result. Arriving on a wire is
    /// not what grants ordinary standing — the request declares it.
    public enum ChatTurnEligibility: String, Sendable {
        case ordinary
        case internalOperation = "internal"

        /// Bookkeeping requests ask what this text says, not what the space holds, so
        /// context is not assembled (no retrieval, injection, settlement, or turn
        /// recording); the supplied text is answered directly.
        ///
        /// Only the HTTP chat path reads this property. Import paths
        /// (`ExternalTurnSink`, `MultiFormatCollection`) use same-named standing only
        /// for audit archive and write straight to the DB, bypassing context assembly.
        public var skipsContextAssembly: Bool { self == .internalOperation }
    }

    /// Who produced a chat line. Local turns are the app's own conversation;
    /// external turns arrived through an upstream provider and keep that
    /// provenance for as long as the row exists.
    public enum ChatTurnSource: String, Sendable {
        case local
        case external
    }

    /// The standings a line can hold, as stored in `turn_state`. They are
    /// distinct questions: in flight (`pending`), externally recorded
    /// (`recorded`), ended without completion
    /// (`failed`/`cancelled`/`detached`/`abandoned`), internal bookkeeping
    /// (`internal`), and verified/retrievable (`committed`; ordinary retrieval reads
    /// `committed` rows only, further narrowed by request scope).
    public enum ChatTurnState: String, Sendable {
        /// Local input whose own request is still in flight.
        case pending
        /// Persisted with provenance, not yet verified: recorded only.
        case recorded
        /// Verified/settled; eligible for ordinary retrieval.
        case committed
        /// The request ended before the turn completed; never retrieval eligible.
        case failed
        /// The request was cancelled before the turn completed; never retrieval eligible.
        case cancelled
        /// The client detached while generation continued; never retrieval eligible.
        case detached
        /// The process holding the request ended while the turn was in flight, so
        /// no outcome is known. Written only by the launch sweep
        /// (`closeStrandedPendingTurns`); never retrieval eligible.
        case abandoned
        /// Client bookkeeping kept as a record, never ordinary memory.
        case internalOperation = "internal"
    }

    /// Terminal standing for a local request that did not complete.
    public enum ChatTurnTerminal: String, Sendable {
        case failed
        case cancelled
        case detached
    }

    /// Chat write set to commit with an authoritative model settlement.
    public struct ChatTurnCommit: Sendable {
        public let sessionID: String
        public let userMessageID: Int64
        public let assistantText: String
        public let model: String?
        public let createdAt: Date
        public let eligibility: ChatTurnEligibility
        /// Ledger request id shared by this turn's user and assistant rows.
        /// nil keeps the historical unpaired shape (no digest-source join).
        public let requestID: String?

        public init(sessionID: String, userMessageID: Int64, assistantText: String,
                    model: String?, createdAt: Date,
                    eligibility: ChatTurnEligibility = .ordinary,
                    requestID: String? = nil) {
            self.sessionID = sessionID
            self.userMessageID = userMessageID
            self.assistantText = assistantText
            self.model = model
            self.createdAt = createdAt
            self.eligibility = eligibility
            self.requestID = requestID
        }
    }

    /// Append one conversation line. An ordinary user row starts `pending`
    /// and belongs to the request that receives its row id. A retry is another
    /// request, even when its text is byte-identical: sharing a pending row would
    /// let one request's cancellation terminalize another request's turn.
    /// `commitChatTurn` promotes only the row held by its own request.
    /// Other roles are written at completion, so they are eligible at once.
    /// Internal-operation rows are written `internal` and stay there.
    ///
    /// Ordinary user turns always receive a fresh row id. Identical internal
    /// bookkeeping rows may be reused because they never enter ordinary history.
    @discardableResult
    public func appendChatMessage(
        sessionID: String, role: String, content: String, model: String?, createdAt: Date,
        eligibility: ChatTurnEligibility = .ordinary, requestID: String? = nil
    ) throws -> Int64 {
        let data = Data(content.utf8)
        let digest = NativeSHA256.hexDigest(data)
        let state = role == "user"
            ? Self.pendingState(for: eligibility) : Self.completedState(for: eligibility)
        if role == "user", eligibility == .internalOperation,
            let existing = try lastUserMessage(sessionID: sessionID),
            existing.digest == digest,
            existing.state == ChatTurnEligibility.internalOperation.rawValue {
            return existing.messageID
        }
        return try transactionResult {
            try insertChatMessage(
                sessionID: sessionID, role: role, data: data, digest: digest,
                model: model, createdAt: createdAt, state: state, requestID: requestID)
        }
    }

    private static func pendingState(for eligibility: ChatTurnEligibility) -> String {
        eligibility == .internalOperation
            ? eligibility.rawValue : ChatTurnState.pending.rawValue
    }

    private static func completedState(for eligibility: ChatTurnEligibility) -> String {
        eligibility == .internalOperation
            ? eligibility.rawValue : ChatTurnState.committed.rawValue
    }

    /// Commit this turn: store the reply and promote the user row that started
    /// the turn in one transaction, so a reader never sees the answer without
    /// the question it answers, nor the question before the turn is done.
    @discardableResult
    public func commitChatTurn(
        sessionID: String, userMessageID: Int64, assistantText: String,
        model: String?, createdAt: Date,
        eligibility: ChatTurnEligibility = .ordinary, requestID: String? = nil
    ) throws -> Int64 {
        try transactionResult {
            try insertChatTurnRows(.init(
                sessionID: sessionID, userMessageID: userMessageID,
                assistantText: assistantText, model: model, createdAt: createdAt,
                eligibility: eligibility, requestID: requestID))
        }
    }

    /// The round a tool loop is continuing: this session's last local question
    /// row that carries the same question, already has an answer row of its own,
    /// and has not settled yet. A round stays open until its answer reaches the
    /// ledger, and the next request that repeats the question continues it —
    /// whether or not the client marked the request as a continuation. Adopting
    /// that row and its request id is what keeps one pair per round instead of
    /// one pair per leg.
    ///
    /// The answer-row condition keeps *concurrent* duplicates apart: seven copies
    /// of one question arriving together each stay their own request, because
    /// that is what the dedup accounting counts. Only a leg that follows a leg
    /// adopts.
    public func openRoundRow(
        sessionID: String, question: String
    ) throws -> (userMessageID: Int64, requestID: String?)? {
        let stmt = try prepare("""
        SELECT id, request_id FROM chat_messages
        WHERE session_id=? AND role='user' AND source_kind='local'
          AND turn_state IN ('pending','committed') AND content_sha256=?
          AND request_id IS NOT NULL
          AND EXISTS (
            SELECT 1 FROM chat_messages a
            WHERE a.session_id=chat_messages.session_id
              AND a.role='assistant'
              AND a.request_id=chat_messages.request_id)
          AND NOT EXISTS (
            SELECT 1 FROM chat_turn_ledger l
            WHERE l.session_id=chat_messages.session_id
              AND l.request_id=chat_messages.request_id)
        ORDER BY id DESC LIMIT 1;
        """)
        do {
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, NativeSHA256.hexDigest(Data(question.utf8)))
            guard try stepRowOrDone(stmt) else { return nil }
            return (
                sqlite3_column_int64(stmt, 0),
                sqlite3_column_text(stmt, 1).map { String(cString: $0) })
        }
    }

    /// Caller owns the transaction.
    @discardableResult
    func insertChatTurnRows(_ write: ChatTurnCommit) throws -> Int64 {
        let data = Data(write.assistantText.utf8)
        let digest = NativeSHA256.hexDigest(data)
        // A tool loop re-sends the round's question once per leg, and every leg
        // settles under the same request id. The round owns one pair: a later
        // leg rewrites the answer already written instead of appending a second
        // pair. A leg that only asked for a tool carries no text and leaves the
        // written trail alone.
        if let requestID = write.requestID,
            let existing = try chatMessageID(
                sessionID: write.sessionID, role: "assistant", requestID: requestID) {
            if !data.isEmpty {
                let objectID = try ensureObject(data)
                try execBinding("""
                UPDATE chat_messages
                SET content_sha256=?, content_object_id=?, model=COALESCE(?, model)
                WHERE id=?;
                """) { stmt in
                    try bind(stmt, 1, digest)
                    try bind(stmt, 2, objectID)
                    try bind(stmt, 3, write.model)
                    try bind(stmt, 4, existing)
                }
                // Append-only index, same rule as a corrected body: the newest
                // entry is the text this row now holds.
                _ = try appendIndexEntryTx(
                    identity: "chat:\(write.sessionID)/\(existing)", objectID: objectID)
            }
            try promoteChatUserRow(write)
            return existing
        }
        let assistantID = try insertChatMessage(
            sessionID: write.sessionID, role: "assistant", data: data, digest: digest,
            model: write.model, createdAt: write.createdAt,
            state: Self.completedState(for: write.eligibility),
            requestID: write.requestID)
        try promoteChatUserRow(write)
        return assistantID
    }

    private func chatMessageID(
        sessionID: String, role: String, requestID: String
    ) throws -> Int64? {
        let stmt = try prepare("""
        SELECT id FROM chat_messages
        WHERE session_id=? AND role=? AND request_id=? ORDER BY id DESC LIMIT 1;
        """)
        do {
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, role)
            try bind(stmt, 3, requestID)
            guard try stepRowOrDone(stmt) else { return nil }
            return sqlite3_column_int64(stmt, 0)
        }
    }

    /// Promote the question row a finished turn answers. Idempotent: an earlier
    /// leg of the same round already promoted it.
    private func promoteChatUserRow(_ write: ChatTurnCommit) throws {
        if write.eligibility == .ordinary {
            guard write.userMessageID > 0 else {
                throw DatabaseError.sql(
                    "commitChatTurn: ordinary turn requires a pending local user row")
            }
            let promotedRows = try execBinding("""
            UPDATE chat_messages SET turn_state='committed'
            WHERE id=? AND session_id=? AND role='user'
              AND source_kind='local' AND turn_state IN ('pending','committed');
            """) { stmt in
                try bind(stmt, 1, write.userMessageID)
                try bind(stmt, 2, write.sessionID)
            }
            guard promotedRows == 1 else {
                throw DatabaseError.sql(
                    "commitChatTurn: expected one pending local user row; updated \(promotedRows)")
            }
        }
    }

    /// Close an uncompleted local user row without promoting it into retrieval
    /// history. This is idempotent and touches only the exact pending user row.
    @discardableResult
    public func closePendingChatTurn(
        sessionID: String,
        userMessageID: Int64,
        terminal: ChatTurnTerminal
    ) throws -> Bool {
        guard userMessageID > 0 else { return false }
        return try transactionResult {
            let changed = try execBinding("""
            UPDATE chat_messages SET turn_state=?
            WHERE id=? AND session_id=? AND role='user' AND source_kind='local'
              AND turn_state='pending';
            """) { stmt in
                try bind(stmt, 1, terminal.rawValue)
                try bind(stmt, 2, userMessageID)
                try bind(stmt, 3, sessionID)
            }
            return changed == 1
        }
    }

    /// Record a round the client asked for and got nothing back from.
    ///
    /// Cause is deliberately NOT a parameter. A skipped retry, a cancelled
    /// generation and a detached client all end the same way for the ledger:
    /// no reply. Splitting the cause here would only invite later code to
    /// treat one of them as an answer; the client's own user-row state
    /// (`cancelled` / `detached` / `failed`) keeps the diagnostic detail.
    ///
    /// What is written is the round, now rather than whenever a retry happens
    /// to arrive: an EMPTY assistant row pairs the question (the ledger's
    /// source queries join on that pair — without it the round would look like
    /// a phantom and wedge the digest anchor guard shut), the ledger advances,
    /// and the digest for that turn is the empty string. Empty is the correct
    /// stand-in: nothing happened, so there is nothing to summarise, and the
    /// renderer emits no slot for it. Nothing is settled — a round with no
    /// reply answers no demand, so it can never be served later as a reusable
    /// result; a repeat of that question must be inferred again.
    ///
    /// Idempotent: returns nil once an assistant row exists for this request,
    /// or once the ledger already owns it.
    @discardableResult
    public func recordNoReplyTurn(
        sessionID: String,
        userMessageID: Int64,
        requestID: String,
        question: String,
        model: String?,
        at: Date = Date()
    ) throws -> Int? {
        let existing = try prepare("""
        SELECT COUNT(*) FROM chat_messages
         WHERE session_id=? AND request_id=? AND role='assistant';
        """)
        defer { sqlite3_finalize(existing) }
        try bind(existing, 1, sessionID)
        try bind(existing, 2, requestID)
        guard try stepRowOrDone(existing),
              Int(sqlite3_column_int64(existing, 0)) == 0 else { return nil }

        // Written directly, not through `insertChatTurnRows`: that one promotes
        // the user row, and this round's user row is already terminal — the
        // absence of a reply is what it recorded.
        let empty = Data()
        let answerID = try transactionResult {
            try insertChatMessage(
                sessionID: sessionID, role: "assistant", data: empty,
                digest: NativeSHA256.hexDigest(empty), model: model,
                createdAt: at, state: Self.completedState(for: .ordinary),
                requestID: requestID)
        }
        // The pair exists, so this reuses the live-turn ledger entrance: it
        // allocates the turn now, or folds this into an identical round it
        // already owns.
        let decision = try settleLiveTurn(
            sessionID: sessionID, requestID: requestID, question: question,
            answer: "", declaredAux: false, transcriptAuxiliary: false, at: at)
        guard decision.schedulesDigest, let turnIndex = decision.turnIndex
        else { return nil }
        _ = try recordTurnDigest(
            sessionID: sessionID, turnIndex: turnIndex,
            questionMessageID: userMessageID, answerMessageID: answerID,
            digest: "", keywords: "", model: model, createdAt: at,
            expectedQuestionSHA256: TurnDigestText.sourceSHA256(question),
            expectedAnswerSHA256: TurnDigestText.sourceSHA256(""),
            allowEmptyDigest: true)
        return turnIndex
    }

    /// Close the rows no live request can ever finish.
    ///
    /// A `pending` row is created and terminalized by one handler of one process.
    /// If that process ends first — quit, crash, suspend — the row keeps saying
    /// "this request is still in flight" for the rest of the database's life.
    /// Ordinary retries always create their own row and cannot adopt this one.
    /// Every row written before this process started therefore belongs to a
    /// request that has already ended; the outcome is unknown, so it is not
    /// promoted (never `committed`) and not attributed to a cause it did not have
    /// (`failed`/`cancelled`/`detached`).
    ///
    /// Bounded to rows strictly older than `launchedAt`, so calling this from a
    /// launch path cannot touch a turn this process is serving. Idempotent.
    ///
    /// Boundary: the database is assumed to have one serving process. Two live
    /// processes sharing it would let the later launch abandon the earlier one's
    /// in-flight rows.
    @discardableResult
    public func closeStrandedPendingTurns(launchedAt: Date) throws -> Int {
        try transactionResult {
            try execBinding("""
            UPDATE chat_messages SET turn_state=?
            WHERE role='user' AND source_kind='local' AND turn_state='pending'
              AND CAST(created_at AS REAL) < CAST(? AS REAL);
            """) { stmt in
                try bind(stmt, 1, ChatTurnState.abandoned.rawValue)
                try bind(stmt, 2, Self.stamp(launchedAt))
            }
        }
    }

    func insertChatMessage(
        sessionID: String, role: String, data: Data, digest: String,
        model: String?, createdAt: Date, state: String,
        sourceKind: ChatTurnSource = .local, sourceProvider: String? = nil,
        requestID: String? = nil
    ) throws -> Int64 {
        let objectID = try ensureObject(data)
        try execBinding("""
        INSERT INTO chat_messages(
            session_id, role, content, model, content_sha256, created_at,
            content_object_id, turn_state, source_kind, source_provider, request_id)
        VALUES(?,?,?,?,?,?,?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, role)
            try bind(stmt, 3, "")
            if let model { try bind(stmt, 4, model) } else { try bindNull(stmt, 4) }
            try bind(stmt, 5, digest)
            try bind(stmt, 6, Self.stamp(createdAt))
            try bind(stmt, 7, objectID)
            try bind(stmt, 8, state)
            try bind(stmt, 9, sourceKind.rawValue)
            try bind(stmt, 10, sourceProvider)
            try bind(stmt, 11, requestID)
        }
        let rowID = sqlite3_last_insert_rowid(handle)
        _ = try appendIndexEntryTx(
            identity: "chat:\(sessionID)/\(rowID)", objectID: objectID)
        // Chat is information in the same space as files: one item registry,
        // one content-addressed payload, no second copy.
        try execBinding("""
        INSERT INTO information_items(
            item_id, kind, locator, source_version, source_payload_sha256, state, updated_at)
        VALUES(?,?,?,?,?,'AVAILABLE',?)
        ON CONFLICT(item_id) DO UPDATE SET
            source_version=excluded.source_version,
            source_payload_sha256=excluded.source_payload_sha256,
            state='AVAILABLE', updated_at=excluded.updated_at;
        """) { stmt in
            try bind(stmt, 1, "chat:\(sessionID)/\(rowID)")
            try bind(stmt, 2, "chat")
            try bind(stmt, 3, "session:\(sessionID)#\(rowID)")
            try bind(stmt, 4, Self.stamp(createdAt))
            try bind(stmt, 5, digest)
            try bind(stmt, 6, Self.stamp(createdAt))
        }
        return rowID
    }
}
