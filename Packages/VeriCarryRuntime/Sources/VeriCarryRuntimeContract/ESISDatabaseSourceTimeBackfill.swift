import Foundation
import CSQLite

extension ESISDatabase {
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
}
