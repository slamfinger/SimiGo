import Foundation
import CSQLite

/// External-provider turns (recorded -> verified -> retrievable): record, verify,
/// corrections, provenance, conflict errors; plus the external-web material
/// settlement that stores a gateway answer as a settled object. Split verbatim
/// from ESISInfoSpace.swift along its existing MARK sections; no logic change.

extension ESISDatabase {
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
                try validateRetryMetadata(
                    existing: existing, sessionID: sessionID, requestID: requestID,
                    role: role, provider: provider, model: model, eligibility: eligibility)
            }
        }
    }

    /// An idempotent retry must preserve both the payload and its declared
    /// provenance. Provider/model are audit fields, and eligibility decides
    /// whether the external row may ever become retrievable; none can silently
    /// change while reusing the same (session, request, role) identity.
    private func validateRetryMetadata(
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
                + "vericarry_chat_correct (reason + actor) if the stored text is wrong."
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
            _ = try appendIndexEntryTx(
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
        try clearSpaceAssignment(sessionID: sessionID, turnIndex: turn)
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
