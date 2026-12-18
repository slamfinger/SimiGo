import Foundation
import CSQLite

extension ESISDatabase {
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
            ("space-room-vericarry", "VeriCarry", "project",
             #"vericarry|SettingsView|HTTPServer|McpClient|chat_round"#),
            ("space-room-local-inference", "本地推理", "nature",
             #"NativeMLX|^MLX$|mlx-swift|GGUF|llama|量化|显存|KVCache|^KV$|MoE|^MTP$"#),
            ("space-room-is", "信息空间", "nature",
             #"信息空间|拓扑|结算|is_objects|turn_digests|检索"#),
        ]
    private static let directoryBusinessWords = "合同|招标|考核|造价"
    /// A conversation needs this many hits to qualify as the default room for its
    /// unhit turns, and must be 10% of its turns. Otherwise 17 VeriCarry mentions in
    /// 475 turns pull the session in—a passing mention, not ownership.
    static let roomMajorityMinHits = 3
    static let roomMajorityMinShare = 0.10

    struct RoomRule {
        let id: String
        let title: String
        let axis: String
        let regex: NSRegularExpression
    }

    struct TurnKey: Hashable {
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

    static func ruleMatches(_ regex: NSRegularExpression, _ term: String) -> Bool {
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
    func resolveRoom(id: String, title: String, axis: String) throws -> String {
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
    func roomRules() throws -> (rules: [RoomRule], titles: [String: String]) {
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
    func roomRulePattern(forSpaceID id: String) throws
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
}
