import Foundation
import CSQLite

extension ESISDatabase {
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
        _ = try transactionResult {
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
        _ = try recordSpaceAssignFailure(
            sessionID: sessionID, turnIndex: turnIndex, error: error, now: now)
    }

    private func recordSpaceAssignFailure(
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
    func turnHasDigest(sessionID: String, turnIndex: Int) throws -> Bool {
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
        _ = try transactionResult {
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
                    switch try recordSpaceAssignFailure(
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
}
