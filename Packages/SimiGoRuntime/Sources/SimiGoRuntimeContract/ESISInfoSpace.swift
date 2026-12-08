#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import SQLite3

/// Information Space record writes: chat turns, turn digests, external-provider
/// turns, the MCP turn ledger and project notes, moved verbatim from
/// ESISDatabase.swift to keep the carrier file navigable. Pure file move;
/// no logic changes.
extension ESISDatabase: ISRenderingSnapshotStore {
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
                _ = try appendIndexEntryInTransaction(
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

    private func insertChatMessage(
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
        _ = try appendIndexEntryInTransaction(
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

    // MARK: - Turn Digests (what each turn asked and answered, readable later)

    /// Distilled result of one conversation turn. The body is not here: question and
    /// answer live in `is_objects`, fetched via `chat_messages.content_object_id`.
    public struct TurnDigestRecord: Equatable, Sendable {
        public let sessionID: String
        public let turnIndex: Int
        public let questionMessageID: Int64?
        public let answerMessageID: Int64?
        public let digest: String
        public let keywords: [String]
        public let model: String?
        /// `model` (model tier) or `mechanical` (mechanical tier); NULL when unset.
        public let lane: String?
        /// Model id that answered (cloud model name, `org/name` local); NULL when unset
        public let sourceRoute: String?
        public let createdAt: String
    }

    /// Writes a turn digest and splits its keywords into `keywords` / `turn_keywords`.
    ///
    /// Rewriting the same turn overwrites rather than inserts: a digest is derived and
    /// rerunning the model can differ, so one latest row matches `chat_turn_ledger`.
    /// Persist source fingerprints for newly-written turn digests. This
    /// idempotent DDL is independent of numbered migrations so this PR remains
    /// migration-order independent from the concurrent MCP identity change.
    /// Legacy digest rows have no receipt and are treated as stale on replay.
    private func ensureTurnDigestSourceSchema() throws {
        try rawExec( """
        CREATE TABLE IF NOT EXISTS turn_digest_sources(
            session_id TEXT NOT NULL,
            turn_index INTEGER NOT NULL,
            question_sha256 TEXT NOT NULL,
            answer_sha256 TEXT NOT NULL,
            PRIMARY KEY(session_id, turn_index));
        """)
    }

    /// Write the per-turn memory accounting (see migration v65).
    ///
    /// Measurement only: no reader gates on this row, so a caller may ignore a
    /// failure. Upsert keeps the newest count for a turn; a re-digested turn
    /// simply replaces its own line.
    public func recordTurnMemory(
        sessionID: String, turnIndex: Int,
        rawChars: Int, digestChars: Int,
        anchorTotal: Int, anchorKept: Int,
        lane: String? = nil, model: String? = nil,
        updatedAt: Date = Date()
    ) throws {
        try execBinding("""
        INSERT INTO turn_memory(
            session_id, turn_index, raw_chars, digest_chars,
            anchor_total, anchor_kept, lane, model, updated_at)
        VALUES(?,?,?,?,?,?,?,?,?)
        ON CONFLICT(session_id, turn_index) DO UPDATE SET
            raw_chars=excluded.raw_chars, digest_chars=excluded.digest_chars,
            anchor_total=excluded.anchor_total, anchor_kept=excluded.anchor_kept,
            lane=COALESCE(excluded.lane, turn_memory.lane),
            model=COALESCE(excluded.model, turn_memory.model),
            updated_at=excluded.updated_at;
        """) { stmt in
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, Int64(turnIndex))
            try bind(stmt, 3, Int64(rawChars))
            try bind(stmt, 4, Int64(digestChars))
            try bind(stmt, 5, Int64(anchorTotal))
            try bind(stmt, 6, Int64(anchorKept))
            try bind(stmt, 7, lane)
            try bind(stmt, 8, model)
            try bind(stmt, 9, Self.stamp(updatedAt))
        }
    }

    @discardableResult
    public func recordTurnDigest(
        sessionID: String, turnIndex: Int,
        questionMessageID: Int64? = nil, answerMessageID: Int64? = nil,
        digest: String, keywords: String, model: String? = nil,
        lane: String? = nil, sourceRoute: String? = nil,
        createdAt: Date = Date(),
        requestSpaceAssignment: Bool = false,
        expectedQuestionSHA256: String? = nil,
        expectedAnswerSHA256: String? = nil,
        /// The empty digest is the honest stand-in for a round that got no
        /// reply (see `recordNoReplyTurn`); every other caller stays strict.
        allowEmptyDigest: Bool = false,
        /// First writer wins: a digest already on disk is returned untouched
        /// instead of being overwritten. The automatic producers (settle-time
        /// warm write, async drain, gap backfill) all emit the same mechanical
        /// text, so a second write is a no-op — but it must not clobber a row
        /// another writer put there (a correction's rewrite, a seeded row).
        insertIfAbsent: Bool = false
    ) throws -> TurnDigestRecord {
        let text = digest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowEmptyDigest || !text.isEmpty else {
            throw DatabaseError.sql("recordTurnDigest: digest is empty")
        }
        var seen = Set<String>()
        let terms = keywords.split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        let now = Self.stamp(createdAt)

        try ensureTurnDigestSourceSchema()

        // Table creation runs outside the transaction: a rolled-back DDL that is still
        // remembered as "created" makes every later room-table query on this connection
        // hit "no such table". This step is a no-op once the connection has created it.
        if requestSpaceAssignment { try ensureRoomSchema() }

        let stored: TurnDigestRecord = try transactionResult {
            if insertIfAbsent,
               let existing = try turnDigest(
                sessionID: sessionID, turnIndex: turnIndex) {
                return existing
            }
            // Validate the exact source snapshot in the same write transaction as
            // the UPSERT. A correction either commits first and makes this stale,
            // or runs after this write and deletes the derived digest itself.
            try verifyTurnDigestSource(
                sessionID: sessionID, turnIndex: turnIndex,
                expectedQuestionSHA256: expectedQuestionSHA256,
                expectedAnswerSHA256: expectedAnswerSHA256)
            try execBinding("""
            INSERT INTO turn_digests(
                session_id, turn_index, question_message_id, answer_message_id,
                digest, keywords, model, lane, source_route, created_at)
            VALUES(?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(session_id, turn_index) DO UPDATE SET
                question_message_id=excluded.question_message_id,
                answer_message_id=excluded.answer_message_id,
                digest=excluded.digest, keywords=excluded.keywords,
                model=COALESCE(excluded.model, turn_digests.model),
                lane=COALESCE(excluded.lane, turn_digests.lane),
                source_route=COALESCE(excluded.source_route, turn_digests.source_route),
                created_at=excluded.created_at;
            """) { stmt in
                try bind(stmt, 1, sessionID)
                try bind(stmt, 2, Int64(turnIndex))
                try bind(stmt, 3, questionMessageID)
                try bind(stmt, 4, answerMessageID)
                try bind(stmt, 5, text)
                try bind(stmt, 6, terms.joined(separator: " "))
                try bind(stmt, 7, model)
                try bind(stmt, 8, lane)
                try bind(stmt, 9, sourceRoute)
                try bind(stmt, 10, now)
            }
            try storeKeywordTerms(
                terms, sessionID: sessionID, turnIndex: turnIndex, now: now)
            // Replace the source-version receipt atomically with the derived digest.
            // A legacy standalone write without fingerprints must not inherit an
            // older row's source proof.
            try execBinding("""
            DELETE FROM turn_digest_sources WHERE session_id=? AND turn_index=?;
            """) { stmt in
                try bind(stmt, 1, sessionID)
                try bind(stmt, 2, Int64(turnIndex))
            }
            if let expectedQuestionSHA256, let expectedAnswerSHA256 {
                try execBinding("""
                INSERT INTO turn_digest_sources(
                    session_id, turn_index, question_sha256, answer_sha256)
                VALUES(?,?,?,?);
                """) { stmt in
                    try bind(stmt, 1, sessionID)
                    try bind(stmt, 2, Int64(turnIndex))
                    try bind(stmt, 3, expectedQuestionSHA256)
                    try bind(stmt, 4, expectedAnswerSHA256)
                }
            }
            if requestSpaceAssignment {
                // Pending disposition and digest must coexist: a digest without a
                // disposition is normal under lock contention, but a digest with no
                // pending item must not exist; no later path will judge that turn.
                try markSpaceAssignmentPending(
                    sessionID: sessionID, turnIndex: turnIndex, now: createdAt)
            }
            // Return persisted row, not the input: after an overwrite the caller must
            // see what the database now holds.
            guard let stored = try turnDigest(sessionID: sessionID, turnIndex: turnIndex)
            else { throw DatabaseError.sql("recordTurnDigest: row missing after write") }
            return stored
        }
        // Persisting a turn digest is the throttle point for "a message exists": the
        // dynamic handoff refreshes once behind its own time gate (default one version
        // per five minutes); it does not refresh twice per turn. Refresh failure must
        // not affect the digest itself; it is derived, and losing a digest is worse.
        if let scope = Self.clientScope(ofSession: sessionID) {
            // Local Agent sessions converge on owner; MCP sessions remain
            // isolated by the digest of their persisted bearer capability.
            _ = try? refreshRollingDigest(scope: scope)
        }
        return stored
    }

    /// Compare a captured digest job with the current message hashes owned by
    /// this turn. The missing-ledger case is retained for legacy/test callers
    /// that write standalone digests without a chat-turn ledger; all normal
    /// scheduled and backfill jobs originate from ledger rows.
    func verifyTurnDigestSource(
        sessionID: String, turnIndex: Int,
        expectedQuestionSHA256: String?,
        expectedAnswerSHA256: String?
    ) throws {
        guard (expectedQuestionSHA256 == nil) == (expectedAnswerSHA256 == nil) else {
            throw DatabaseError.sql(
                "recordTurnDigest: both expected source hashes must be supplied")
        }
        let stmt = try prepare("""
        SELECT
            (SELECT COUNT(*) FROM chat_messages m
              WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                AND m.role='user'),
            (SELECT m.content_sha256 FROM chat_messages m
              WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                AND m.role='user' ORDER BY m.id DESC LIMIT 1),
            (SELECT COUNT(*) FROM chat_messages m
              WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                AND m.role='assistant'),
            (SELECT m.content_sha256 FROM chat_messages m
              WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                AND m.role='assistant' ORDER BY m.id DESC LIMIT 1),
            (SELECT COUNT(*) FROM chat_messages m
               JOIN is_objects o ON o.object_id=m.content_object_id
              WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                AND m.role='user'),
            (SELECT COUNT(*) FROM chat_messages m
               JOIN is_objects o ON o.object_id=m.content_object_id
              WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                AND m.role='assistant')
          FROM chat_turn_ledger l
         WHERE l.session_id=? AND l.turn_index=?
         LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turnIndex))
        // A standalone legacy digest may not have a ledger owner. Preserve its
        // historical API behavior; every ledger-backed digest must provide both
        // fingerprints so a caller cannot bypass the source-version contract.
        guard try stepRowOrDone(stmt) else { return }
        guard let expectedQuestionSHA256, let expectedAnswerSHA256 else {
            throw DatabaseError.sql(
                "recordTurnDigest: ledger-backed digest requires both expected source hashes")
        }

        let userRows = Int(sqlite3_column_int64(stmt, 0))
        let currentQuestion = sqlite3_column_text(stmt, 1)
            .map { String(cString: $0) }
        let assistantRows = Int(sqlite3_column_int64(stmt, 2))
        let currentAnswer = sqlite3_column_text(stmt, 3)
            .map { String(cString: $0) }
        let readableQuestionRows = Int(sqlite3_column_int64(stmt, 4))
        let readableAnswerRows = Int(sqlite3_column_int64(stmt, 5))

        // Exactly one row per role is required. A missing counterpart must not
        // be normalized to SHA256(empty): an actually empty message is valid
        // only when its row and content-addressed object both exist.
        guard userRows == 1, assistantRows == 1,
              readableQuestionRows == 1, readableAnswerRows == 1,
              let currentQuestion, let currentAnswer else {
            throw DatabaseError.sql(
                "recordTurnDigest: ledger-backed digest requires exactly one readable user and assistant source")
        }
        guard currentQuestion == expectedQuestionSHA256,
              currentAnswer == expectedAnswerSHA256 else {
            throw DatabaseError.staleTurnDigestSource(
                sessionID: sessionID, turnIndex: turnIndex)
        }
    }

    /// Persist turn keywords: detach old links, write `keywords`, and link them back.
    /// Words are add-only; a delete cascades to `turn_keywords` and affects other turns
    private func storeKeywordTerms(
        _ terms: [String], sessionID: String, turnIndex: Int, now: String
    ) throws {
        // If a turn's words changed, old associations must be removed: otherwise an
        // edited digest can still be retrieved by its previous words.
        try execBinding("""
        DELETE FROM turn_keywords WHERE session_id=? AND turn_index=?;
        """) { stmt in
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, Int64(turnIndex))
        }
        for term in terms {
            try execBinding("""
            INSERT INTO keywords(term, created_at) VALUES(?,?)
            ON CONFLICT(term) DO NOTHING;
            """) { stmt in
                try bind(stmt, 1, term)
                try bind(stmt, 2, now)
            }
            let keywordID: Int64 = try {
                let stmt = try prepare("SELECT keyword_id FROM keywords WHERE term=?;")
                defer { sqlite3_finalize(stmt) }
                try bind(stmt, 1, term)
                guard try stepRowOrDone(stmt) else {
                    throw DatabaseError.sql("recordTurnDigest: keyword row missing")
                }
                return sqlite3_column_int64(stmt, 0)
            }()
            try execBinding("""
            INSERT OR IGNORE INTO turn_keywords(session_id, turn_index, keyword_id)
            VALUES(?,?,?);
            """) { stmt in
                try bind(stmt, 1, sessionID)
                try bind(stmt, 2, Int64(turnIndex))
                try bind(stmt, 3, keywordID)
            }
        }
    }

    /// Replaces keywords only: `digest`, `model`, and `created_at` stay untouched.
    ///
    /// Does not reuse `recordTurnDigest`: that overwrites the whole turn and would
    /// also erase who wrote the digest and when, leaving no way to tell whether the
    /// words came from the original author or a later revision.
    @discardableResult
    public func replaceTurnKeywords(
        sessionID: String, turnIndex: Int, keywords: [String],
        createdAt: Date = Date()
    ) throws -> [String] {
        var seen = Set<String>()
        let terms = keywords
            .flatMap { $0.split(whereSeparator: { $0.isWhitespace }).map(String.init) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !terms.isEmpty else {
            throw DatabaseError.sql("replaceTurnKeywords: keywords is empty")
        }
        let now = Self.stamp(createdAt)
        return try transactionResult {
            guard try turnDigest(sessionID: sessionID, turnIndex: turnIndex) != nil else {
                throw DatabaseError.sql("replaceTurnKeywords: no digest row for this turn")
            }
            try execBinding("""
            UPDATE turn_digests SET keywords=? WHERE session_id=? AND turn_index=?;
            """) { stmt in
                try bind(stmt, 1, terms.joined(separator: " "))
                try bind(stmt, 2, sessionID)
                try bind(stmt, 3, Int64(turnIndex))
            }
            try storeKeywordTerms(
                terms, sessionID: sessionID, turnIndex: turnIndex, now: now)
            return terms
        }
    }

    /// Turns that already have a digest but too few words; carries only what the
    /// word-repair action needs.
    public struct DigestTurnText: Sendable {
        public let sessionID: String
        public let turnIndex: Int
        public let keywords: [String]
        public let question: String
        public let answer: String
    }

    /// Turns with too few words. `minimum` is the threshold below which a line needs
    /// repair; it is independent of the missing-digest ledger, which
    /// `undigestedTurns()` reports.
    ///
    /// Counting variant for status refresh. Its criteria must match the selection
    /// variant exactly, including ignoring empty bodies, or the button count will
    /// disagree with the number of turns actually needing repair; it therefore
    /// reuses the selection variant.
    public func turnsWithThinKeywordsCount(minimum: Int = 5) throws -> Int {
        try turnsWithThinKeywords(minimum: minimum).count
    }

    public func turnsWithThinKeywords(
        minimum: Int = 5, limit: Int? = nil
    ) throws -> [DigestTurnText] {
        let stmt = try prepare("""
        SELECT d.session_id, d.turn_index, d.keywords,
               (SELECT CAST(o.content AS TEXT) FROM chat_messages m
                  JOIN is_objects o ON o.object_id=m.content_object_id
                 WHERE m.id=d.question_message_id),
               (SELECT CAST(o.content AS TEXT) FROM chat_messages m
                  JOIN is_objects o ON o.object_id=m.content_object_id
                 WHERE m.id=d.answer_message_id)
          FROM turn_digests d
         WHERE \(Self.legacyDigestPredicate)
           AND d.digest <> ''
         ORDER BY d.session_id, d.turn_index;
        """)
        defer { sqlite3_finalize(stmt) }
        var rows: [DigestTurnText] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            let words = (text(2) ?? "").split(whereSeparator: { $0.isWhitespace })
            guard words.count < minimum else { continue }
            let question = text(3) ?? ""
            let answer = text(4) ?? ""
            if question.isEmpty && answer.isEmpty { continue }
            rows.append(DigestTurnText(
                sessionID: text(0) ?? "",
                turnIndex: Int(sqlite3_column_int64(stmt, 1)),
                keywords: words.map(String.init),
                question: question, answer: answer))
            if let limit, rows.count >= limit { break }
        }
        return rows
    }

    private static let turnDigestColumns = """
    session_id, turn_index, question_message_id, answer_message_id,
    digest, keywords, model, lane, source_route, created_at
    """

    private func turnDigestRecord(_ stmt: OpaquePointer) -> TurnDigestRecord {
        TurnDigestRecord(
            sessionID: sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            turnIndex: Int(sqlite3_column_int64(stmt, 1)),
            questionMessageID: sqlite3_column_type(stmt, 2) == SQLITE_NULL
                ? nil : sqlite3_column_int64(stmt, 2),
            answerMessageID: sqlite3_column_type(stmt, 3) == SQLITE_NULL
                ? nil : sqlite3_column_int64(stmt, 3),
            digest: sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? "",
            keywords: (sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? "")
                .split(whereSeparator: { $0.isWhitespace }).map(String.init),
            model: sqlite3_column_text(stmt, 6).map { String(cString: $0) },
            lane: sqlite3_column_text(stmt, 7).map { String(cString: $0) },
            sourceRoute: sqlite3_column_text(stmt, 8).map { String(cString: $0) },
            createdAt: sqlite3_column_text(stmt, 9).map { String(cString: $0) } ?? "")
    }

    public func turnDigest(sessionID: String, turnIndex: Int) throws -> TurnDigestRecord? {
        let stmt = try prepare("""
        SELECT \(Self.turnDigestColumns) FROM turn_digests
         WHERE session_id=? AND turn_index=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turnIndex))
        guard try stepRowOrDone(stmt) else { return nil }
        return turnDigestRecord(stmt)
    }

    /// Model id that answered this turn. The session row's `model` holds the
    /// request's selected model id; ownership copies it verbatim and never
    /// synthesizes a `cloud:` / `local:` prefix: cloud is the model name and local
    /// is HF's `org/name`, so the presence of `/` already identifies the route
    /// (see `ModelRouteID`). A synthesized prefix would misattribute rows, since
    /// the route tag is less trustworthy than the model id. A residual `cloud:`
    /// prefix is stripped here so every row compares in one form. Returns nil when
    /// no model is recorded: an absent fact is not invented.
    public func turnDigestSourceRoute(
        sessionID: String, turnIndex: Int
    ) throws -> String? {
        guard try tableExists("chat_turn_ledger"),
              try tableExists("chat_messages") else { return nil }
        let stmt = try prepare("""
        SELECT m.model FROM chat_turn_ledger l
          JOIN chat_messages m
            ON m.session_id=l.session_id AND m.request_id=l.request_id
         WHERE l.session_id=? AND l.turn_index=?
           AND m.role='assistant' AND m.model IS NOT NULL AND m.model<>''
         ORDER BY m.id DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turnIndex))
        guard try stepRowOrDone(stmt),
              let raw = sqlite3_column_text(stmt, 0) else { return nil }
        let model = ModelRouteID.normalize(String(cString: raw))
        return model.isEmpty ? nil : model
    }

    /// A prefix rebuilt from settled turns, for the request where the client
    /// compacted its own array (elements it showed last request vanished between
    /// two requests).
    ///
    /// Only immutable, already-settled rows enter: the stored turn digests, one
    /// line each, newest kept when the budget is tight. A line is "question +
    /// conclusion + up to four pointers"; the pointers are what let a later
    /// reader resolve a claim instead of trusting the prose. The block is built
    /// from storage and never rewrites a row.
    public struct ForkRebuild: Equatable, Sendable {
        public let block: String
        public let turns: Int
        public let firstTurn: Int
        public let lastTurn: Int
        /// Highest ledger turn the block's build considered. The next build asks
        /// for `turn_index > coveredThrough`, which is what makes the increment
        /// an increment rather than a re-derivation.
        public let coveredThrough: Int

        public init(
            block: String, turns: Int, firstTurn: Int, lastTurn: Int,
            coveredThrough: Int? = nil
        ) {
            self.block = block
            self.turns = turns
            self.firstTurn = firstTurn
            self.lastTurn = lastTurn
            self.coveredThrough = coveredThrough ?? lastTurn
        }
    }

    /// Settled turns after `afterTurn`, oldest first. `afterTurn = 0` is the
    /// first build; anything else returns only what the previous block did not
    /// cover, so the caller can append instead of rewriting bytes it already
    /// froze (an append keeps the block's own prefix stable). When more than
    /// `maxTurns` rows qualify the newest are kept: the watermark advances past
    /// all of them, so the older ones are not retried.
    public func forkRebuildBlock(
        sessionID: String, afterTurn: Int = 0, maxTurns: Int = 400,
        maxChars: Int = 6000, stateHead: [String] = []
    ) throws -> ForkRebuild? {
        guard maxTurns > 0, maxChars > 0 else { return nil }
        let stmt = try prepare("""
        SELECT turn_index, digest FROM turn_digests
         WHERE session_id=? AND turn_index>? ORDER BY turn_index DESC LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(afterTurn))
        try bind(stmt, 3, Int64(maxTurns))
        var rows: [(turn: Int, digest: String)] = []
        var covered = afterTurn
        while try stepRowOrDone(stmt) {
            let turn = Int(sqlite3_column_int64(stmt, 0))
            let digest = (sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            covered = max(covered, turn)
            if !digest.isEmpty { rows.append((turn, digest)) }
        }
        // The query returned the newest `maxTurns` rows; the renderer reads
        // them oldest first.
        rows.reverse()
        // The watermark passes every digest the query saw, so the rows the
        // limit dropped are not retried.
        covered = max(covered, try latestDigestTurn(sessionID: sessionID) ?? covered)
        return Self.renderForkRebuild(
            rows, maxChars: maxChars, stateHead: stateHead, coveredThrough: covered)
    }

    /// Highest turn with a digest row, regardless of the row being an artifact.
    public func latestDigestTurn(sessionID: String) throws -> Int? {
        let stmt = try prepare("""
        SELECT MAX(turn_index) FROM turn_digests WHERE session_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        guard try stepRowOrDone(stmt), sqlite3_column_type(stmt, 0) != SQLITE_NULL
        else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Pure renderer: one fixed header, optional state lines, one line per turn,
    /// oldest first, trimmed from the oldest end so the newest turns survive.
    ///
    /// The header is a constant on purpose. An append has to keep every byte the
    /// previous build froze, and a header carrying a turn range would change on
    /// the very first line at every rebuild — the prefix the engine committed
    /// would break inside the block, which is the one place a rebuild is allowed
    /// to be stable.
    static func renderForkRebuild(
        _ rows: [(turn: Int, digest: String)], maxChars: Int,
        stateHead: [String] = [], coveredThrough: Int? = nil
    ) -> ForkRebuild? {
        // The client's compaction round trip is not a conversation turn: simigo
        // serves the compactor prompt ("You are performing a CONTEXT CHECKPOINT
        // COMPACTION") and then the resumed turn whose question is the summary
        // itself. Both settle into the ledger. Measured on session 01a24438:
        // 13 of 36 turns and 66% of the digest bytes were this artifact. Rendering
        // it would fill the rebuild budget with compaction noise.
        let rows = rows.filter { !isCompactionArtifact($0.digest) }
        let head = [Self.forkRebuildHeader] + stateHead
        guard let last = rows.last else {
            // Nothing settled inside this range: the state head is still a valid
            // block (the fork has to keep the live operational facts even when
            // there is no history line to carry).
            guard !stateHead.isEmpty else { return nil }
            return ForkRebuild(
                block: head.joined(separator: "\n"), turns: 0,
                firstTurn: 0, lastTurn: 0,
                coveredThrough: coveredThrough ?? 0)
        }
        let first = rows.first ?? last
        var kept: [String] = []
        var used = head.reduce(0) { $0 + $1.count + 1 }
        for row in rows.reversed() {
            let line = "t\(row.turn) \(row.digest)"
            guard used + line.count + 1 <= maxChars || kept.isEmpty else { break }
            kept.append(line)
            used += line.count + 1
        }
        guard !kept.isEmpty else { return nil }
        let block = (head + kept.reversed()).joined(separator: "\n")
        return ForkRebuild(
            block: block, turns: kept.count,
            firstTurn: first.turn, lastTurn: last.turn,
            coveredThrough: coveredThrough ?? last.turn)
    }

    /// Fixed first line of every rebuild block. It is also the marker the fork
    /// scan uses to tell our own block from the client's prose: a compaction
    /// answered from IS puts this text into the client's history, so the next
    /// fork must keep those bytes instead of replacing them again.
    public static let forkRebuildHeader = "[SimiGo rebuild]"

    /// A digest carved from the client's own compaction machinery, not from a
    /// user turn. Mechanical digests start with "问题：" followed by the question,
    /// so the two client prompts are recognised by their opening words.
    static func isCompactionArtifact(_ digest: String) -> Bool {
        digest.hasPrefix("问题：You are performing a CONTEXT CHECKPOINT COMPACTION")
            || digest.hasPrefix("问题：Another language model started to solve this problem")
    }

    /// Folded reuse turns (identical Q+A source) are one round seen twice; the
    /// coverage gate still requires a digest ROW per constituent ledger turn.
    /// A reuse turn has no generation leg to warm-digest, so its row is copied
    /// zero-call from the earliest digested turn with the same source. This
    /// heals BOTH orderings: a reuse turn that settled after its source digest
    /// (backward, called at settle) and one that settled before the source
    /// digest landed (forward, called when that digest is written). Idempotent:
    /// turns that already have a digest are skipped, and a different-answer
    /// repeat has a different source key so it is never folded. Returns the
    /// turns filled so the caller can feed render-side memory. Room assignment
    /// stays with the primary write path; a copied row exists for coverage and
    /// its search indexing heals via the normal pending/backfill route.
    @discardableResult
    public func fillFoldedReuseDigests(sessionID: String) throws -> [(turn: Int, digest: String)] {
        let hashes = try turnSourceHashes(sessionID: sessionID)
        var source: [String: TurnDigestRecord] = [:]   // question|answer -> earliest digested
        var filled: [(turn: Int, digest: String)] = []
        for (idx, hash) in hashes.sorted(by: { $0.key < $1.key }) {
            let key = hash.question + "|" + hash.answer
            if let existing = try turnDigest(sessionID: sessionID, turnIndex: idx) {
                if source[key] == nil { source[key] = existing }
                continue
            }
            guard let src = source[key] else { continue }
            _ = try recordTurnDigest(
                sessionID: sessionID, turnIndex: idx,
                digest: src.digest, keywords: src.keywords.joined(separator: " "),
                model: src.model, lane: src.lane, sourceRoute: src.sourceRoute,
                expectedQuestionSHA256: hash.question,
                expectedAnswerSHA256: hash.answer)
            filled.append((idx, src.digest))
        }
        return filled
    }

    /// Most recent digest; a nil `sessionID` means the whole database. Ordered by
    /// write time descending: retrieval wants the latest version of the account.
    public func recentTurnDigests(sessionID: String? = nil, limit: Int = 50)
        throws -> [TurnDigestRecord]
    {
        let stmt = try prepare("""
        SELECT \(Self.turnDigestColumns) FROM turn_digests
         WHERE (? IS NULL OR session_id = ?)
         ORDER BY created_at DESC, session_id DESC, turn_index DESC
         LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, sessionID)
        try bind(stmt, 3, Int64(limit))
        var rows: [TurnDigestRecord] = []
        while try stepRowOrDone(stmt) { rows.append(turnDigestRecord(stmt)) }
        return rows
    }

    /// Turns that have a turn number but no digest. Same ledger as the menu bar's
    /// turn-number gap: a missing write shows up in both places. Carries everything
    /// needed to backfill one digest: the turn number, the ids of the two message
    /// rows, and the question and answer bodies.
    public struct UndigestedTurn: Sendable {
        public let sessionID: String
        public let turnIndex: Int
        public let questionMessageID: Int64?
        public let answerMessageID: Int64?
        public let question: String
        public let answer: String
    }

    /// A repairable digest source has exactly one user row and one assistant
    /// row for this ledger request, with both content-addressed objects readable.
    /// Incomplete or ambiguous source pairs remain ledger evidence, not digest jobs.
    static let legacyTurnPredicate = """
        NOT EXISTS (
            SELECT 1 FROM turn_dispositions x
             WHERE x.session_id=l.session_id AND x.request_id=l.request_id
               AND x.disposition='legacy_turn_index')
        """

    static let legacyDigestPredicate = """
        NOT EXISTS (
            SELECT 1 FROM chat_turn_ledger l
              JOIN turn_dispositions x
                ON x.session_id=l.session_id AND x.request_id=l.request_id
               AND x.disposition='legacy_turn_index'
             WHERE l.session_id=d.session_id AND l.turn_index=d.turn_index)
        """

    static let digestableTurnSourcePredicate = """
        \(legacyTurnPredicate)
        AND (SELECT COUNT(*) FROM chat_messages m
          WHERE m.session_id=l.session_id AND m.request_id=l.request_id
            AND m.role='user') = 1
        AND EXISTS (
            SELECT 1 FROM chat_messages m
              JOIN is_objects o ON o.object_id=m.content_object_id
             WHERE m.session_id=l.session_id AND m.request_id=l.request_id
               AND m.role='user')
        AND (SELECT COUNT(*) FROM chat_messages m
          WHERE m.session_id=l.session_id AND m.request_id=l.request_id
            AND m.role='assistant') = 1
        AND EXISTS (
            SELECT 1 FROM chat_messages m
              JOIN is_objects o ON o.object_id=m.content_object_id
             WHERE m.session_id=l.session_id AND m.request_id=l.request_id
               AND m.role='assistant')
        """

    /// Database-wide scope for source complete, turn number present, digest absent.
    /// Digest backfill runs against this. Confirms
    /// `carrierReport().turnsWithoutDigest` reaches zero.
    public func undigestedTurns() throws -> [UndigestedTurn] {
        let stmt = try prepare("""
        SELECT l.session_id, l.turn_index,
               (SELECT m.id FROM chat_messages m
                 WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                   AND m.role='user' LIMIT 1),
               (SELECT m.id FROM chat_messages m
                 WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                   AND m.role='assistant' LIMIT 1),
               (SELECT CAST(o.content AS TEXT) FROM chat_messages m
                  JOIN is_objects o ON o.object_id=m.content_object_id
                 WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                   AND m.role='user' LIMIT 1),
               (SELECT CAST(o.content AS TEXT) FROM chat_messages m
                  JOIN is_objects o ON o.object_id=m.content_object_id
                 WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                   AND m.role='assistant' LIMIT 1)
          FROM chat_turn_ledger l
         WHERE \(Self.digestableTurnSourcePredicate)
           AND NOT EXISTS (SELECT 1 FROM turn_digests d
                            WHERE d.session_id=l.session_id
                              AND d.turn_index=l.turn_index)
         ORDER BY l.session_id, l.turn_index;
        """)
        defer { sqlite3_finalize(stmt) }
        var rows: [UndigestedTurn] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            // Empty text is a valid source value. Completeness is determined
            // by the paired rows and readable objects in the SQL predicate above.
            let question = text(4) ?? ""
            let answer = text(5) ?? ""
            rows.append(UndigestedTurn(
                sessionID: text(0) ?? "",
                turnIndex: Int(sqlite3_column_int64(stmt, 1)),
                questionMessageID: sqlite3_column_type(stmt, 2) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(stmt, 2),
                answerMessageID: sqlite3_column_type(stmt, 3) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(stmt, 3),
                question: question, answer: answer))
        }
        return rows
    }

    public func turnsWithoutDigest(sessionID: String) throws -> [Int] {
        let stmt = try prepare("""
        SELECT l.turn_index FROM chat_turn_ledger l
         WHERE l.session_id=?
           AND \(Self.digestableTurnSourcePredicate)
           AND NOT EXISTS (SELECT 1 FROM turn_digests d
                            WHERE d.session_id=l.session_id
                              AND d.turn_index=l.turn_index)
         ORDER BY l.turn_index;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        var rows: [Int] = []
        while try stepRowOrDone(stmt) { rows.append(Int(sqlite3_column_int64(stmt, 0))) }
        return rows
    }

    /// Question-hash ledger for the identity-anchor gate: turn number → SHA-256
    /// of the question body. The body is the canonical text settled into storage
    /// (chat_messages ⋈ is_objects, unique user row and readable object — the
    /// same criteria as digest backfill), hashed like TurnDigestScheduler's
    /// sourceSHA256. Turns with incomplete sources stay off the ledger: an
    /// unanchored turn is never replaced (fail-closed). The render gate anchors
    /// ledger turns to real user messages so client noise cannot inflate counts.
    /// Per-turn question AND answer content hashes for the substitution gate's
    /// identity anchoring. The answer hash lets the gate fold consecutive
    /// ledger turns that are provably the SAME round (identical question and
    /// answer — an ES zero-call reuse of a retried question, `IS_REUSE
    /// model_calls=0`) into one effective anchor, because the client may show
    /// that question only once while the ledger records both rounds. A repeat
    /// with a DIFFERENT answer is not foldable and stays a distinct turn.
    public struct TurnSourceHashes: Equatable, Sendable {
        public let question: String
        public let answer: String
        public init(question: String, answer: String) {
            self.question = question
            self.answer = answer
        }
    }

    public func turnSourceHashes(sessionID: String) throws -> [Int: TurnSourceHashes] {
        let stmt = try prepare("""
        SELECT l.turn_index, CAST(qo.content AS TEXT), CAST(ao.content AS TEXT)
          FROM chat_turn_ledger l
          JOIN chat_messages qm
            ON qm.session_id=l.session_id AND qm.request_id=l.request_id
           AND qm.role='user'
          JOIN is_objects qo ON qo.object_id=qm.content_object_id
          JOIN chat_messages am
            ON am.session_id=l.session_id AND am.request_id=l.request_id
           AND am.role='assistant'
          JOIN is_objects ao ON ao.object_id=am.content_object_id
         WHERE l.session_id=?
           AND \(Self.digestableTurnSourcePredicate)
         ORDER BY l.turn_index;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        var hashes: [Int: TurnSourceHashes] = [:]
        while try stepRowOrDone(stmt) {
            let turnIndex = Int(sqlite3_column_int64(stmt, 0))
            let question = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let answer = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            hashes[turnIndex] = TurnSourceHashes(
                question: TurnDigestText.sourceSHA256(question),
                answer: TurnDigestText.sourceSHA256(answer))
        }
        return hashes
    }

    /// The five 'what is missing' counts. This is an **action entry point**, not a
    /// report: each count maps to one backfill and returns to zero once it completes.
    /// Counts with no matching action (object count, unaddressed, corrupt) do not
    /// belong here; query the agent for those, since placing them beside the button
    /// implies the button handles them.
    public struct TurnGapCounts: Equatable, Sendable {
        /// Sessions imported through the capture bridge that have no turn-ledger rows.
        public let ledgerSessions: Int
        /// Turns with complete sources (unique question and answer, both objects
        /// readable) that are on the ledger but have no digest.
        public let digests: Int
        /// Turns that have a digest but too few words.
        public let keywords: Int
        /// Turns on the ledger with an empty source timestamp.
        public let times: Int
        /// Turns with a digest but no room attribution. Attribution completeness is a
        /// separate gap: an incremental `assignTurnSpace` lock failure leaves the
        /// digest stored, and the four metrics cannot see it. Turns with neither
        /// digest nor attribution are out of scope; `digests` counts those.
        public let rooms: Int

        public var total: Int { ledgerSessions + digests + keywords + times + rooms }
    }

    func scalarCount(_ sql: String) throws -> Int {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        return try stepRowOrDone(stmt) ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    public func turnGapCounts() throws -> TurnGapCounts {
        var ledgerSessions = 0
        var digests = 0
        var times = 0
        if try tableExists("chat_turn_ledger") {
            ledgerSessions = try scalarCount("""
            SELECT COUNT(DISTINCT session_id) FROM chat_messages
             WHERE request_id IS NOT NULL
               AND session_id NOT IN (SELECT session_id FROM chat_turn_ledger);
            """)
            digests = try scalarCount("""
            SELECT COUNT(*) FROM chat_turn_ledger l
             WHERE \(Self.digestableTurnSourcePredicate)
               AND NOT EXISTS (SELECT 1 FROM turn_digests d
                                WHERE d.session_id=l.session_id
                                  AND d.turn_index=l.turn_index);
            """)
            if try columnExists("chat_turn_ledger", "source_time") {
                times = try scalarCount("""
                SELECT COUNT(*) FROM chat_turn_ledger l
                 WHERE \(Self.legacyTurnPredicate) AND l.source_time IS NULL;
                """)
            } else {
                // No column means nothing was ever backfilled; that is the gap.
                times = try scalarCount("""
                SELECT COUNT(*) FROM chat_turn_ledger l
                 WHERE \(Self.legacyTurnPredicate);
                """)
            }
        }
        return TurnGapCounts(
            ledgerSessions: ledgerSessions, digests: digests,
            keywords: try turnsWithThinKeywordsCount(), times: times,
            rooms: try digestsWithoutRoomCount())
    }

    /// Count of turns with a digest but no room attribution.
    /// SQL excludes turns with neither digest nor attribution, matching manual check.
    private func digestsWithoutRoomCount() throws -> Int {
        // Without the digest table, no turn can have a digest without attribution.
        guard try tableExists("turn_digests") else { return 0 }
        // The room table is created lazily. Its absence does not mean attribution
        // is complete; every digest turn lacks it. Count all digest turns, never 0.
        guard try tableExists("space_turns") else {
            return try scalarCount("""
            SELECT COUNT(*) FROM turn_digests d
             WHERE \(Self.legacyDigestPredicate) AND d.digest <> '';
            """)
        }
        return try scalarCount("""
        SELECT COUNT(*) FROM turn_digests d
         WHERE \(Self.legacyDigestPredicate)
           AND d.digest <> ''
           AND NOT EXISTS (SELECT 1 FROM space_turns st
                            WHERE st.session_id=d.session_id
                              AND st.turn_index=d.turn_index);
        """)
    }

    // MARK: - External-provider turns (recorded → verified → retrievable)

    /// Record an upstream-API turn's question as soon as its request arrives.
    /// The row keeps its provenance but stays `recorded`: an in-flight external
    /// request is information the space holds, not history another request may
    /// retrieve. Repeating the same request id returns the row already written
    /// instead of appending a duplicate.
    @discardableResult
    public func recordExternalTurn(
        sessionID: String, provider: String, requestID: String,
        userText: String, model: String?, createdAt: Date,
        eligibility: ChatTurnEligibility = .ordinary
    ) throws -> Int64 {
        let data = Data(userText.utf8)
        let digest = NativeSHA256.hexDigest(data)
        return try transactionResult {
            try validateExternalTurnMetadata(
                sessionID: sessionID, requestID: requestID,
                provider: provider, model: model, eligibility: eligibility)
            if let existing = try externalRowEntry(
                sessionID: sessionID, requestID: requestID, role: "user")
            {
                // The same idempotency key means the same submission, not that this
                // slot accepts any body. Equal digests mean a retry; different digests
                // mean other content: reject; never drop the later text silently.
                guard existing.digest == digest else {
                    throw ExternalTurnConflict(
                        sessionID: sessionID, requestID: requestID, role: "user",
                        messageID: existing.id, storedDigest: existing.digest,
                        incomingDigest: digest)
                }
                return existing.id
            }
            return try insertChatMessage(
                sessionID: sessionID, role: "user", data: data, digest: digest,
                model: model, createdAt: createdAt,
                state: Self.externalState(for: eligibility),
                sourceKind: .external, sourceProvider: provider, requestID: requestID)
        }
    }

    /// Record the upstream reply under the same provenance. Still `recorded`:
    /// a complete-looking body is evidence about the turn, not yet standing.
    @discardableResult
    public func recordExternalResponse(
        sessionID: String, provider: String, requestID: String,
        assistantText: String, model: String?, createdAt: Date,
        eligibility: ChatTurnEligibility = .ordinary
    ) throws -> Int64 {
        let data = Data(assistantText.utf8)
        let digest = NativeSHA256.hexDigest(data)
        return try transactionResult {
            try validateExternalTurnMetadata(
                sessionID: sessionID, requestID: requestID,
                provider: provider, model: model, eligibility: eligibility)
            if let existing = try externalRowEntry(
                sessionID: sessionID, requestID: requestID, role: "assistant")
            {
                guard existing.digest == digest else {
                    throw ExternalTurnConflict(
                        sessionID: sessionID, requestID: requestID, role: "assistant",
                        messageID: existing.id, storedDigest: existing.digest,
                        incomingDigest: digest)
                }
                return existing.id
            }
            return try insertChatMessage(
                sessionID: sessionID, role: "assistant", data: data, digest: digest,
                model: model, createdAt: createdAt,
                state: Self.externalState(for: eligibility),
                sourceKind: .external, sourceProvider: provider, requestID: requestID)
        }
    }

    /// A client that declares its call an internal operation keeps that status
    /// across the external path too: the turn is recorded for audit and no
    /// later verification can promote it.
    private static func externalState(for eligibility: ChatTurnEligibility) -> String {
        eligibility == .internalOperation
            ? eligibility.rawValue : ChatTurnState.recorded.rawValue
    }

    /// Promote one external turn from `recorded` to `committed`. Verification is
    /// keyed by (session, request id) and requires both sides of that request to
    /// be present, so an answer never becomes memory without the question it
    /// answers (nor the reverse). Rows of every other request are untouched.
    /// Returns the number of rows promoted; 0 means the turn is incomplete or
    /// already verified.
    @discardableResult
    public func verifyExternalTurn(
        sessionID: String, requestID: String, verifiedAt: Date
    ) throws -> Int {
        try transactionResult {
            let userRows = try externalRowEntries(
                sessionID: sessionID, requestID: requestID, role: "user")
            let assistantRows = try externalRowEntries(
                sessionID: sessionID, requestID: requestID, role: "assistant")
            guard !userRows.isEmpty, !assistantRows.isEmpty else { return 0 }

            // The write set must be exactly the set that was inspected. A
            // legacy database may contain duplicate rows for one idempotency
            // key; looking at only the newest row and promoting every recorded
            // row would bless unverified history. Fail closed until that
            // historical ambiguity is explicitly repaired.
            guard userRows.count == 1 else {
                throw ExternalTurnAmbiguousRows(
                    sessionID: sessionID, requestID: requestID,
                    role: "user", rowCount: userRows.count)
            }
            guard assistantRows.count == 1 else {
                throw ExternalTurnAmbiguousRows(
                    sessionID: sessionID, requestID: requestID,
                    role: "assistant", rowCount: assistantRows.count)
            }
            let user = userRows[0]
            let assistant = assistantRows[0]

            // A complete pair is not sufficient by itself: both rows must
            // still be ordinary external records. Internal bookkeeping and
            // terminal/unknown states never grant retrieval standing.
            let promotableStates = [
                ChatTurnState.recorded.rawValue,
                ChatTurnState.committed.rawValue,
            ]
            guard promotableStates.contains(user.turnState),
                  promotableStates.contains(assistant.turnState) else {
                return 0
            }

            // Legacy rows may predate provenance-bound retry validation. Do
            // not promote a mixed-provider/model pair merely because its
            // session/request identifiers happen to match.
            guard let userProvider = user.provider,
                  !userProvider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  userProvider == assistant.provider,
                  user.model == assistant.model else {
                throw ExternalTurnProvenanceConflict(
                    sessionID: sessionID, requestID: requestID, role: "assistant",
                    messageID: assistant.id,
                    storedProvider: user.provider,
                    incomingProvider: assistant.provider ?? "<missing>",
                    storedModel: user.model,
                    incomingModel: assistant.model,
                    storedEligibility: ChatTurnEligibility.ordinary.rawValue,
                    incomingEligibility: ChatTurnEligibility.ordinary.rawValue)
            }

            // Update precisely the two ids whose provenance was checked.
            // The explicit id set is deliberate defense in depth if the query
            // or schema ever changes to admit additional rows.
            let promoted = try execBinding("""
            UPDATE chat_messages SET turn_state='committed', verified_at=?
            WHERE session_id=? AND request_id=? AND source_kind='external'
              AND turn_state='recorded' AND id IN (?,?);
            """) { stmt in
                try bind(stmt, 1, Self.stamp(verifiedAt))
                try bind(stmt, 2, sessionID)
                try bind(stmt, 3, requestID)
                try bind(stmt, 4, user.id)
                try bind(stmt, 5, assistant.id)
            }
            guard promoted <= 2 else {
                throw DatabaseError.sql(
                    "verifyExternalTurn: updated \(promoted) rows after validating exactly two")
            }
            return promoted
        }
    }

    /// When a row already exists for the same (session, request, role), fetch it
    /// with its body digest: only that digest separates a retry from other content.
    private func externalRowEntries(
        sessionID: String, requestID: String, role: String
    ) throws -> [(id: Int64, digest: String, provider: String?, model: String?, turnState: String)] {
        let stmt = try prepare("""
        SELECT id, content_sha256, model, source_provider, turn_state FROM chat_messages
        WHERE session_id=? AND request_id=? AND source_kind='external' AND role=?
        ORDER BY id ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, requestID)
        try bind(stmt, 3, role)
        var rows: [(id: Int64, digest: String, provider: String?, model: String?, turnState: String)] = []
        while try stepRowOrDone(stmt) {
            let digest = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let model = sqlite3_column_type(stmt, 2) == SQLITE_NULL
                ? nil : sqlite3_column_text(stmt, 2).map { String(cString: $0) }
            let provider = sqlite3_column_type(stmt, 3) == SQLITE_NULL
                ? nil : sqlite3_column_text(stmt, 3).map { String(cString: $0) }
            let turnState = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
            rows.append((
                sqlite3_column_int64(stmt, 0), digest, provider, model, turnState))
        }
        return rows
    }

    /// Idempotent write paths require a unique historical row for this key.
    /// Duplicate legacy rows are not silently reduced to the newest one.
    private func externalRowEntry(
        sessionID: String, requestID: String, role: String
    ) throws -> (id: Int64, digest: String, provider: String?, model: String?, turnState: String)? {
        let rows = try externalRowEntries(
            sessionID: sessionID, requestID: requestID, role: role)
        guard rows.count <= 1 else {
            throw ExternalTurnAmbiguousRows(
                sessionID: sessionID, requestID: requestID,
                role: role, rowCount: rows.count)
        }
        return rows.first
    }

    /// Validate both rows of the external round, if either has already arrived.
    /// This prevents a request from pairing a question from provider A/model A
    /// with an answer from provider B/model B, regardless of arrival order.
    private func validateExternalTurnMetadata(
        sessionID: String, requestID: String, provider: String,
        model: String?, eligibility: ChatTurnEligibility
    ) throws {
        guard !provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DatabaseError.sql("external turn provider must be non-empty")
        }
        for role in ["user", "assistant"] {
            if let existing = try externalRowEntry(
                sessionID: sessionID, requestID: requestID, role: role) {
                try validateExternalRetryMetadata(
                    existing: existing, sessionID: sessionID, requestID: requestID,
                    role: role, provider: provider, model: model, eligibility: eligibility)
            }
        }
    }

    /// An idempotent retry must preserve both the payload and its declared
    /// provenance. Provider/model are audit fields, and eligibility decides
    /// whether the external row may ever become retrievable; none can silently
    /// change while reusing the same (session, request, role) identity.
    private func validateExternalRetryMetadata(
        existing: (id: Int64, digest: String, provider: String?, model: String?, turnState: String),
        sessionID: String, requestID: String, role: String,
        provider: String, model: String?, eligibility: ChatTurnEligibility
    ) throws {
        let storedEligibility = existing.turnState == ChatTurnState.internalOperation.rawValue
            ? ChatTurnEligibility.internalOperation.rawValue : ChatTurnEligibility.ordinary.rawValue
        let incomingEligibility = eligibility.rawValue == ChatTurnEligibility.internalOperation.rawValue
            ? ChatTurnEligibility.internalOperation.rawValue : ChatTurnEligibility.ordinary.rawValue
        guard existing.provider == provider,
              existing.model == model,
              storedEligibility == incomingEligibility else {
            throw ExternalTurnProvenanceConflict(
                sessionID: sessionID, requestID: requestID, role: role,
                messageID: existing.id,
                storedProvider: existing.provider, incomingProvider: provider,
                storedModel: existing.model, incomingModel: model,
                storedEligibility: storedEligibility, incomingEligibility: incomingEligibility)
        }
    }
    private func externalRowID(
        sessionID: String, requestID: String, role: String
    ) throws -> Int64? {
        try externalRowEntry(sessionID: sessionID, requestID: requestID, role: role)?.id
    }

    /// Same idempotency identity, but the producer/model/standing metadata changed.
    /// This is distinct from a content conflict: provenance cannot be rewritten by retry.
    public struct ExternalTurnProvenanceConflict: Error, Equatable, CustomStringConvertible {
        public let sessionID: String
        public let requestID: String
        public let role: String
        public let messageID: Int64
        public let storedProvider: String?
        public let incomingProvider: String
        public let storedModel: String?
        public let incomingModel: String?
        public let storedEligibility: String
        public let incomingEligibility: String

        public var description: String {
            "provenance-conflict: \(sessionID)/\(requestID) \(role) " +
                "already recorded with provider=\(storedProvider ?? "unknown"), " +
                "model=\(storedModel ?? "unknown"), eligibility=\(storedEligibility); " +
                "retry carries provider=\(incomingProvider), " +
                "model=\(incomingModel ?? "unknown"), eligibility=\(incomingEligibility). " +
                "Use a new request id for a different upstream execution."
        }
    }
    /// Historical data can contain more than one external row for a single
    /// (session, request, role) identity. The verifier refuses to guess which
    /// row owns the turn or to promote rows it did not individually inspect.
    public struct ExternalTurnAmbiguousRows: Error, Equatable, CustomStringConvertible {
        public let sessionID: String
        public let requestID: String
        public let role: String
        public let rowCount: Int

        public var description: String {
            "ambiguous-external-turn: \(sessionID)/\(requestID) has \(rowCount) \(role) rows; "
                + "repair the duplicate history before verification"
        }
    }

    /// A different body is submitted under the same idempotency key.
    ///
    /// The idempotency key identifies this submission, not a mutable slot. Existing
    /// rows are compared by digest: equal means a retry; different means other
    /// content—reject, never overwrite the existing row or pretend later text was
    /// stored. `correctChatMessage` records the change; row and object stay intact.
    public struct ExternalTurnConflict: Error, Equatable, CustomStringConvertible {
        public let sessionID: String
        public let requestID: String
        public let role: String
        public let messageID: Int64
        public let storedDigest: String
        public let incomingDigest: String

        public var description: String {
            "content-conflict: \(sessionID)/\(requestID) \(role) already recorded as "
                + "\(storedDigest.prefix(12)) (message \(messageID)); this retry carries "
                + "\(incomingDigest.prefix(12)). Refusing to overwrite the stored text "
                + "or to report the later text as recorded. Amend it explicitly with "
                + "simigo_chat_correct (reason + actor) if the stored text is wrong."
        }
    }

    /// A correction record: which row, from what body to what body, why, and by whom.
    public struct ChatCorrectionRecord: Equatable, Sendable {
        public let correctionID: String
        public let messageID: Int64
        public let previousSHA256: String
        public let correctedSHA256: String
        public let reason: String
        public let actor: String
        public let correctedAt: String
        /// Digest this correction invalidates is deleted for recompute; nil if unmapped.
        public let invalidatedTurnIndex: Int?
    }

    public enum ChatCorrectionError: Error, Equatable, CustomStringConvertible {
        case unknownMessage(sessionID: String, requestID: String, role: String)
        case emptyReason
        case emptyActor

        public var description: String {
            switch self {
            case .unknownMessage(let sessionID, let requestID, let role):
                return "no \(role) line recorded for \(sessionID)/\(requestID)"
            case .emptyReason:
                return "a correction needs a reason: without one it is an overwrite"
            case .emptyActor:
                return "a correction needs an actor: somebody has to be accountable"
            }
        }
    }

    /// Explicitly corrects the body of a recorded row.
    ///
    /// Rejecting conflicts prevents silent overwrite; wrong content needs a legal entry
    /// point; else hidden, not corrected. This path does three things, erasing nothing:
    ///
    /// 1. The original row is not deleted; `is_objects` is immutable, so the original
    ///    object remains stored and is recorded in the correction row's
    ///    `previous_object_id` / `previous_sha256` (original text reads back as-is).
    /// 2. The correction event is recorded: new digest, reason, actor, and time.
    /// 3. Row pointer moves to the new object; reads and retrieval see corrected text.
    ///
    /// Event identity = sha256(message_id | new digest | reason): retrying the same
    /// correction is idempotent; different body or reason is a distinct correction.
    @discardableResult
    public func correctChatMessage(
        sessionID: String, requestID: String, role: String,
        correctedText: String, reason: String, actor: String, at: Date = Date()
    ) throws -> ChatCorrectionRecord {
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedActor = actor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedReason.isEmpty else { throw ChatCorrectionError.emptyReason }
        guard !trimmedActor.isEmpty else { throw ChatCorrectionError.emptyActor }
        let data = Data(correctedText.utf8)
        let digest = NativeSHA256.hexDigest(data)
        try ensureTurnDigestSourceSchema()
        return try transactionResult {
            let stmt = try prepare("""
            SELECT id, content_sha256, content_object_id FROM chat_messages
            WHERE session_id=? AND request_id=? AND role=?
            ORDER BY id DESC LIMIT 1;
            """)
            var found: (id: Int64, digest: String, objectID: String?)?
            do {
                defer { sqlite3_finalize(stmt) }
                try bind(stmt, 1, sessionID)
                try bind(stmt, 2, requestID)
                try bind(stmt, 3, role)
                if try stepRowOrDone(stmt) {
                    found = (
                        sqlite3_column_int64(stmt, 0),
                        sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
                        sqlite3_column_text(stmt, 2).map { String(cString: $0) })
                }
            }
            guard let row = found else {
                throw ChatCorrectionError.unknownMessage(
                    sessionID: sessionID, requestID: requestID, role: role)
            }
            let correctionID = NativeSHA256.hexDigest(
                Data("\(row.id)|\(digest)|\(trimmedReason)".utf8))
            let stamp = Self.stamp(at)
            if let existing = try correctionRecord(
                correctionID, sessionID: sessionID, requestID: requestID, role: role)
            {
                // Replay the persisted event, not a new receipt assembled from
                // the already-corrected message row or this retry's actor/time.
                // Derived digest invalidation remains idempotent.
                _ = try invalidateDigestIfChanged(
                    sessionID: sessionID, requestID: requestID)
                return ChatCorrectionRecord(
                    correctionID: existing.correctionID,
                    messageID: existing.messageID,
                    previousSHA256: existing.previousSHA256,
                    correctedSHA256: existing.correctedSHA256,
                    reason: existing.reason,
                    actor: existing.actor,
                    correctedAt: existing.correctedAt,
                    invalidatedTurnIndex: existing.invalidatedTurnIndex)
            }
            // Already this body text: don't emit an A-to-A change event.
            if digest == row.digest {
                // A corrected row's summary may still derive from the pre-correction body,
                // so it no longer represents this turn.
                // Rows never corrected pass through here untouched: no derived row is modified.
                let wasCorrected = try messageHasCorrection(row.id)
                return ChatCorrectionRecord(
                    correctionID: correctionID, messageID: row.id,
                    previousSHA256: row.digest, correctedSHA256: digest,
                    reason: trimmedReason, actor: trimmedActor, correctedAt: stamp,
                    invalidatedTurnIndex: wasCorrected
                        ? try invalidateDigestIfChanged(
                            sessionID: sessionID, requestID: requestID)
                        : nil)
            }
            let objectID = try ensureObject(data)
            try execBinding("""
            INSERT INTO chat_message_corrections(
                correction_id, message_id, previous_object_id, previous_sha256,
                corrected_object_id, corrected_sha256, reason, actor, corrected_at)
            VALUES(?,?,?,?,?,?,?,?,?);
            """) { s in
                try bind(s, 1, correctionID)
                try bind(s, 2, row.id)
                if let previous = row.objectID {
                    try bind(s, 3, previous)
                } else {
                    try bindNull(s, 3)
                }
                try bind(s, 4, row.digest)
                try bind(s, 5, objectID)
                try bind(s, 6, digest)
                try bind(s, 7, trimmedReason)
                try bind(s, 8, trimmedActor)
                try bind(s, 9, stamp)
            }
            try execBinding("""
            UPDATE chat_messages SET content_sha256=?, content_object_id=? WHERE id=?;
            """) { s in
                try bind(s, 1, digest)
                try bind(s, 2, objectID)
                try bind(s, 3, row.id)
            }
            // Append-only index: old entries keep the original object, new ones the corrected body.
            _ = try appendIndexEntryInTransaction(
                identity: "chat:\(sessionID)/\(row.id)", objectID: objectID)
            // The summary derives from the body: once the body changes, the old summary no
            // longer represents this turn. Kept in place, discovery paths would serve a stale
            // representation that still looks valid. Derived rows are not history — the body
            // and its correction records are — so delete it here and let the caller recompute.
            let invalidatedTurn = try invalidateTurnDigest(
                sessionID: sessionID, requestID: requestID)
            return ChatCorrectionRecord(
                correctionID: correctionID, messageID: row.id,
                previousSHA256: row.digest, correctedSHA256: digest,
                reason: trimmedReason, actor: trimmedActor, correctedAt: stamp,
                invalidatedTurnIndex: invalidatedTurn)
        }
    }

    /// The session a stored line was filed under, found by request id when the
    /// caller names no session. A correction that omits the name must still
    /// reach the row it describes; the request id is what identifies the round.
    public func chatSessionID(requestID: String, role: String) throws -> String? {
        let stmt = try prepare("""
        SELECT session_id FROM chat_messages
        WHERE request_id=? AND role=? ORDER BY id DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, requestID)
        try bind(stmt, 2, role)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// Deletes this turn's derived summary, keywords, and stale room/retry intent;
    /// returns the turn number, or nil when no turn-ledger mapping exists.
    private func invalidateTurnDigest(
        sessionID: String, requestID: String
    ) throws -> Int? {
        let stmt = try prepare("""
        SELECT turn_index FROM chat_turn_ledger WHERE session_id=? AND request_id=? LIMIT 1;
        """)
        var turn: Int?
        do {
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, requestID)
            if try stepRowOrDone(stmt) {
                turn = Int(sqlite3_column_int64(stmt, 0))
            }
        }
        guard let turn else { return nil }
        try deleteTurnDigest(sessionID: sessionID, turnIndex: turn)
        // These tables are lazily created. Clear them when present, but do not make
        // a first-time correction fail by assuming the room subsystem was opened.
        try clearSpaceAssignmentArtifacts(sessionID: sessionID, turnIndex: turn)
        return turn
    }

    /// Replaying a correction is a no-op for a digest that was regenerated from
    /// the exact current question and answer. Legacy digests without a receipt,
    /// and digests whose source hashes no longer match, are removed fail-closed.
    private func invalidateDigestIfChanged(
        sessionID: String, requestID: String
    ) throws -> Int? {
        var turn: Int?
        var sourceStillMatches = false
        do {
            let stmt = try prepare("""
            SELECT l.turn_index,
                   (SELECT s.question_sha256 FROM turn_digest_sources s
                     WHERE s.session_id=l.session_id AND s.turn_index=l.turn_index),
                   (SELECT s.answer_sha256 FROM turn_digest_sources s
                     WHERE s.session_id=l.session_id AND s.turn_index=l.turn_index),
                   (SELECT COUNT(*) FROM chat_messages m
                     WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                       AND m.role='user'),
                   (SELECT m.content_sha256 FROM chat_messages m
                     WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                       AND m.role='user' ORDER BY m.id DESC LIMIT 1),
                   (SELECT COUNT(*) FROM chat_messages m
                     WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                       AND m.role='assistant'),
                   (SELECT m.content_sha256 FROM chat_messages m
                     WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                       AND m.role='assistant' ORDER BY m.id DESC LIMIT 1),
                   (SELECT COUNT(*) FROM chat_messages m
                      JOIN is_objects o ON o.object_id=m.content_object_id
                     WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                       AND m.role='user'),
                   (SELECT COUNT(*) FROM chat_messages m
                      JOIN is_objects o ON o.object_id=m.content_object_id
                     WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                       AND m.role='assistant')
              FROM chat_turn_ledger l
             WHERE l.session_id=? AND l.request_id=?
             LIMIT 1;
            """)
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, requestID)
            if try stepRowOrDone(stmt) {
                turn = Int(sqlite3_column_int64(stmt, 0))
                func text(_ index: Int32) -> String? {
                    sqlite3_column_text(stmt, index).map { String(cString: $0) }
                }
                let sourceQuestion = text(1)
                let sourceAnswer = text(2)
                let questionRows = Int(sqlite3_column_int64(stmt, 3))
                let currentQuestion = text(4)
                let answerRows = Int(sqlite3_column_int64(stmt, 5))
                let currentAnswer = text(6)
                let readableQuestionRows = Int(sqlite3_column_int64(stmt, 7))
                let readableAnswerRows = Int(sqlite3_column_int64(stmt, 8))
                sourceStillMatches =
                    sourceQuestion != nil && sourceAnswer != nil
                    && questionRows == 1 && answerRows == 1
                    && readableQuestionRows == 1 && readableAnswerRows == 1
                    && sourceQuestion == currentQuestion
                    && sourceAnswer == currentAnswer
            }
        }
        guard let turn else { return nil }
        if sourceStillMatches { return nil }
        // The read statement is finalized before deleting on this connection.
        try deleteTurnDigest(sessionID: sessionID, turnIndex: turn)
        return turn
    }

    private func deleteTurnDigest(sessionID: String, turnIndex: Int) throws {
        try execBinding("""
        DELETE FROM turn_digests WHERE session_id=? AND turn_index=?;
        """) { stmt in
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, Int64(turnIndex))
        }
        try execBinding("""
        DELETE FROM turn_keywords WHERE session_id=? AND turn_index=?;
        """) { stmt in
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, Int64(turnIndex))
        }
        try execBinding("""
        DELETE FROM turn_digest_sources WHERE session_id=? AND turn_index=?;
        """) { stmt in
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, Int64(turnIndex))
        }
    }

    /// Current body of a row; corrected rows read back corrected. For summary recompute.
    public func chatMessageText(
        sessionID: String, requestID: String, role: String
    ) throws -> String? {
        let stmt = try prepare("""
        SELECT COALESCE(CAST(o.content AS TEXT), c.content)
        FROM chat_messages c
        LEFT JOIN is_objects o ON o.object_id = c.content_object_id
        WHERE c.session_id=? AND c.request_id=? AND c.role=?
        ORDER BY c.id DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, requestID)
        try bind(stmt, 3, role)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// How often this row changed, and what: original and corrections read together.
    public func chatCorrections(
        sessionID: String, requestID: String, role: String
    ) throws -> [ChatCorrectionRecord] {
        let stmt = try prepare("""
        SELECT k.correction_id, k.message_id, k.previous_sha256, k.corrected_sha256,
               k.reason, k.actor, k.corrected_at,
               (SELECT l.turn_index FROM chat_turn_ledger l
                 WHERE l.session_id = c.session_id AND l.request_id = c.request_id
                 LIMIT 1)
        FROM chat_message_corrections k
        JOIN chat_messages c ON c.id = k.message_id
        WHERE c.session_id=? AND c.request_id=? AND c.role=?
        ORDER BY k.corrected_at ASC, k.correction_id ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, requestID)
        try bind(stmt, 3, role)
        var rows: [ChatCorrectionRecord] = []
        while try stepRowOrDone(stmt) {
            func text(_ index: Int32) -> String {
                sqlite3_column_text(stmt, index).map { String(cString: $0) } ?? ""
            }
            // Turn number is not on correction rows (frozen table); ledger gives it at read time.
            rows.append(ChatCorrectionRecord(
                correctionID: text(0), messageID: sqlite3_column_int64(stmt, 1),
                previousSHA256: text(2), correctedSHA256: text(3),
                reason: text(4), actor: text(5), correctedAt: text(6),
                invalidatedTurnIndex: sqlite3_column_type(stmt, 7) == SQLITE_NULL
                    ? nil : Int(sqlite3_column_int64(stmt, 7))))
        }
        return rows
    }

    private func correctionRecord(
        _ correctionID: String, sessionID: String, requestID: String, role: String
    ) throws -> ChatCorrectionRecord? {
        let stmt = try prepare("""
        SELECT k.correction_id, k.message_id, k.previous_sha256, k.corrected_sha256,
               k.reason, k.actor, k.corrected_at,
               (SELECT l.turn_index FROM chat_turn_ledger l
                 WHERE l.session_id=c.session_id AND l.request_id=c.request_id
                 LIMIT 1)
          FROM chat_message_corrections k
          JOIN chat_messages c ON c.id=k.message_id
         WHERE k.correction_id=? AND c.session_id=? AND c.request_id=? AND c.role=?
         LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, correctionID)
        try bind(stmt, 2, sessionID)
        try bind(stmt, 3, requestID)
        try bind(stmt, 4, role)
        guard try stepRowOrDone(stmt) else { return nil }
        func text(_ index: Int32) -> String {
            sqlite3_column_text(stmt, index).map { String(cString: $0) } ?? ""
        }
        return ChatCorrectionRecord(
            correctionID: text(0),
            messageID: sqlite3_column_int64(stmt, 1),
            previousSHA256: text(2),
            correctedSHA256: text(3),
            reason: text(4),
            actor: text(5),
            correctedAt: text(6),
            invalidatedTurnIndex: sqlite3_column_type(stmt, 7) == SQLITE_NULL
                ? nil : Int(sqlite3_column_int64(stmt, 7)))
    }

    /// Whether this row was corrected: does its derived summary still match the body?
    private func messageHasCorrection(_ messageID: Int64) throws -> Bool {
        let stmt = try prepare(
            "SELECT 1 FROM chat_message_corrections WHERE message_id=? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, messageID)
        return try stepRowOrDone(stmt)
    }

    public struct ChatTurnProvenance: Equatable, Sendable {
        public let messageID: Int64
        public let sessionID: String
        public let role: String
        public let turnState: String
        public let sourceKind: String
        public let sourceProvider: String?
        public let requestID: String?
        public let verifiedAt: String?
        public let contentSHA256: String
        /// Ordinary standing is this row's own fact; whether a given request
        /// may consume it also depends on that request's scope.
        public var isEligible: Bool { turnState == "committed" }
    }

    /// Read back every line a request produced, with provenance and standing.
    /// Recorded rows are readable here without being eligible anywhere else.
    public func chatTurnProvenance(
        sessionID: String, requestID: String
    ) throws -> [ChatTurnProvenance] {
        try provenanceRows(
            where: "session_id=? AND request_id=?", sessionID, requestID)
    }

    /// Every line of a session in arrival order. Audit surfaces use this when
    /// the request id is not known in advance.
    public func chatTurnProvenance(
        sessionID: String
    ) throws -> [ChatTurnProvenance] {
        try provenanceRows(where: "session_id=?", sessionID)
    }

    private func provenanceRows(
        where clause: String, _ arguments: String...
    ) throws -> [ChatTurnProvenance] {
        let stmt = try prepare("""
        SELECT id, session_id, role, turn_state, source_kind, source_provider,
               request_id, verified_at, content_sha256
        FROM chat_messages
        WHERE \(clause) ORDER BY id;
        """)
        defer { sqlite3_finalize(stmt) }
        for (offset, argument) in arguments.enumerated() {
            try bind(stmt, Int32(offset + 1), argument)
        }
        var rows: [ChatTurnProvenance] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            rows.append(ChatTurnProvenance(
                messageID: sqlite3_column_int64(stmt, 0),
                sessionID: text(1) ?? "", role: text(2) ?? "",
                turnState: text(3) ?? "", sourceKind: text(4) ?? "",
                sourceProvider: text(5), requestID: text(6),
                verifiedAt: text(7), contentSHA256: text(8) ?? ""))
        }
        return rows
    }

    /// One completed external turn as text, for cross-carrier content dedupe.
    public struct ExternalTurnText: Sendable, Equatable {
        public let sessionID: String
        public let prompt: String
        public let answer: String
    }

    /// Whether this (session, request) pair already has its user row. The
    /// recorder is idempotent, so the caller needs this only to report an
    /// existing row as skipped rather than as newly written.
    public func externalTurnExists(sessionID: String, requestID: String) throws -> Bool {
        try externalRowID(sessionID: sessionID, requestID: requestID, role: "user") != nil
    }

    /// Every completed external turn whose session id begins with one of
    /// `prefixes`. The body is read back through `is_objects` because a
    /// committed row's inline `content` is emptied once it is object-addressed;
    /// comparing the emptied column would make every turn look different.
    ///
    /// This is a read-only aid for a carrier that re-describes history another
    /// carrier already delivered (an export of a session the native collector
    /// owns): identity by request id cannot see that duplication, only content
    /// can.
    public func externalTurnTexts(sessionPrefixes: [String]) throws -> [ExternalTurnText] {
        guard !sessionPrefixes.isEmpty else { return [] }
        let clause = sessionPrefixes.map { _ in "u.session_id LIKE ?" }
            .joined(separator: " OR ")
        let stmt = try prepare("""
        SELECT u.session_id,
               COALESCE(CAST(ou.content AS TEXT), u.content),
               COALESCE(CAST(oa.content AS TEXT), a.content)
        FROM chat_messages u
        JOIN chat_messages a
          ON a.session_id=u.session_id AND a.request_id=u.request_id
         AND a.role='assistant'
        LEFT JOIN is_objects ou ON ou.object_id=u.content_object_id
        LEFT JOIN is_objects oa ON oa.object_id=a.content_object_id
        WHERE u.role='user' AND u.source_kind='external' AND (\(clause));
        """)
        defer { sqlite3_finalize(stmt) }
        for (offset, prefix) in sessionPrefixes.enumerated() {
            try bind(stmt, Int32(offset + 1), prefix + "%")
        }
        var rows: [ExternalTurnText] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            rows.append(
                ExternalTurnText(sessionID: text(0), prompt: text(1), answer: text(2)))
        }
        return rows
    }

    // MARK: - MCP turn ledger

    /// What the ledger knows after recording one round number.
    ///
    /// `missing` is the number of round indices below the highest seen index
    /// that never arrived. It is a fact about calls, not about the agent's
    /// internals: a gap means the caller skipped a number it itself chose.
    public struct TurnLedgerReport: Sendable, Equatable {
        public let sessionID: String
        public let turnIndex: Int
        public let entered: Int
        public let highest: Int
        public let missing: [Int]
        /// Set when this round number already belongs to a different request.
        /// The ledger keeps the first owner; the second one is not silently
        /// merged, because two agents sharing a session id would otherwise
        /// lose a round each time their numbers collided.
        public let conflict: String?

        public var isContinuous: Bool { missing.isEmpty }

        func withConflict(_ owner: String) -> TurnLedgerReport {
            TurnLedgerReport(
                sessionID: sessionID, turnIndex: turnIndex, entered: entered,
                highest: highest, missing: missing, conflict: owner)
        }
    }

    public struct TurnSettlementDecision: Sendable, Equatable {
        public let turnIndex: Int?
        public let disposition: String
        public let basis: String
        public let evidence: String?

        public init(
            turnIndex: Int?, disposition: String, basis: String, evidence: String?
        ) {
            self.turnIndex = turnIndex
            self.disposition = disposition
            self.basis = basis
            self.evidence = evidence
        }

        public var schedulesDigest: Bool { turnIndex != nil && disposition == "accepted" }
    }

    public struct TurnDispositionRecord: Sendable, Equatable {
        public let requestID: String
        public let sourceTurnIndex: Int?
        public let canonicalTurnIndex: Int?
        public let disposition: String
        public let basis: String
        public let evidence: String?
    }

    public func turnDispositions(sessionID: String) throws -> [TurnDispositionRecord] {
        let stmt = try prepare("""
        SELECT request_id, source_turn_index, canonical_turn_index,
               disposition, basis, evidence
          FROM turn_dispositions WHERE session_id=? ORDER BY created_at, request_id;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        var rows: [TurnDispositionRecord] = []
        while try stepRowOrDone(stmt) {
            func optionalInt(_ index: Int32) -> Int? {
                sqlite3_column_type(stmt, index) == SQLITE_NULL
                    ? nil : Int(sqlite3_column_int64(stmt, index))
            }
            func optionalText(_ index: Int32) -> String? {
                sqlite3_column_text(stmt, index).map { String(cString: $0) }
            }
            rows.append(TurnDispositionRecord(
                requestID: optionalText(0) ?? "", sourceTurnIndex: optionalInt(1),
                canonicalTurnIndex: optionalInt(2), disposition: optionalText(3) ?? "",
                basis: optionalText(4) ?? "", evidence: optionalText(5)))
        }
        return rows
    }

    /// Settle identity, auxiliary folding and index allocation under one write lock.
    public func settleLiveTurn(
        sessionID: String,
        requestID: String,
        question: String,
        answer: String,
        declaredAux: Bool,
        transcriptAuxiliary: Bool,
        at: Date = Date(),
        window: TimeInterval = 15,
        reuseOnly: Bool = false
    ) throws -> TurnSettlementDecision {
        try transactionResult {
            let existing = try prepare("""
            SELECT turn_index FROM chat_turn_ledger
             WHERE session_id=? AND request_id=? LIMIT 1;
            """)
            defer { sqlite3_finalize(existing) }
            try bind(existing, 1, sessionID)
            try bind(existing, 2, requestID)
            if try stepRowOrDone(existing) {
                return TurnSettlementDecision(
                    turnIndex: Int(sqlite3_column_int64(existing, 0)),
                    disposition: "accepted", basis: "idempotent_ledger", evidence: nil)
            }

            let prior = try prepare("""
            SELECT source_turn_index, canonical_turn_index, disposition, basis, evidence
              FROM turn_dispositions WHERE session_id=? AND request_id=? LIMIT 1;
            """)
            defer { sqlite3_finalize(prior) }
            try bind(prior, 1, sessionID)
            try bind(prior, 2, requestID)
            if try stepRowOrDone(prior) {
                func optionalInt(_ index: Int32) -> Int? {
                    sqlite3_column_type(prior, index) == SQLITE_NULL
                        ? nil : Int(sqlite3_column_int64(prior, index))
                }
                func optionalText(_ index: Int32) -> String? {
                    sqlite3_column_text(prior, index).map { String(cString: $0) }
                }
                let storedDisposition = optionalText(2) ?? ""
                return TurnSettlementDecision(
                    turnIndex: storedDisposition == "accepted" ? optionalInt(1) : nil,
                    disposition: storedDisposition,
                    basis: optionalText(3) ?? "", evidence: optionalText(4))
            }

            let questionHash = TurnDigestText.sourceSHA256(question)
            let answerHash = TurnDigestText.sourceSHA256(answer)
            let candidate = try prepare("""
            SELECT l.turn_index, CAST(o.content AS TEXT)
              FROM chat_turn_ledger l
              JOIN chat_messages m
                ON m.session_id=l.session_id AND m.request_id=l.request_id
               AND m.role='assistant'
              JOIN is_objects o ON o.object_id=m.content_object_id
             WHERE l.session_id=? AND l.question_sha256=?
               AND \(Self.legacyTurnPredicate)
               AND l.seen_at>=?
             ORDER BY l.seen_at DESC, l.turn_index DESC LIMIT 1;
            """)
            defer { sqlite3_finalize(candidate) }
            try bind(candidate, 1, sessionID)
            try bind(candidate, 2, questionHash)
            // Zero-call reuse has no old/new distinction: nothing was generated this turn,
            // so nobody did new work. The time window applies only to retries of real
            // generation (same question and answer within 15 s count as one). Judging
            // reuse by that window would turn a replay outside it into a new turn, so
            // reuse matches the whole table: question and answer already on record is a replay.
            try bind(candidate, 3, Self.stamp(
                reuseOnly ? Date(timeIntervalSinceReferenceDate: 0)
                    : at.addingTimeInterval(-window)))
            var source: Int?
            if try stepRowOrDone(candidate) {
                source = Int(sqlite3_column_int64(candidate, 0))
                let candidateAnswer = sqlite3_column_text(candidate, 1)
                    .map { String(cString: $0) } ?? ""
                if !declaredAux && !transcriptAuxiliary,
                   TurnDigestText.sourceSHA256(candidateAnswer) != answerHash
                {
                    source = nil
                }
            } else if declaredAux || transcriptAuxiliary {
                try writeTurnDisposition(
                    sessionID: sessionID, requestID: requestID, sourceTurnIndex: nil,
                    canonicalTurnIndex: nil,
                    disposition: declaredAux ? "aux_header" : "fingerprint",
                    basis: declaredAux ? "declared_auxiliary" : "no_suggestion_transcript",
                    evidence: "canonical_question_sha256=\(questionHash);unmatched=1",
                    at: at)
                return TurnSettlementDecision(
                    turnIndex: nil,
                    disposition: declaredAux ? "aux_header" : "fingerprint",
                    basis: declaredAux ? "declared_auxiliary" : "no_suggestion_transcript",
                    evidence: "canonical_question_sha256=\(questionHash);unmatched=1")
            }

            if let source {
                let disposition = declaredAux ? "aux_header" : "fingerprint"
                let basis = declaredAux
                    ? "declared_auxiliary"
                    : (transcriptAuxiliary ? "no_suggestion_transcript" : "same_question_answer")
                let evidence =
                    "canonical_question_sha256=\(questionHash);answer_sha256=\(answerHash)"
                    + ";window_seconds=\(Int(window))"
                try writeTurnDisposition(
                    sessionID: sessionID, requestID: requestID, sourceTurnIndex: source,
                    canonicalTurnIndex: source, disposition: disposition, basis: basis,
                    evidence: evidence, at: at)
                return TurnSettlementDecision(
                    turnIndex: nil, disposition: disposition, basis: basis, evidence: evidence)
            }

            let highest = try prepare("""
            SELECT COALESCE(MAX(l.turn_index), 0) FROM chat_turn_ledger l
             WHERE l.session_id=? AND \(Self.legacyTurnPredicate);
            """)
            defer { sqlite3_finalize(highest) }
            try bind(highest, 1, sessionID)
            guard try stepRowOrDone(highest) else {
                throw DatabaseError.sql("settleLiveTurn: missing ledger maximum")
            }
            let turnIndex = Int(sqlite3_column_int64(highest, 0)) + 1
            let sourceTimeColumn = try columnExists("chat_turn_ledger", "source_time")
                ? "source_time" : "seen_at"
            try execBinding("""
            INSERT INTO chat_turn_ledger(
                session_id, turn_index, request_id, seen_at, question_sha256, \(sourceTimeColumn)
            ) VALUES(?,?,?,?,?,?);
            """) { stmt in
                try bind(stmt, 1, sessionID)
                try bind(stmt, 2, Int64(turnIndex))
                try bind(stmt, 3, requestID)
                try bind(stmt, 4, Self.stamp(at))
                try bind(stmt, 5, questionHash)
                try bind(stmt, 6, Self.isoUTC(at))
            }
            try execBinding("""
            UPDATE turn_dispositions
               SET source_turn_index=?, canonical_turn_index=?,
                   evidence='canonical_question_sha256=' || ? || ';canonical_turn_index=' || ?
             WHERE session_id=? AND source_turn_index IS NULL
               AND disposition IN ('aux_header', 'fingerprint')
               AND evidence LIKE ? AND created_at>=?;
            """) { stmt in
                try bind(stmt, 1, Int64(turnIndex))
                try bind(stmt, 2, Int64(turnIndex))
                try bind(stmt, 3, questionHash)
                try bind(stmt, 4, String(turnIndex))
                try bind(stmt, 5, sessionID)
                try bind(stmt, 6, "%canonical_question_sha256=\(questionHash);unmatched=1")
                try bind(stmt, 7, Self.stamp(at.addingTimeInterval(-window)))
            }
            return TurnSettlementDecision(
                turnIndex: turnIndex, disposition: "accepted",
                basis: "server_allocated", evidence: "canonical_question_sha256=\(questionHash)")
        }
    }

    private func writeTurnDisposition(
        sessionID: String, requestID: String, sourceTurnIndex: Int?,
        canonicalTurnIndex: Int?, disposition: String, basis: String,
        evidence: String?, at: Date
    ) throws {
        try execBinding("""
        INSERT INTO turn_dispositions(
            session_id, request_id, source_turn_index, canonical_turn_index,
            disposition, basis, evidence, created_at)
        VALUES(?,?,?,?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, requestID)
            if let sourceTurnIndex { try bind(stmt, 3, Int64(sourceTurnIndex)) }
            else { try bindNull(stmt, 3) }
            if let canonicalTurnIndex { try bind(stmt, 4, Int64(canonicalTurnIndex)) }
            else { try bindNull(stmt, 4) }
            try bind(stmt, 5, disposition)
            try bind(stmt, 6, basis)
            try bind(stmt, 7, evidence)
            try bind(stmt, 8, Self.stamp(at))
        }
    }

    /// Record that `turnIndex` arrived for `sessionID`, then report the ledger.
    /// Re-recording the same index is a no-op; the request id is kept from the
    /// first arrival so a retry cannot rewrite the round it named.
    public func recordTurnIndex(
        sessionID: String, turnIndex: Int, requestID: String, at: Date = Date()
    ) throws -> TurnLedgerReport {
        try transactionResult {
            if let owner = try turnLedgerOwner(sessionID: sessionID, turnIndex: turnIndex),
                owner != requestID
            {
                // Same slot, different owner. Refusing is the only honest
                // outcome: overwriting would rewrite history, and ignoring
                // would drop a round while the count still looked right.
                return try turnLedger(sessionID: sessionID, turnIndex: turnIndex)
                    .withConflict(owner)
            }
            // source_time is a backfill-tool column, not a migration one, so a new database
            // may lack it: write it when present, else fall back to four columns.
            if try columnExists("chat_turn_ledger", "source_time") {
                try execBinding("""
                INSERT OR IGNORE INTO chat_turn_ledger(
                    session_id, turn_index, request_id, seen_at, source_time
                ) VALUES(?,?,?,?,?);
                """) { stmt in
                    try bind(stmt, 1, sessionID)
                    try bind(stmt, 2, Int64(turnIndex))
                    try bind(stmt, 3, requestID)
                    try bind(stmt, 4, Self.stamp(at))
                    // Whoever records a turn knows when it happened: the timestamp lands with the write,
                    // no later recovery from source files. Format matches the backfill tool: UTC ISO,
                    // seen_at bit-exact for graph rebuilds, source_time human-readable. Two formats
                    // in one column would make the next backfill rewrite live rows.
                    try bind(stmt, 5, Self.isoUTC(at))
                }
                // History normalization does not happen here. A write writes only its own row:
                // scanning the whole table on every write pays history's debt on the normal path,
                // and that cost grows with history. That debt belongs to `backfillSourceTimes`
                // (once at startup or on demand), which already rewrites live rows per their seen_at.
            } else {
                try execBinding("""
                INSERT OR IGNORE INTO chat_turn_ledger(
                    session_id, turn_index, request_id, seen_at) VALUES(?,?,?,?);
                """) { stmt in
                    try bind(stmt, 1, sessionID)
                    try bind(stmt, 2, Int64(turnIndex))
                    try bind(stmt, 3, requestID)
                    try bind(stmt, 4, Self.stamp(at))
                }
            }
            return try turnLedger(sessionID: sessionID, turnIndex: turnIndex)
        }
    }

    private func turnLedgerOwner(sessionID: String, turnIndex: Int) throws -> String? {
        let stmt = try prepare("""
        SELECT request_id FROM chat_turn_ledger
        WHERE session_id=? AND turn_index=? LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turnIndex))
        guard try stepRowOrDone(stmt), let text = sqlite3_column_text(stmt, 0)
        else { return nil }
        return String(cString: text)
    }

    /// Read-only ledger state for one session and the round just recorded.
    public func turnLedger(
        sessionID: String, turnIndex: Int = 0
    ) throws -> TurnLedgerReport {
        let stmt = try prepare("""
        SELECT l.turn_index FROM chat_turn_ledger l
         WHERE l.session_id=? AND \(Self.legacyTurnPredicate)
         ORDER BY l.turn_index;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        var seen: [Int] = []
        while try stepRowOrDone(stmt) {
            seen.append(Int(sqlite3_column_int64(stmt, 0)))
        }
        let highest = seen.last ?? 0
        let present = Set(seen)
        let missing = highest > 0 ? (1...highest).filter { !present.contains($0) } : []
        return TurnLedgerReport(
            sessionID: sessionID, turnIndex: turnIndex, entered: seen.count,
            highest: highest, missing: missing, conflict: nil)
    }

    /// Result of backfilling the turn ledger for an imported session.
    public struct ImportedLedgerReport: Sendable, Equatable {
        /// Number of sessions backfilled this run (had candidates, no ledger rows before).
        public let sessionsFilled: Int
        /// Turns written by this backfill run, not the cumulative total.
        public let turnsInserted: Int
        /// External sessions skipped entirely because they already have turn numbers.
        public let sessionsKept: Int
        /// Sessions and messages this run cannot backfill because they lack request_id.
        public let sessionsUnkeyed: Int
        public let messagesUnkeyed: Int
        /// Total imported turns after backfill, including turns from earlier runs.
        public let importedTurnsTotal: Int
    }

    /// Backfill a turn ledger for bridge-imported historical sessions in arrival order.
    ///
    /// Backfill only external sessions with no ledger rows; skip sessions that already
    /// have turn numbers. MCP numbers are caller-chosen, imported numbers are derived;
    /// mixing both makes gaps no longer mean missing writes. Use origin, not prefix.
    ///
    /// Turn number is each request_id's first message rank ordered by (time, id).
    /// Write in one transaction; repeated calls are no-ops.
    @discardableResult
    public func backfillImportedTurnLedger() throws -> ImportedLedgerReport {
        try transactionResult {
            func count(_ sql: String) throws -> Int {
                let stmt = try prepare(sql)
                defer { sqlite3_finalize(stmt) }
                return try stepRowOrDone(stmt) ? Int(sqlite3_column_int64(stmt, 0)) : 0
            }
            let kept = try count("""
            SELECT COUNT(DISTINCT m.session_id) FROM chat_messages m
             WHERE m.source_kind='external'
               AND EXISTS (SELECT 1 FROM chat_turn_ledger l
                            WHERE l.session_id=m.session_id);
            """)
            let unkeyedSessions = try count("""
            SELECT COUNT(DISTINCT session_id) FROM chat_messages
             WHERE request_id IS NULL
               AND session_id NOT IN (SELECT session_id FROM chat_turn_ledger);
            """)
            let unkeyedMessages = try count("""
            SELECT COUNT(*) FROM chat_messages
             WHERE request_id IS NULL
               AND session_id NOT IN (SELECT session_id FROM chat_turn_ledger);
            """)
            let fillable = try count("""
            SELECT COUNT(DISTINCT session_id) FROM chat_messages
             WHERE source_kind='external' AND request_id IS NOT NULL
               AND session_id NOT IN (SELECT session_id FROM chat_turn_ledger);
            """)
            try rawExec( """
            INSERT INTO chat_turn_ledger(
                session_id, turn_index, request_id, seen_at, origin)
            SELECT b.session_id,
                   ROW_NUMBER() OVER (
                       PARTITION BY b.session_id ORDER BY b.first_at, b.first_id),
                   b.request_id,
                   (SELECT m.created_at FROM chat_messages m WHERE m.id=b.first_id),
                   'import'
              FROM (SELECT session_id, request_id,
                           MIN(CAST(created_at AS REAL)) AS first_at,
                           MIN(id) AS first_id
                      FROM chat_messages
                     WHERE source_kind='external' AND request_id IS NOT NULL
                       AND session_id NOT IN (SELECT session_id FROM chat_turn_ledger)
                     GROUP BY session_id, request_id) b;
            """)
            return ImportedLedgerReport(
                sessionsFilled: fillable,
                turnsInserted: Int(sqlite3_changes(handle)),
                sessionsKept: kept,
                sessionsUnkeyed: unkeyedSessions,
                messagesUnkeyed: unkeyedMessages,
                importedTurnsTotal: try count(
                    "SELECT COUNT(*) FROM chat_turn_ledger WHERE origin='import';"))
        }
    }

    /// Request id recorded for a turn in the ledger. Both imported and MCP turns read
    /// it here, so callers need not know how it is derived.
    public func turnLedgerRequestID(sessionID: String, turnIndex: Int) throws -> String? {
        let stmt = try prepare("""
        SELECT request_id FROM chat_turn_ledger
         WHERE session_id=? AND turn_index=? LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turnIndex))
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: c)
    }

    /// The session whose round arrived most recently, for a status display.
    public func latestTurnLedgerSessionID() throws -> String? {
        let stmt = try prepare("""
        SELECT session_id FROM chat_turn_ledger ORDER BY seen_at DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        guard try stepRowOrDone(stmt), let text = sqlite3_column_text(stmt, 0)
        else { return nil }
        return String(cString: text)
    }

    // MARK: - Project notes

    public struct InformationStatusPreflight: Equatable, Sendable {
        public struct Item: Equatable, Sendable {
            public let id: String
            public let ok: Bool
            public let detail: String
        }

        public let declaredSchemaVersion: Int
        public let schemaVersion: Int
        public let schemaMatch: Bool
        public let briefReadable: Bool
        public let dbWritable: Bool
        public let items: [Item]

        public var ok: Bool { items.allSatisfy(\.ok) }
    }

    public func informationStatusPreflight(
        databaseURL: URL,
        declaredSchemaVersion: Int = currentSchemaVersion,
        busyTimeoutMS: Int32 = 250
    ) -> InformationStatusPreflight {
        let actualSchemaVersion: Int
        let schemaDetail: String
        do {
            actualSchemaVersion = try schemaVersion()
            schemaDetail = "database schema \(actualSchemaVersion), declared \(declaredSchemaVersion)"
        } catch {
            actualSchemaVersion = 0
            schemaDetail = "schema version read failed: \(error)"
        }
        let schemaMatch = actualSchemaVersion == declaredSchemaVersion

        let briefKind = Self.scopedKind("brief", scope: Self.ownerNamespace)
        let briefReadable: Bool
        let briefDetail: String
        do {
            if let brief = try currentProjectNote(kind: briefKind) {
                _ = try readObject(brief.objectID)
                briefReadable = true
                briefDetail = "\(briefKind) object is readable"
            } else {
                briefReadable = false
                briefDetail = "\(briefKind) is absent"
            }
        } catch {
            briefReadable = false
            briefDetail = "\(briefKind) read failed: \(error)"
        }

        let writable = Self.probeWritable(at: databaseURL, busyTimeoutMS: busyTimeoutMS)
        let items = [
            InformationStatusPreflight.Item(
                id: "declared_schema_version", ok: declaredSchemaVersion > 0,
                detail: "declared schema version \(declaredSchemaVersion)"),
            InformationStatusPreflight.Item(
                id: "schema_match", ok: schemaMatch, detail: schemaDetail),
            InformationStatusPreflight.Item(
                id: "brief_readable", ok: briefReadable, detail: briefDetail),
            InformationStatusPreflight.Item(
                id: "db_writable", ok: writable.ok, detail: writable.detail),
        ]
        return InformationStatusPreflight(
            declaredSchemaVersion: declaredSchemaVersion,
            schemaVersion: actualSchemaVersion,
            schemaMatch: schemaMatch,
            briefReadable: briefReadable,
            dbWritable: writable.ok,
            items: items)
    }

    /// One recorded judgement. The row is immutable: a later note may supersede
    /// it, but nothing edits it, so the claim that was believed at a time stays
    /// readable after that time has passed.
    public struct ProjectNote: Equatable, Sendable {
        public let noteID: String
        public let kind: String
        public let claim: String
        public let supersedes: String?
        public let objectID: String
        public let recordedAt: String
        /// True when `claim` is an increment on top of `supersedes` rather than a
        /// restatement of the whole judgement. Readers of the current judgement
        /// never see a bare increment: `currentProjectNote` composes the chain
        /// first, so an append row only ever reaches callers through history.
        public let appended: Bool

        public init(
            noteID: String, kind: String, claim: String, supersedes: String?,
            objectID: String, recordedAt: String, appended: Bool = false
        ) {
            self.noteID = noteID
            self.kind = kind
            self.claim = claim
            self.supersedes = supersedes
            self.objectID = objectID
            self.recordedAt = recordedAt
            self.appended = appended
        }
    }

    /// Append a judgement of `kind` and supersede the current one of the same
    /// kind. "Current" is derived from the supersede pointers, never stored as a
    /// flag: a status bit is a second place that can disagree with the history.
    ///
    /// Recording a byte-identical claim again is a no-op — the object is already
    /// the current answer, so a second pointer would add history without adding
    /// a claim.
    @discardableResult
    public func recordProjectNote(
        kind: String, claim: String, append: Bool = false, at: Date = Date()
    ) throws -> (note: ProjectNote, superseded: String?, created: Bool) {
        let text = claim.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw DatabaseError.sql("project note claim is empty")
        }
        let trimmedKind = kind.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKind.isEmpty else {
            throw DatabaseError.sql("project note kind is empty")
        }
        return try transactionResult {
            let current = try currentProjectNote(kind: trimmedKind)
            // An increment has nothing to increment without a base: writing it as
            // a base would silently turn a delta into the whole judgement.
            if append, current == nil {
                throw DatabaseError.sql(
                    "project note append requires a base note of kind \(trimmedKind)")
            }
            let objectID = try ensureObject(Data(text.utf8))
            if let current, current.objectID == objectID {
                return (current, nil, false)
            }
            let noteID = UUID().uuidString
            let recordedAt = Self.stamp(at)
            try execBinding("""
            INSERT INTO project_notes(
                note_id, kind, claim, supersedes, object_id, recorded_at, append)
            VALUES(?,?,?,?,?,?,?);
            """) { stmt in
                try bind(stmt, 1, noteID)
                try bind(stmt, 2, trimmedKind)
                try bind(stmt, 3, text)
                try bind(stmt, 4, current?.noteID)
                try bind(stmt, 5, objectID)
                try bind(stmt, 6, recordedAt)
                try bind(stmt, 7, Int64(append ? 1 : 0))
            }
            let note = ProjectNote(
                noteID: noteID, kind: trimmedKind, claim: text,
                supersedes: current?.noteID, objectID: objectID,
                // The row keeps exactly what `stamp(at)` produced; the value
                // handed back obeys the same epoch contract every read does, so
                // a write and the read that follows cannot disagree.
                recordedAt: ProjectNoteEpoch.normalizedStamp(recordedAt),
                appended: append)
            return (note, current?.noteID, true)
        }
    }

    /// The note of `kind` that nothing later supersedes, if one was recorded.
    ///
    /// When the newest row is an increment, the chain behind it is composed here:
    /// the reader gets one judgement (base text followed by every increment in
    /// order), never a bare delta. Composition is a pure function of the stored
    /// rows, so the same history always renders the same bytes.
    public func currentProjectNote(kind: String) throws -> ProjectNote? {
        guard let head = try headProjectNote(kind: kind) else { return nil }
        guard head.appended else { return head }
        return try composedProjectNote(head: head)
    }

    /// The newest row of `kind`, exactly as stored. Composition starts here so a
    /// caller never walks a chain that was already composed.
    private func headProjectNote(kind: String) throws -> ProjectNote? {
        // Migrations that fold legacy kinds (v48/v49) read notes while the store
        // is still below v66, where `append` does not exist yet. Reading is a
        // pure observation either way; only the composition differs.
        guard try projectNotesHaveAppendColumn() else {
            let legacy = try prepare("""
            SELECT note_id, kind, claim, supersedes, object_id, recorded_at
              FROM project_notes
             WHERE kind = ?
               AND note_id NOT IN (
                   SELECT supersedes FROM project_notes WHERE supersedes IS NOT NULL)
             ORDER BY rowid DESC LIMIT 1;
            """)
            defer { sqlite3_finalize(legacy) }
            try bind(legacy, 1, kind)
            guard try stepRowOrDone(legacy) else { return nil }
            return projectNote(from: legacy)
        }
        let stmt = try prepare("""
        SELECT note_id, kind, claim, supersedes, object_id, recorded_at, append
          FROM project_notes
         WHERE kind = ?
           AND note_id NOT IN (
               SELECT supersedes FROM project_notes WHERE supersedes IS NOT NULL)
         ORDER BY rowid DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, kind)
        guard try stepRowOrDone(stmt) else { return nil }
        return projectNote(from: stmt, appended: sqlite3_column_int64(stmt, 6) != 0)
    }

    private func projectNotesHaveAppendColumn() throws -> Bool {
        try columnExists("project_notes", "append")
    }

    /// Compose `base + increments`. Bounded: a corrupt or circular chain stops at
    /// `limit` rows instead of walking forever.
    private func composedProjectNote(
        head: ProjectNote, limit: Int = 512
    ) throws -> ProjectNote {
        var chain: [ProjectNote] = [head]
        var cursor = head
        var steps = 0
        while cursor.appended, let previousID = cursor.supersedes, steps < limit {
            steps += 1
            guard let previous = try projectNoteByID(previousID) else { break }
            chain.append(previous)
            cursor = previous
        }
        let claim = chain.reversed().map(\.claim).joined(separator: "\n\n")
        return ProjectNote(
            noteID: head.noteID, kind: head.kind, claim: claim,
            supersedes: nil, objectID: head.objectID,
            recordedAt: head.recordedAt, appended: true)
    }

    private func projectNoteByID(_ noteID: String) throws -> ProjectNote? {
        guard try projectNotesHaveAppendColumn() else { return nil }
        let stmt = try prepare("""
        SELECT note_id, kind, claim, supersedes, object_id, recorded_at, append
          FROM project_notes WHERE note_id = ? LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, noteID)
        guard try stepRowOrDone(stmt) else { return nil }
        return projectNote(from: stmt, appended: sqlite3_column_int64(stmt, 6) != 0)
    }

    /// What the current judgement is made of: base characters, how many
    /// increments, and how large the last one was relative to the whole.
    /// Reported after a write so a rewrite is visible as a rewrite.
    public func projectNoteComposition(
        kind: String
    ) throws -> (baseChars: Int, appends: Int, assembledChars: Int, lastIncrementChars: Int)? {
        guard let head = try headProjectNote(kind: kind) else { return nil }
        var chain: [ProjectNote] = [head]
        var cursor = head
        var steps = 0
        while cursor.appended, let previousID = cursor.supersedes, steps < 512 {
            steps += 1
            guard let previous = try projectNoteByID(previousID) else { break }
            chain.append(previous)
            cursor = previous
        }
        let ordered = Array(chain.reversed())
        let baseChars = ordered.first?.claim.count ?? 0
        let appends = max(0, ordered.count - 1)
        let assembled = ordered.map(\.claim).joined(separator: "\n\n").count
        return (
            baseChars: baseChars,
            appends: appends,
            assembledChars: assembled,
            lastIncrementChars: appends > 0 ? (ordered.last?.claim.count ?? 0) : 0
        )
    }

    /// Newest first. The whole history of a kind is what makes a changed
    /// judgement visible as a change instead of as a fact that was always so.
    public func projectNoteHistory(
        kind: String, limit: Int = 20
    ) throws -> [ProjectNote] {
        let stmt = try prepare("""
        SELECT note_id, kind, claim, supersedes, object_id, recorded_at
          FROM project_notes WHERE kind = ? ORDER BY rowid DESC LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, kind)
        try bind(stmt, 2, Int64(max(limit, 1)))
        var notes: [ProjectNote] = []
        while try stepRowOrDone(stmt) { notes.append(projectNote(from: stmt)) }
        return notes
    }

    /// Read judgements by note_id prefix (`GET /v1/simigo/notes?note_id=…`). Prefix matching lets
    /// a caller open the original with only the first 8 chars; newest first.
    public func projectNotesMatching(
        prefix: String, limit: Int = 5
    ) throws -> [ProjectNote] {
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let stmt = try prepare("""
        SELECT note_id, kind, claim, supersedes, object_id, recorded_at
          FROM project_notes
         WHERE note_id LIKE ? ESCAPE '\\'
         ORDER BY rowid DESC LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, Self.likeEscaped(trimmed.uppercased()) + "%")
        try bind(stmt, 2, Int64(max(limit, 1)))
        var notes: [ProjectNote] = []
        while try stepRowOrDone(stmt) { notes.append(projectNote(from: stmt)) }
        return notes
    }

    public func projectNoteCount(kind: String) throws -> Int {
        let stmt = try prepare("SELECT COUNT(*) FROM project_notes WHERE kind = ?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, kind)
        guard try stepRowOrDone(stmt) else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Append watermark of the notes that can rank, for the demand basis.
    ///
    /// Notes are a ranked source but no other basis component covers them: a
    /// new judgement changes what `projectNotesMatchingAny` returns while the
    /// chat and settlement watermarks stay put, which made an already settled
    /// demand refuse as "cached retrieval result diverges" until a different
    /// question was asked. `rowid` is append-only here and `COUNT(*)` also
    /// notices the one historical delete (v49).
    ///
    /// Rolling digests are excluded because ranking excludes them: rewriting a
    /// digest each few minutes must not mint a new demand id.
    public func projectNoteRankingWatermark() throws -> (count: Int, maxRowID: Int64) {
        let stmt = try prepare("""
        SELECT COUNT(*), COALESCE(MAX(rowid), 0) FROM project_notes
         WHERE substr(kind, 1, instr(kind || '@', '@') - 1) <> 'digest';
        """)
        defer { sqlite3_finalize(stmt) }
        guard try stepRowOrDone(stmt) else { return (0, 0) }
        return (Int(sqlite3_column_int64(stmt, 0)), sqlite3_column_int64(stmt, 1))
    }

    /// Read judgements by keyword; return only the newest row per kind.
    ///
    /// Judgements are excluded from object-projection ranking: one brief rewrite leaves
    /// several full-text generations, each taking a slot; a multi-word query can push
    /// every current judgement out of results. History stays; default is current-only.
    public func projectNotesMatchingAny(
        terms: [String], limit: Int = 6
    ) throws -> [ProjectNote] {
        let terms = terms.filter { !$0.isEmpty }
        guard !terms.isEmpty else { return [] }
        var alternatives: [String] = []
        var binds: [String] = []
        for term in terms {
            alternatives.append("p.claim LIKE ? ESCAPE '\\'")
            binds.append("%" + Self.likeEscaped(term) + "%")
        }
        let sql = """
        SELECT p.note_id, p.kind, p.claim, p.supersedes, p.object_id, p.recorded_at
          FROM project_notes p
         WHERE (\(alternatives.joined(separator: " OR ")))
           -- digest 是机械滚动摘录，不是判断：它每轮重写一次，正文与轮次账本
           -- 重复。放进判断通道就会把真正的判断和事实挤下去（2026-12-01 实测：
           -- 一条滚动摘录排到了事实本体前面）。
           AND substr(p.kind, 1, instr(p.kind || '@', '@') - 1) <> 'digest'
           AND p.rowid = (
               SELECT MAX(q.rowid) FROM project_notes q
                WHERE substr(q.kind, 1, instr(q.kind || '@', '@') - 1)
                    = substr(p.kind, 1, instr(p.kind || '@', '@') - 1))
         ORDER BY p.rowid DESC
         LIMIT ?;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (idx, value) in binds.enumerated() {
            try bind(stmt, Int32(idx + 1), value)
        }
        try bind(stmt, Int32(binds.count + 1), Int64(max(limit, 1)))
        var notes: [ProjectNote] = []
        while try stepRowOrDone(stmt) { notes.append(projectNote(from: stmt)) }
        return notes
    }

    /// Current entries for kinds starting with `prefix` (`brief`, `brief@codex`, …).
    /// Only all-kinds callers use this; default is per client; cross-client explicit.
    public func currentProjectNotes(kindPrefix: String) throws -> [ProjectNote] {
        let stmt = try prepare("""
        SELECT note_id, kind, claim, supersedes, object_id, recorded_at
          FROM project_notes
         WHERE kind LIKE ? || '%'
           AND note_id NOT IN (
               SELECT supersedes FROM project_notes WHERE supersedes IS NOT NULL)
         ORDER BY kind;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, kindPrefix)
        var notes: [ProjectNote] = []
        while try stepRowOrDone(stmt) { notes.append(projectNote(from: stmt)) }
        return notes
    }

    /// Material recorded after the judgement was written, oldest first.
    ///
    /// Material a judgement has not accounted for yet. Any kind counts: handoff must
    /// answer what this judgement has not included, so decision, status, and window are
    /// all material. Excluding window would let decisions bypass handoff and leave
    /// readers on a stale list. Exclude rolling digests (`digest*`): they refresh each
    /// five minutes, are process noise, and would drown out new decisions.
    ///
    /// It is returned as a list and never merged into the judgement: the reader
    /// still has to decide what, if anything, the new material changes.
    /// `recorded_at` is Core Data seconds, so both sides are compared as REAL
    /// rather than as text — through `ProjectNoteEpoch.recordedAtSQL()`, because
    /// rows written out-of-band in Unix seconds would otherwise outrank every
    /// well-formed row forever and pin `stale` to true.
    public func projectNotesNewerThan(
        than recordedAt: String, scope: String
    ) throws -> [ProjectNote] {
        let stmt = try prepare("""
        SELECT note_id, kind, claim, supersedes, object_id, recorded_at
          FROM project_notes
         WHERE kind LIKE '%@' || ?
           AND kind NOT LIKE 'digest%'
           AND \(ProjectNoteEpoch.recordedAtSQL()) > CAST(? AS REAL)
         ORDER BY \(ProjectNoteEpoch.recordedAtSQL()) ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, scope)
        try bind(stmt, 2, ProjectNoteEpoch.normalizedStamp(recordedAt))
        var notes: [ProjectNote] = []
        while try stepRowOrDone(stmt) { notes.append(projectNote(from: stmt)) }
        return notes
    }

    public func projectNotesNewerThan(than recordedAt: String) throws -> [ProjectNote] {
        let stmt = try prepare("""
        SELECT note_id, kind, claim, supersedes, object_id, recorded_at
          FROM project_notes
         WHERE kind NOT LIKE 'digest%'
           AND \(ProjectNoteEpoch.recordedAtSQL()) > CAST(? AS REAL)
         ORDER BY \(ProjectNoteEpoch.recordedAtSQL()) ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, ProjectNoteEpoch.normalizedStamp(recordedAt))
        var notes: [ProjectNote] = []
        while try stepRowOrDone(stmt) { notes.append(projectNote(from: stmt)) }
        return notes
    }

    /// Dynamic handoff: summaries of the most recent turns form a rolling excerpt.
    ///
    /// Not a judgment and no substitute for the brief: the brief states current
    /// state, this list states what happened recently, each entry timestamped,
    /// old ones rolling off. Source is IS's own `turn_digests`, already condensed.
    ///
    /// The time gate throttles, it does not sharpen: one round writes one digest per
    /// role; unchanged content is skipped so the supersede chain gains no empty row.
    @discardableResult
    public func refreshRollingDigest(
        scope: String? = nil, limit: Int = 10,
        minimumInterval: TimeInterval = 300, at now: Date = Date()
    ) throws -> ProjectNote? {
        let kind = Self.scopedKind("digest", scope: scope)
        let current = try currentProjectNote(kind: kind)
        if let current, let recorded = Double(current.recordedAt),
           now.timeIntervalSinceReferenceDate - recorded < minimumInterval {
            return nil
        }
        let rows = try recentDigests(limit: max(limit, 1), scope: scope)
        guard !rows.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        var lines = ["动态交接 · 最近 \(rows.count) 轮 · 自动摘录，含时刻，不得当现值"]
        for row in rows {
            let when = Double(row.createdAt).map {
                formatter.string(from: Date(timeIntervalSinceReferenceDate: $0))
            } ?? row.createdAt
            let head = String(
                (row.digest.split(separator: "\n").first.map(String.init) ?? "")
                    .prefix(120))
            lines.append("- \(when) \(row.sessionID) t\(row.turnIndex) · \(head)")
        }
        let claim = lines.joined(separator: "\n")
        if claim == current?.claim { return nil }
        return try recordProjectNote(kind: kind, claim: claim, at: now).note
    }

    /// Every note lives in a namespace: `owner` for all first-party/local work,
    /// the 64-hex bearer digest for an external MCP client. There is no
    /// scope-less shared note and no per-provider twin — an absent scope is the
    /// local owner, not a third place a judgement can hide.
    public static func scopedKind(_ kind: String, scope: String?) -> String {
        let effectiveScope: String
        if let scope, !scope.isEmpty, scope != "all" {
            effectiveScope = scope
        } else {
            effectiveScope = ownerNamespace
        }
        let baseKind = kind.split(separator: "@", maxSplits: 1).first.map(String.init) ?? kind
        return "\(baseKind)@\(effectiveScope)"
    }

    func normalizeProjectNoteKindsV52() throws {
        struct DirtyKind {
            let noteID: String
            let kind: String
            let normalizedKind: String
            let claimSHA256: String
            let objectID: String
            let supersedes: String?
            let recordedAt: String
        }

        let stmt = try prepare("""
        SELECT note_id, kind, claim, object_id, supersedes, recorded_at
          FROM project_notes
         WHERE length(kind) - length(replace(kind, '@', '')) > 1
         ORDER BY rowid;
        """)
        defer { sqlite3_finalize(stmt) }
        var rows: [DirtyKind] = []
        while try stepRowOrDone(stmt) {
            let noteID = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let kind = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let claim = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            let objectID = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
            let supersedes = sqlite3_column_text(stmt, 4).map { String(cString: $0) }
            let recordedAt = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
            let parts = kind.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[1] == parts[2], !parts[0].isEmpty,
                  !parts[1].isEmpty
            else {
                throw DatabaseError.migrationMismatch(
                    "unsupported project note kind shape: \(kind) (\(noteID))")
            }
            rows.append(DirtyKind(
                noteID: noteID, kind: kind,
                normalizedKind: "\(parts[0])@\(parts[1])",
                claimSHA256: NativeSHA256.hexDigest(Data(claim.utf8)),
                objectID: objectID, supersedes: supersedes,
                recordedAt: recordedAt))
        }

        let beforeJSON = try Self.canonicalJSON(rows.map {
            [
                "note_id": $0.noteID, "kind": $0.kind,
                "claim_sha256": $0.claimSHA256, "object_id": $0.objectID,
                "supersedes": $0.supersedes ?? "", "recorded_at": $0.recordedAt,
            ]
        })
        let bodyJSON = try Self.canonicalJSON(rows.map {
            [
                "note_id": $0.noteID, "claim_sha256": $0.claimSHA256,
                "object_id": $0.objectID, "supersedes": $0.supersedes ?? "",
                "recorded_at": $0.recordedAt,
            ]
        })
        let beforeSHA256 = NativeSHA256.hexDigest(Data(beforeJSON.utf8))
        let bodySHA256 = NativeSHA256.hexDigest(Data(bodyJSON.utf8))

        for row in rows {
            let changed = try execBinding(
                "UPDATE project_notes SET kind=? WHERE note_id=? AND kind=?;"
            ) { stmt in
                try bind(stmt, 1, row.normalizedKind)
                try bind(stmt, 2, row.noteID)
                try bind(stmt, 3, row.kind)
            }
            guard changed == 1 else {
                throw DatabaseError.migrationMismatch(
                    "project note kind update changed \(changed) rows: \(row.noteID)")
            }
        }

        let remaining = try prepare("""
        SELECT COUNT(*) FROM project_notes
         WHERE length(kind) - length(replace(kind, '@', '')) > 1;
        """)
        defer { sqlite3_finalize(remaining) }
        guard try stepRowOrDone(remaining) else {
            throw DatabaseError.migrationMismatch("project note kind count missing")
        }
        let afterCount = Int(sqlite3_column_int64(remaining, 0))
        guard afterCount == 0 else {
            throw DatabaseError.migrationMismatch(
                "project note kinds still contain multiple suffixes: \(afterCount)")
        }
        let result = try Self.canonicalJSON([
            "before_count": rows.count, "after_count": afterCount,
            "before_sha256": beforeSHA256, "body_sha256": bodySHA256,
        ])
        try execBinding("""
        INSERT INTO migration_receipts(
            source_kind, source_digest, result, rows_imported, completed_at)
        VALUES(?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, "project_note_kind_normalization_v52")
            try bind(stmt, 2, beforeSHA256)
            try bind(stmt, 3, result)
            try bind(stmt, 4, Int64(rows.count))
            try bind(stmt, 5, Self.stamp(Date()))
        }
    }

    /// MCP session resolves to its bearer digest; every first-party non-MCP session resolves to owner.
    public static func clientScope(ofSession sessionID: String) -> String? {
        // MCP sessions are namespaced as mcp-<64-char bearer digest>-<agent session>.
        if sessionID.hasPrefix("mcp-") {
            let remainder = sessionID.dropFirst("mcp-".count)
            guard let separator = remainder.firstIndex(of: "-") else { return nil }
            let identity = String(remainder[..<separator])
            guard identity.range(
                of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
            else { return nil }
            return identity
        }
        // Every non-MCP session is first-party/local and belongs to owner.
        // Agent product names are provenance, not identity boundaries.
        return Self.ownerNamespace
    }

    private struct RecentDigest {
        let sessionID: String
        let turnIndex: Int
        let digest: String
        let createdAt: String
    }

    private func recentDigests(
        limit: Int, scope: String?
    ) throws -> [RecentDigest] {
        let sessionPrefix: String?
        if let scope {
            if scope == Self.ownerNamespace {
                // Local owner includes all first-party sessions, never MCP.
                sessionPrefix = "__owner__"
            } else if scope.range(
                of: "^[0-9a-f]{64}$", options: .regularExpression) != nil {
                sessionPrefix = "mcp-\(scope)-%"
            } else {
                return []
            }
        } else {
            sessionPrefix = nil
        }
        let filtered = sessionPrefix == "__owner__"
            ? "WHERE session_id NOT LIKE 'mcp-%'"
            : (sessionPrefix == nil ? "" : "WHERE session_id LIKE ?")
        let stmt = try prepare("""
        SELECT session_id, turn_index, digest, created_at FROM turn_digests
         \(filtered)
         ORDER BY CAST(created_at AS REAL) DESC LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        var slot: Int32 = 1
        if let sessionPrefix, sessionPrefix != "__owner__" {
            try bind(stmt, slot, sessionPrefix)
            slot += 1
        }
        try bind(stmt, slot, Int64(limit))
        var rows: [RecentDigest] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            rows.append(RecentDigest(
                sessionID: text(0), turnIndex: Int(sqlite3_column_int64(stmt, 1)),
                digest: text(2), createdAt: text(3)))
        }
        return rows.reversed()
    }

    private func projectNote(
        from stmt: OpaquePointer, appended: Bool = false
    ) -> ProjectNote {
        func text(_ i: Int32) -> String {
            sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
        }
        let supersedes = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
        return ProjectNote(
            noteID: text(0), kind: text(1), claim: text(2), supersedes: supersedes,
            // The one place a stored `recorded_at` becomes a `ProjectNote`:
            // normalizing here fixes every reader (display, `newer_notes`,
            // the digest throttle) without rewriting the append-only row.
            objectID: text(4),
            recordedAt: ProjectNoteEpoch.normalizedStamp(text(5)),
            appended: appended)
    }

    /// Most recent local user row of a session, if it has one. This is used
    /// only for identical internal-operation bookkeeping suppression; ordinary
    /// local turns never adopt a row created by another request.
    private func lastUserMessage(
        sessionID: String
    ) throws -> (messageID: Int64, digest: String, state: String)? {
        let stmt = try prepare("""
        SELECT id, content_sha256, turn_state FROM chat_messages
        WHERE session_id=? AND role='user' AND source_kind='local'
        ORDER BY id DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        guard try stepRowOrDone(stmt),
            let text = sqlite3_column_text(stmt, 1)
        else { return nil }
        let state = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
        return (sqlite3_column_int64(stmt, 0), String(cString: text), state)
    }

    public struct ChatMessageRow: Equatable, Sendable {
        public let sessionID: String
        public let role: String
        public let content: String
        public let model: String?
        public let contentSHA256: String
        public let createdAt: String
    }

    public func listChatMessages(sessionID: String? = nil, limit: Int = 500) throws -> [ChatMessageRow] {
        let base = """
        SELECT c.session_id, c.role,
               COALESCE(CAST(o.content AS TEXT), c.content),
               c.model, c.content_sha256, c.created_at
        FROM chat_messages c
        LEFT JOIN is_objects o ON o.object_id=c.content_object_id
        """
        let sql = sessionID == nil
            ? base + " ORDER BY c.id DESC LIMIT \(limit);"
            : base + " WHERE c.session_id="
                + Self.sqlQuotedLiteral(sessionID!)
                + " ORDER BY c.id ASC LIMIT \(limit);"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var rows: [ChatMessageRow] = []
        while try stepRowOrDone(stmt) {
            func col(_ i: Int32) -> String {
                guard let c = sqlite3_column_text(stmt, i) else { return "" }
                return String(cString: c)
            }
            rows.append(ChatMessageRow(
                sessionID: col(0), role: col(1), content: col(2),
                model: col(3).isEmpty ? nil : col(3),
                contentSHA256: col(4), createdAt: col(5)))
        }
        return rows
    }

    public struct ChatHit: Equatable, Sendable, Codable {
        public let sessionID: String
        public let messageID: Int64
        public let role: String
        public let lineNo: Int
        public let lineText: String
        public let contentSHA256: String
        public let createdAt: String
    }

    /// Conversation retrieval: chat messages belong to the information space once
    /// persisted; keyword hits feed a demand's inputs, and only stored rows are read.
    public func searchChatMessages(
        query: String, sessionID: String? = nil, limit: Int = 200
    ) throws -> [ChatHit] {
        guard !query.isEmpty, limit > 0 else { return [] }
        var sql = """
        SELECT c.session_id, c.id, c.role,
               COALESCE(CAST(o.content AS TEXT), c.content),
               c.content_sha256, c.created_at
        FROM chat_messages c
        LEFT JOIN is_objects o ON o.object_id=c.content_object_id
        WHERE c.turn_state='committed'
        """
        if let sessionID {
            sql += " AND c.session_id=" + Self.sqlQuotedLiteral(sessionID)
        }
        sql += " ORDER BY c.session_id, c.id;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var hits: [ChatHit] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            let session = text(0) ?? ""
            let messageID = sqlite3_column_int64(stmt, 1)
            let role = text(2) ?? ""
            guard let body = text(3),
                NativeSHA256.hexDigest(Data(body.utf8)) == (text(4) ?? "")
            else { continue }
            for (idx, line) in body.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where line.localizedCaseInsensitiveContains(query) {
                hits.append(ChatHit(
                    sessionID: session, messageID: messageID, role: role,
                    lineNo: idx + 1, lineText: String(line.prefix(200)),
                    contentSHA256: text(4) ?? "", createdAt: text(5) ?? ""))
                if hits.count >= limit { return hits }
            }
        }
        return hits
    }

    public struct ChatIndexRow: Equatable, Sendable {
        public let sessionID: String
        public let messageID: Int64
        public let role: String
        public let content: String
        public let contentSHA256: String
        public let createdAt: String
        public var itemID: String { "chat:\(sessionID)/\(messageID)" }
    }

    /// Session scoping shared by every chat projection below. Ids are inlined
    /// as quoted literals, matching the rest of this file.
    /// SQL string literal with the single quote doubled — the one escaping rule
    /// for the few dynamic fragments that bind() cannot express.
    static func sqlQuotedLiteral(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }

    private func sessionClause(_ sessionIDs: [String]?) -> String {
        guard let sessionIDs, !sessionIDs.isEmpty else { return "" }
        let quoted = sessionIDs.map(Self.sqlQuotedLiteral)
        return " AND c.session_id IN (\(quoted.joined(separator: ",")))"
    }

    /// Eligible chat messages as demand inputs, with their settled digest.
    /// Eligibility is the turn's own completion (`commitChatTurn`), not mere
    /// presence in the live table: another request's in-flight user text and a
    /// cancelled turn's input are conversation lines without semantic standing.
    ///
    /// `matchingAny` is a prefilter, never a filter: it drops rows that cannot
    /// mention any term, so every row kept here still has to survive the
    /// per-line `citationSnippet` byte scan. SQLite's default LIKE folds
    /// exactly the ASCII bytes `foldedASCII` folds and leaves every other byte
    /// alone, so the dropped set is provably empty of citations. It stays in
    /// SQL because materializing the whole space into Swift strings to find a
    /// few hundred hits costs far more than evaluating the same predicate in C.
    ///
    /// Words of 3+ characters use the `is_objects_fts` trigram index; 1–2
    /// character words build no trigram fragment and fall back to the LIKE full
    /// scan. Both paths yield the same hit set: the index covers only rows
    /// attached to is_objects, objectless rows still take LIKE, and their union
    /// is the complete hit set. The 3-character floor comes from trigrams,
    /// counted in Characters.
    static func isFTSEligible(_ term: String) -> Bool {
        term.count >= 3
    }

    /// FTS5 string literal: double-quoting the whole string makes it a phrase, and
    /// inner double quotes are doubled. Quoted, `%`, `_`, parens and colons are plain.
    static func ftsPhrase(_ term: String) -> String {
        "\"" + term.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// LIKE escaping, paired with `ESCAPE '\'`: wildcards are literal here.
    static func likeEscaped(_ term: String) -> String {
        term
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// Retrieval row for one round's digest. The digest is an index, not the source
    /// text: a hit locates the round by `sessionID + turnIndex`, the bytes cited stay
    /// that round's source object (`answerObjectID`), and the line shown to a human
    /// is the digest itself.
    struct TurnDigestIndexRow: Sendable {
        let sessionID: String
        let turnIndex: Int
        let digest: String
        let keywords: String
        let answerObjectID: String?
        /// The round's own stamp, so a reader can say which round is later.
        let recordedAt: String
    }

    /// Both the digest text and the keywords participate in matching. Row count is
    /// one person's turn volume (382 rows), so this uses LIKE with no extra index.
    func turnDigestRows(matchingAny: [String]?) throws -> [TurnDigestIndexRow] {
        var rows: [TurnDigestIndexRow] = []
        try forEachTurnDigestRow(matchingAny: matchingAny) { rows.append($0) }
        return rows
    }

    /// Visit matching turn digests one row at a time; SQL errors propagate at the
    /// exact cursor boundary instead of being converted into a partial result.
    func forEachTurnDigestRow(
        matchingAny: [String]?, sessionIDs: [String]? = nil,
        newestFirst: Bool = false, limit: Int? = nil,
        _ body: (TurnDigestIndexRow) throws -> Void
    ) throws {
        let terms = (matchingAny ?? []).filter { !$0.isEmpty }
        var sql = """
        SELECT d.session_id, d.turn_index, d.digest, d.keywords, c.content_object_id,
               d.created_at
        FROM turn_digests d
        LEFT JOIN chat_messages c ON c.id = d.answer_message_id
        """
        var binds: [String] = []
        if !terms.isEmpty {
            var alternatives: [String] = []
            for term in terms {
                alternatives.append(
                    "(d.digest LIKE ? ESCAPE '\\' OR d.keywords LIKE ? ESCAPE '\\')")
                binds.append("%" + Self.likeEscaped(term) + "%")
                binds.append("%" + Self.likeEscaped(term) + "%")
            }
            sql += " WHERE " + alternatives.joined(separator: " OR ")
        }
        if let sessionIDs, !sessionIDs.isEmpty {
            let quoted = sessionIDs.map(Self.sqlQuotedLiteral)
            sql += terms.isEmpty
                ? " WHERE d.session_id IN (\(quoted.joined(separator: ",")))"
                : " AND d.session_id IN (\(quoted.joined(separator: ",")))"
        }
        sql += newestFirst
            ? " ORDER BY d.created_at DESC, d.session_id COLLATE BINARY, d.turn_index DESC"
            : " ORDER BY d.session_id COLLATE BINARY, d.turn_index"
        if let limit, limit > 0 { sql += " LIMIT \(limit)" }
        sql += ";"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (idx, value) in binds.enumerated() {
            try bind(stmt, Int32(idx + 1), value)
        }
        while try stepRowOrDone(stmt) {
            try checkInfoScanCancellation()
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            try body(TurnDigestIndexRow(
                sessionID: text(0) ?? "",
                turnIndex: Int(sqlite3_column_int64(stmt, 1)),
                digest: text(2) ?? "",
                keywords: text(3) ?? "",
                answerObjectID: text(4),
                recordedAt: text(5) ?? ""))
        }
    }

    /// Committed chat rows, read-only. The App-side check that a failed
    /// settlement leaves no assistant row reads through this port; its return type
    /// is already public, so the method is public as well.
    public func chatIndexRows(
        sessionIDs: [String]?, matchingAny: [String]? = nil
    ) throws -> [ChatIndexRow] {
        var rows: [ChatIndexRow] = []
        try forEachChatIndexRow(sessionIDs: sessionIDs, matchingAny: matchingAny) {
            rows.append($0)
        }
        return rows
    }

    /// Visit committed chat candidates one at a time. The SQL predicate remains
    /// a prefilter only; callers still verify bytes and build citations in Swift.
    func forEachChatIndexRow(
        sessionIDs: [String]?, matchingAny: [String]? = nil,
        _ body: (ChatIndexRow) throws -> Void
    ) throws {
        var sql = """
        SELECT c.session_id, c.id, c.role,
               COALESCE(CAST(o.content AS TEXT), c.content),
               c.content_sha256, c.created_at
        FROM chat_messages c
        LEFT JOIN is_objects o ON o.object_id=c.content_object_id
        WHERE c.turn_state='committed'
        """
        sql += sessionClause(sessionIDs)
        let terms = (matchingAny ?? []).filter { !$0.isEmpty }
        var binds: [String] = []
        if !terms.isEmpty {
            var alternatives: [String] = []
            for term in terms {
                if Self.isFTSEligible(term) {
                    alternatives.append(
                        "(o.rowid IN (SELECT rowid FROM is_objects_fts"
                            + " WHERE is_objects_fts MATCH ?)"
                            + " OR ((o.rowid IS NULL"
                            + " OR o.rowid NOT IN (SELECT object_rowid FROM is_search_indexed))"
                            + " AND CAST(COALESCE(o.content, c.content) AS TEXT)"
                            + " LIKE ? ESCAPE '\\'))")
                    binds.append(Self.ftsPhrase(term))
                    binds.append("%" + Self.likeEscaped(term) + "%")
                } else {
                    alternatives.append(
                        "CAST(COALESCE(o.content, c.content) AS TEXT) LIKE ? ESCAPE '\\'")
                    binds.append("%" + Self.likeEscaped(term) + "%")
                }
            }
            sql += " AND (" + alternatives.joined(separator: " OR ") + ")"
        }
        sql += " ORDER BY c.session_id COLLATE BINARY, c.id;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (idx, value) in binds.enumerated() {
            try bind(stmt, Int32(idx + 1), value)
        }
        while try stepRowOrDone(stmt) {
            try checkInfoScanCancellation()
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            try body(ChatIndexRow(
                sessionID: text(0) ?? "", messageID: sqlite3_column_int64(stmt, 1),
                role: text(2) ?? "", content: text(3) ?? "",
                contentSHA256: text(4) ?? "", createdAt: text(5) ?? ""))
        }
    }

    public struct ChatScopeRow: Equatable, Sendable {
        public let sessionID: String
        public let messageID: Int64
        public let contentSHA256: String
        public var itemID: String { "chat:\(sessionID)/\(messageID)" }
    }

    public struct SearchableObjectRow: Equatable, Sendable {
        public let objectID: String
        public let content: String
        /// Recorded time of the object row (store stamp form); search items cite
        /// it so a reader can tell the latest claim from an older one.
        public let createdAt: String
        /// Non-empty marks this body as a project judgment (brief / contract / status …):
        /// citable, but the reader must see it is a judgment and whether it is superseded.
        public let noteID: String?
        public let noteKind: String?
        public let noteSuperseded: Bool
    }

    /// Fact objects registered in the retrieval projection. Each query term is one
    /// phrase and phrases OR together, so "007 segment" need not be contiguous: any
    /// phrase hit is a candidate; per-line citation stays InformationLoop's byte scan.
    func forEachSearchableObjectRow(
        matchingAny terms: [String], _ body: (SearchableObjectRow) throws -> Void
    ) throws {
        let terms = terms.filter { !$0.isEmpty }
        guard !terms.isEmpty else { return }
        var alternatives: [String] = []
        var binds: [String] = []
        for term in terms {
            if Self.isFTSEligible(term) {
                alternatives.append(
                    "o.rowid IN (SELECT rowid FROM is_objects_fts"
                        + " WHERE is_objects_fts MATCH ?)")
                binds.append(Self.ftsPhrase(term))
            } else {
                alternatives.append(
                    "CAST(o.content AS TEXT) LIKE ? ESCAPE '\\'")
                binds.append("%" + Self.likeEscaped(term) + "%")
            }
        }
        let sql = """
        SELECT o.object_id, CAST(o.content AS TEXT),
               o.created_at, p.note_id, p.kind,
               CASE WHEN p.note_id IS NOT NULL AND EXISTS (
                   SELECT 1 FROM project_notes q WHERE q.supersedes = p.note_id)
               THEN 1 ELSE 0 END
        FROM is_search_indexed s
        JOIN is_objects o ON o.rowid = s.object_rowid
        LEFT JOIN project_notes p ON p.object_id = o.object_id
                                 AND p.rowid = (
                                     SELECT MAX(q.rowid) FROM project_notes q
                                      WHERE q.object_id = o.object_id)
        WHERE (\(alternatives.joined(separator: " OR ")))
          -- 结算载荷/chat 索引这类 `{...}` JSON 文档只是包装，不是事实正文：
          -- 引用它们等于把题面回声当资料注入（L65 护栏 1）。
          AND ltrim(CAST(o.content AS TEXT)) NOT LIKE '{%'
        ORDER BY o.created_order;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (idx, value) in binds.enumerated() {
            try bind(stmt, Int32(idx + 1), value)
        }
        while try stepRowOrDone(stmt) {
            try checkInfoScanCancellation()
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            func optionalText(_ i: Int32) -> String? {
                guard sqlite3_column_type(stmt, i) != SQLITE_NULL,
                      let value = sqlite3_column_text(stmt, i)
                else { return nil }
                return String(cString: value)
            }
            try body(SearchableObjectRow(
                objectID: text(0), content: text(1),
                createdAt: text(2),
                noteID: optionalText(3), noteKind: optionalText(4),
                noteSuperseded: sqlite3_column_int(stmt, 5) != 0))
        }
    }

    /// When this round's question is already persisted as chat, its question_sha256
    /// in the turn ledger matches this round's. Returns those user message rowids so
    /// injection can drop the echo; rows without a ledger link fall back to a hash.
    func chatEchoMessageIDs(questionSHA256: String) throws -> Set<Int64> {
        let stmt = try prepare("""
        SELECT m.id
        FROM chat_messages m
        JOIN chat_turn_ledger l
          ON l.session_id = m.session_id AND l.request_id = m.request_id
        WHERE l.question_sha256 = ? AND m.role = 'user';
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, questionSHA256)
        var ids = Set<Int64>()
        while try stepRowOrDone(stmt) {
            ids.insert(sqlite3_column_int64(stmt, 0))
        }
        return ids
    }

    /// Body objects of persisted messages, across sessions. They are registered in
    /// the retrieval projection too, but must be excluded like chat rows inside
    /// `answerReuseExclusions`, or the same answer re-enters under an `object:` id.
    ///
    /// Deliberately **not filtered by session**: objects are content-addressed, so
    /// one body shares one id across sessions. A session-only filter would make a body
    /// already written elsewhere a candidate at first resolution, then exclude it once
    /// this session writes it, so one demand id's candidate set shrinks with history
    /// (`cachedResolution`'s per-item check 503s). Exclusion is a content property.
    func chatContentObjectIDs() throws -> Set<String> {
        let stmt = try prepare("""
        SELECT DISTINCT content_object_id FROM chat_messages
        WHERE content_object_id IS NOT NULL;
        """)
        defer { sqlite3_finalize(stmt) }
        var ids = Set<String>()
        while try stepRowOrDone(stmt) {
            if let raw = sqlite3_column_text(stmt, 0) {
                ids.insert(String(cString: raw))
            }
        }
        return ids
    }

    /// The settlement payload is a JSON wrapper `{"content": ...}`; the same fact body
    /// is content-addressed and has its own is_objects row. Registering it in the
    /// retrieval projection is what makes the fact itself directly searchable; the v58
    /// migration's trigger and backfill both follow this rule.
    @discardableResult
    public func registerSettlementFactBody(payloadObjectID: String) throws -> Bool {
        guard let payload = try objectRow(payloadObjectID),
              let object = try? JSONSerialization.jsonObject(with: payload.content)
                as? [String: Any],
              let content = object["content"] as? String,
              !content.isEmpty
        else { return false }
        let factObjectID = NativeSHA256.hexDigest(Data(content.utf8))
        guard try objectRow(factObjectID) != nil else { return false }
        try execBinding("""
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT rowid, object_id FROM is_objects WHERE object_id = ?;
        """) { stmt in
            try bind(stmt, 1, factObjectID)
        }
        return true
    }

    /// Backfills settlement payload fact bodies into the retrieval projection.
    /// Returns the count; registers only existing identical-byte objects, creates none.
    @discardableResult
    public func backfillSettlementFactBodies() throws -> Int {
        let stmt = try prepare("""
        SELECT payload_object_id FROM settlements
        WHERE payload_object_id IS NOT NULL
          AND ifnull(validation_status, '') <> 'IS_RETRIEVAL';
        """)
        var payloadIDs: [String] = []
        while try stepRowOrDone(stmt) {
            if let raw = sqlite3_column_text(stmt, 0) {
                payloadIDs.append(String(cString: raw))
            }
        }
        sqlite3_finalize(stmt)
        var count = 0
        for payloadID in payloadIDs {
            if try registerSettlementFactBody(payloadObjectID: payloadID) {
                count += 1
            }
        }
        return count
    }

    /// The same rows `chatIndexRows` selects, reduced to identity and digest.
    /// A demand fingerprint built from these is byte-identical to one built
    /// from the full rows — same WHERE, same ORDER BY, same digest column — so
    /// scoping still sees every committed line while the chat bytes stay in
    /// SQLite.
    func chatScopeRows(sessionIDs: [String]?) throws -> [ChatScopeRow] {
        var rows: [ChatScopeRow] = []
        try forEachChatScopeRow(sessionIDs: sessionIDs) { rows.append($0) }
        return rows
    }

    /// Visit every committed chat identity/digest pair in stable database order.
    /// The caller can fold this stream into a fingerprint without retaining the
    /// complete conversation scope in memory.
    func forEachChatScopeRow(
        sessionIDs: [String]?, _ body: (ChatScopeRow) throws -> Void
    ) throws {
        var sql = """
        SELECT c.session_id, c.id, c.content_sha256
        FROM chat_messages c
        WHERE c.turn_state='committed'
        """
        sql += sessionClause(sessionIDs)
        sql += " ORDER BY c.session_id COLLATE BINARY, c.id;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        while try stepRowOrDone(stmt) {
            try checkInfoScanCancellation()
            try body(ChatScopeRow(
                sessionID: sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
                messageID: sqlite3_column_int64(stmt, 1),
                contentSHA256: sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""))
        }
    }

    /// The carrier object currently addressed by an index identity. Index-only
    /// file rows point here at their metadata record, not at file bytes.
    public func latestIndexObjectID(identity: String) throws -> String? {
        let stmt = try prepare("""
        SELECT record_object FROM is_index_entries
        WHERE srs_identity=? ORDER BY append_order DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, identity)
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0)
        else { return nil }
        return String(cString: c)
    }

    // MARK: - Rendering snapshot persistence

    /// FIFO row budget for durable rendering snapshots. Eviction only sends an
    /// occurrence back to a cold rebuild; it never renders wrong content.
    /// ponytail: global FIFO budget; per-scope LRU if measured churn demands it.
    static let renderSnapshotRowBudget = 2048

    /// Idempotent DDL, independent of numbered migrations (same pattern as
    /// `ensureTurnDigestSourceSchema`): this table ships migration-order free.
    private func ensureRenderSnapshotSchema() throws {
        try rawExec("""
        CREATE TABLE IF NOT EXISTS is_render_snapshots(
            scope TEXT NOT NULL,
            msg_index INTEGER NOT NULL,
            user_text_sha256 TEXT NOT NULL,
            block TEXT NOT NULL,
            resolution_json TEXT NOT NULL,
            created_at TEXT NOT NULL,
            PRIMARY KEY(scope, msg_index, user_text_sha256));
        """)
    }

    /// Write-through of one frozen occurrence. The block is the verbatim
    /// rendered original (stale hits included); re-rendering from current IS
    /// items would fork the chain. UPSERT: `refresh` replaces the same key.
    public func saveRenderSnapshot(
        scope: String, index: Int, userTextSHA256: String,
        block: String, resolutionJSON: String
    ) throws {
        try ensureRenderSnapshotSchema()
        try execBinding("""
        INSERT INTO is_render_snapshots(
            scope, msg_index, user_text_sha256, block, resolution_json, created_at)
        VALUES(?,?,?,?,?,?)
        ON CONFLICT(scope, msg_index, user_text_sha256) DO UPDATE SET
            block=excluded.block, resolution_json=excluded.resolution_json,
            created_at=excluded.created_at;
        """) { stmt in
            try bind(stmt, 1, scope)
            try bind(stmt, 2, Int64(index))
            try bind(stmt, 3, userTextSHA256)
            try bind(stmt, 4, block)
            try bind(stmt, 5, resolutionJSON)
            try bind(stmt, 6, Self.stamp(Date()))
        }
        // ponytail: trim on every save; O(budget) scan at research-mode write rate.
        try execBinding("""
        DELETE FROM is_render_snapshots WHERE rowid NOT IN (
            SELECT rowid FROM is_render_snapshots
            ORDER BY rowid DESC LIMIT ?);
        """) { stmt in
            try bind(stmt, 1, Int64(Self.renderSnapshotRowBudget))
        }
    }

    /// The durable row for one occurrence, or nil. A missing table (no write
    /// ever happened) throws and the ledger treats it as a miss: fail-open.
    public func loadRenderSnapshot(
        scope: String, index: Int, userTextSHA256: String
    ) throws -> (block: String, resolutionJSON: String)? {
        let stmt = try prepare("""
        SELECT block, resolution_json FROM is_render_snapshots
        WHERE scope=? AND msg_index=? AND user_text_sha256=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, scope)
        try bind(stmt, 2, Int64(index))
        try bind(stmt, 3, userTextSHA256)
        guard try stepRowOrDone(stmt),
            let block = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }),
            let json = sqlite3_column_text(stmt, 1).map({ String(cString: $0) })
        else { return nil }
        return (block, json)
    }

    /// The most recently written block for a scope. An increment appends to it,
    /// so the bytes the engine already committed stay untouched; the watermark
    /// stored next to it says which ledger turns it already covers.
    public func latestRenderSnapshot(scope: String) throws -> (
        index: Int, block: String, resolutionJSON: String
    )? {
        let stmt = try prepare("""
        SELECT msg_index, block, resolution_json FROM is_render_snapshots
        WHERE scope=? ORDER BY rowid DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, scope)
        guard try stepRowOrDone(stmt),
            let block = sqlite3_column_text(stmt, 1).map({ String(cString: $0) }),
            let json = sqlite3_column_text(stmt, 2).map({ String(cString: $0) })
        else { return nil }
        return (Int(sqlite3_column_int64(stmt, 0)), block, json)
    }
}

/// One externally fetched citation as the gateway verified it.
public struct ExternalMaterialSource: Codable, Equatable, Sendable {
    public let url: String
    public let title: String
    public let fetchedAt: Date

    public init(url: String, title: String, fetchedAt: Date) {
        self.url = url
        self.title = title
        self.fetchedAt = fetchedAt
    }
}

extension ESISDatabase {
    /// Store one external-web answer as a settled object, not a chat turn.
    ///
    /// The material is capped at L2: the payload names `source_kind=external-web`
    /// and carries the endpoint, identity and per-URL fetch time, but it is a
    /// settlement of what the gateway retrieved, never local generation
    /// evidence. `chat_messages` stays untouched. The fact body is registered
    /// as a plain-text object, so a later turn finds and cites it as an
    /// unjudged source; no settlement summary is written.
    @discardableResult
    public func recordExternalMaterial(
        question: String,
        answer: String,
        sources: [ExternalMaterialSource],
        endpoint: String,
        identity: String,
        taskID: String,
        settledAt: Date = Date(),
        requestedAt: Date? = nil
    ) throws -> String {
        let normalizedQuestion = question.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let normalizedAnswer = answer.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !normalizedQuestion.isEmpty, !normalizedAnswer.isEmpty else {
            throw DatabaseError.sql(
                "recordExternalMaterial: question and answer must be non-empty")
        }
        guard !sources.isEmpty else {
            throw DatabaseError.sql(
                "recordExternalMaterial: at least one verified source is required")
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var lines = [
            "Question: \(normalizedQuestion)",
            "Answer: \(normalizedAnswer)",
            "",
            "source_kind=external-web",
            "endpoint=\(endpoint)",
            "identity=\(identity)",
            "task_id=\(taskID)",
            "received_at=\(formatter.string(from: settledAt))",
        ]
        if let requestedAt {
            lines.append("requested_at=\(formatter.string(from: requestedAt))")
        }
        for source in sources {
            lines.append(
                "source=\(source.url) | \(source.title) | fetched_at="
                    + formatter.string(from: source.fetchedAt))
        }
        let text = lines.joined(separator: "\n")
        let settled = try SettlementAuthority.authorize(
            generatedText: text,
            contractJSON: InformationLoop.chatResultContractJSON,
            verifiedBindings: [:],
            settledAt: settledAt)
        // `recordNativeSettlement` registers the payload's fact body inside its
        // transaction, but only if that object already exists — so write it
        // first. Without it the material would be stored and never findable.
        if let object = try? JSONSerialization.jsonObject(
                with: settled.validatedPayload) as? [String: Any],
           let content = object["content"] as? String, !content.isEmpty {
            _ = try ensureObject(Data(content.utf8))
        }
        return try recordNativeSettlement(settled, stateID: nil)
    }
}
