import Foundation
import SQLite3

// Codex session hooks (SessionStart / PostCompact / SessionEnd).
//
// Why a Swift executable and not a script: hooks are part of the product runtime, so
// they must not require an interpreter and a .py file outside the product. The three
// subcommands share one binary, so config carries a single path.
//
// Three things must be hard-coded, or the hook silently reports false success:
//   1. Writes must inspect the server's error field: HTTP 200 + {"error": ...}
//      is a failure, so a status-only check logs rejected rounds as backfilled.
//   2. Do not send turn_index: the server assigns turn numbers, not the client.
//   3. Reads use /v1/simigo/brief?kind=, writes use /v1/simigo/notes and
//      /v1/simigo/chats/rounds; MCP is the legacy-agent entry, not an internal channel.

let base = ProcessInfo.processInfo.environment["SIMIGO_BASE"]
    ?? "http://127.0.0.1:8000"
let home = FileManager.default.homeDirectoryForCurrentUser
let hookDir = home.appendingPathComponent(".codex/hooks")
let databasePath = home
    .appendingPathComponent(".simigo/simigo.sqlite3").path

// MARK: - HTTP

enum HTTP {
    static var lastStatus = 0

    static func get(_ target: String, timeout: TimeInterval = 5)
        -> [String: Any]?
    {
        guard let url = URL(string: base + target) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        return send(request)
    }

    static func post(
        _ path: String, json: [String: Any], timeout: TimeInterval = 30
    ) -> [String: Any]? {
        guard let url = URL(string: base + path) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody =
            try? JSONSerialization.data(withJSONObject: json, options: [])
        request.timeoutInterval = timeout
        return send(request)
    }

    private static func send(_ request: URLRequest) -> [String: Any]? {
        let semaphore = DispatchSemaphore(value: 0)
        var object: [String: Any]?
        var status = 0
        URLSession.shared.dataTask(with: request) { data, response, _ in
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let data,
                let parsed = try? JSONSerialization.jsonObject(with: data)
                    as? [String: Any]
            {
                object = parsed
            }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + request.timeoutInterval + 1)
        lastStatus = status
        return object
    }

    /// Server rejection is 200 + error (or JSON-RPC isError), not a thrown error.
    static func failure(_ object: [String: Any]?) -> String? {
        guard let object else { return "no response" }
        if let error = object["error"] as? String { return error }
        if let result = object["result"] as? [String: Any],
            result["isError"] as? Bool == true
        {
            if let content = result["content"] as? [[String: Any]],
                let text = content.first?["text"] as? String
            {
                return text
            }
            return "isError"
        }
        return nil
    }
}

// MARK: - Small helpers

func nowStamp() -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return formatter.string(from: Date())
}

func hmStamp() -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm"
    return formatter.string(from: Date())
}

/// ISO (UTC) to local "YYYY-MM-DD HH:MM"; returns the input unchanged if unparseable.
func localStamp(_ iso: String) -> String {
    guard !iso.isEmpty else { return "未知" }
    let parser = ISO8601DateFormatter()
    parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var date = parser.date(from: iso)
    if date == nil {
        parser.formatOptions = [.withInternetDateTime]
        date = parser.date(from: iso)
    }
    guard let date else { return iso }
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.string(from: date)
}

func readStdinJSON() -> [String: Any] {
    guard isatty(STDIN_FILENO) == 0 else { return [:] }
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard !data.isEmpty,
        let object = try? JSONSerialization.jsonObject(with: data)
            as? [String: Any]
    else { return [:] }
    return object
}

func argument(_ name: String) -> String? {
    for value in CommandLine.arguments where value.hasPrefix("--\(name)=") {
        return String(value.dropFirst(name.count + 3))
    }
    return nil
}

func hasFlag(_ name: String) -> Bool {
    CommandLine.arguments.contains("--\(name)")
}

func appendLine(_ url: URL, _ text: String) {
    let line = text + "\n"
    guard let data = line.data(using: .utf8) else { return }
    if FileManager.default.fileExists(atPath: url.path),
        let handle = try? FileHandle(forWritingTo: url)
    {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    } else {
        try? data.write(to: url)
    }
}

func logLine(_ text: String) {
    appendLine(hookDir.appendingPathComponent(".simigo_end.log"),
               nowStamp() + " " + text)
}

// MARK: - Brief reading

struct BriefRead {
    var kind: String
    var claim: String
    var noteID: String
    var recordedISO: String
    var briefChars: Int
    var sections: [[String: Any]]
    var newer: [[String: Any]]
    var stale: Bool
    var newerCounts: [String: Int]
}

func fetchBrief(_ kind: String) -> BriefRead? {
    guard let object = HTTP.get("/v1/simigo/brief?kind=\(kind)"),
        HTTP.failure(object) == nil,
        let noteID = object["note_id"] as? String, !noteID.isEmpty
    else { return nil }
    // An old server ignores kind and returns the brief anyway; a mismatched echo
    // means it is not upgraded, so the brief must not be injected again as protocol.
    guard (object["kind"] as? String) == kind else { return nil }
    var counts: [String: Int] = [:]
    if let raw = object["newer_counts"] as? [String: Any] {
        for (key, value) in raw { counts[key] = (value as? Int) ?? 0 }
    }
    return BriefRead(
        kind: kind,
        claim: object["claim"] as? String ?? "",
        noteID: noteID,
        recordedISO: object["recorded_at_iso"] as? String ?? "",
        briefChars: object["brief_chars"] as? Int ?? 0,
        sections: object["sections"] as? [[String: Any]] ?? [],
        newer: object["newer_notes"] as? [[String: Any]] ?? [],
        stale: object["stale"] as? Bool ?? false,
        newerCounts: counts)
}

// MARK: - SessionStart

let receiptTemplate = """
回执：本条回复第一行写「简报已注入 · %@ · 记录 %@ · %d 字 · %@」，
第二行写「brief 原文·未决第一条：<照抄>」（照抄，不当结论用）。
只写一次，其余回答照常。

"""
let contractReceiptTemplate = """
回执：本条回复第三行写「协议已注入 · %@ · 记录 %@」，
并按协议第 5 条执行：引用 note_id，不把协议正文抄进回复。

"""
let missingReceipt = "回执：本条回复第一行写「简报未注入」。\n"
let indexThreshold = Int(
    ProcessInfo.processInfo.environment["SIMIGO_HOOK_BRIEF_INDEX_CHARS"] ?? "8000")
    ?? 8000
let indexHead = Int(
    ProcessInfo.processInfo.environment["SIMIGO_HOOK_BRIEF_INDEX_HEAD"] ?? "44")
    ?? 44

func deliver(_ event: [String: Any]) {
    var payload = event
    payload["at"] = nowStamp()
    guard let data = try? JSONSerialization.data(
        withJSONObject: payload, options: [.withoutEscapingSlashes]),
        let text = String(data: data, encoding: .utf8)
    else { return }
    appendLine(hookDir.appendingPathComponent(".simigo_delivery.jsonl"), text)
}

func injectedBefore(_ sid: String, _ dir: String) -> (String?, String) {
    let url = hookDir.appendingPathComponent(dir).appendingPathComponent(sid)
    guard FileManager.default.fileExists(atPath: url.path) else {
        return (nil, "no-marker")
    }
    guard let value = try? String(contentsOf: url, encoding: .utf8) else {
        return (nil, "unreadable-marker")
    }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || trimmed == "1" { return (nil, "legacy-marker") }
    return (trimmed, "marker")
}

func mark(_ sid: String, _ dir: String, _ noteID: String) {
    let directory = hookDir.appendingPathComponent(dir)
    try? FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true)
    try? noteID.write(
        to: directory.appendingPathComponent(sid),
        atomically: true, encoding: .utf8)
}

func pendingQuotes(_ claim: String, limit: Int = 600, keep: Int = 2) -> [String] {
    var out: [String] = []
    for line in claim.split(separator: "\n", omittingEmptySubsequences: false) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("【未决第一条") {
            out.append(String(trimmed.prefix(limit)))
            if out.count >= keep { break }
        }
    }
    return out
}

func lastEndBlock() -> String? {
    let url = hookDir.appendingPathComponent(".simigo_last_end.json")
    guard let data = try? Data(contentsOf: url),
        let object = try? JSONSerialization.jsonObject(with: data)
            as? [String: Any]
    else { return nil }
    let tally: String
    if let mismatch = object["mismatch"] as? Int {
        tally = "已正确上报 \(object["ok"] as? Int ?? 0) / 内容不一致 \(mismatch) / "
            + "缺口 \(object["gaps"] as? Int ?? 0)"
    } else {
        tally = "已上报 \(object["rounds"] as? Int ?? 0) 轮 / "
            + "缺口 \(object["gaps"] as? Int ?? 0)"
    }
    return """

    ## 上一窗 IS 收尾（SessionEnd 写的，桌面端看不到 stderr，由本窗带出）
    IS · \(object["sid"] as? String ?? "?")：转写 \(object["turns"] as? Int ?? 0) 轮 / \(tally)，回填 \(object["filled"] as? String ?? "?") · \(localStamp(object["at"] as? String ?? ""))
    这只是上一窗的账，不是本窗；本窗数字仍要现查库。

    """
}

func runSessionStart() {
    let event = readStdinJSON()
    let sid = (event["session_id"] as? String
        ?? event["sessionId"] as? String ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    deliver(["event": "invoked", "sid": sid,
             "hook_event_name": event["hook_event_name"] as? String ?? ""])
    guard !sid.isEmpty else { return }
    guard let brief = fetchBrief("brief"), !brief.claim.isEmpty else {
        print("## 简报未注入（钩子取到空 claim）\n")
        print(missingReceipt, terminator: "")
        if let block = lastEndBlock() { print(block, terminator: "") }
        return
    }
    let contract = fetchBrief("contract")
    let note = String(brief.noteID.prefix(8))
    let stamp = localStamp(brief.recordedISO)

    let (seenID, how) = injectedBefore(sid, ".brief-injected")
    if seenID != nil && seenID == brief.noteID {
        deliver(["event": "decided", "sid": sid, "kind": "brief",
                 "action": "skip", "reason": "same-note",
                 "note_id": seenID ?? ""])
    } else {
        deliver(["event": "decided", "sid": sid, "kind": "brief",
                 "action": "inject", "reason": how, "note_id": brief.noteID])
        if brief.claim.count > indexThreshold {
            print("## SimiGo 项目简报（IS · kind=brief，自动注入·索引态；数字均为旧值，须回仓重取）\n")
            print(String(format: receiptTemplate, note, stamp,
                         brief.claim.count, hmStamp()), terminator: "")
            print("本条是索引：全文 \(brief.claim.count) 字、\(brief.sections.count) 节，正文未注入。\n")
            let quotes = pendingQuotes(brief.claim)
            if !quotes.isEmpty {
                print("【未决段原句（供第二行照抄）】")
                for quote in quotes { print("- " + quote) }
                print("")
            }
            if !brief.sections.isEmpty {
                print("【章节目录】取全文＝simigo_project_brief(section:\"九十七\")；"
                    + "区间 section:\"九十-九十三\"；关键词 query:\"L48\"。\n")
                for section in brief.sections {
                    let label = section["label"] as? String ?? ""
                    let title = section["title"] as? String ?? ""
                    let head = section["first_line"] as? String ?? ""
                    print("- \(label)\(title)\(head.isEmpty ? "" : " · " + head)")
                }
            } else {
                print("【章节目录未能切分，须人工读全文】")
            }
            print("\n写完回答前如需某节原文，先取再引；不得凭索引行当结论。\n")
            deliver(["event": "returned", "sid": sid, "kind": "brief",
                     "note_id": brief.noteID, "chars": brief.claim.count,
                     "mode": "index"])
        } else {
            print("## SimiGo 项目简报（IS · kind=brief，自动注入；数字均为旧值，须回仓重取）\n")
            print(String(format: receiptTemplate, note, stamp,
                         brief.claim.count, hmStamp()), terminator: "")
            print(brief.claim)
            deliver(["event": "returned", "sid": sid, "kind": "brief",
                     "note_id": brief.noteID, "chars": brief.claim.count,
                     "mode": "full"])
        }
        mark(sid, ".brief-injected", brief.noteID)
    }

    if !brief.newer.isEmpty {
        print("\n## 简报之后的新材料（比 brief 新；未采纳，不是简报）\n")
        if brief.stale {
            let counts = brief.newerCounts.keys.sorted()
                .map { "（\($0) \(brief.newerCounts[$0] ?? 0)）" }
                .joined()
            print("这条简报已过期：写完之后又落库 \(brief.newer.count) 条材料\(counts)。须重写 brief 才算落实。")
        }
        print("以下 \(brief.newer.count) 条均须分别评估，不得以最新一条代替中间条目：")
        for item in brief.newer.suffix(10) {
            let tail = (item["head"] as? String) ?? ""
            print("- \(localStamp(item["recorded_at_iso"] as? String ?? "")) · \(item["kind"] as? String ?? "?") · note=\(String((item["note_id"] as? String ?? "").prefix(8))) · \(tail)")
        }
        print("- 未读或无法核验时，不得推进 brief 的 supersede 时间。\n")
    }

    if let digest = fetchBrief("digest"), !digest.claim.isEmpty {
        let (seen, why) = injectedBefore(sid, ".digest-injected")
        if seen != nil && seen == digest.noteID {
            deliver(["event": "decided", "sid": sid, "kind": "digest",
                     "action": "skip", "reason": "same-note",
                     "note_id": seen ?? ""])
        } else {
            deliver(["event": "decided", "sid": sid, "kind": "digest",
                     "action": "inject", "reason": why,
                     "note_id": digest.noteID])
            print("（跨端摘录：含其他客户端的轮次，用来看它们做到哪，不是本端独有）")
            print(digest.claim + "\n")
            mark(sid, ".digest-injected", digest.noteID)
            deliver(["event": "returned", "sid": sid, "kind": "digest",
                     "note_id": digest.noteID,
                     "chars": digest.claim.count])
        }
    }

    if let contract, !contract.claim.isEmpty {
        let (seen, why) = injectedBefore(sid, ".contract-injected")
        if seen != nil && seen == contract.noteID {
            deliver(["event": "decided", "sid": sid, "kind": "contract",
                     "action": "skip", "reason": "same-note",
                     "note_id": seen ?? ""])
        } else {
            deliver(["event": "decided", "sid": sid, "kind": "contract",
                     "action": "inject", "reason": why,
                     "note_id": contract.noteID])
            print("## IS 消费协议（IS · kind=contract，自动注入；这是消费纪律，不是研究成果）\n")
            print(String(
                format: contractReceiptTemplate,
                String(contract.noteID.prefix(8)),
                localStamp(contract.recordedISO)), terminator: "")
            print(contract.claim)
            mark(sid, ".contract-injected", contract.noteID)
            deliver(["event": "returned", "sid": sid, "kind": "contract",
                     "note_id": contract.noteID,
                     "chars": contract.claim.count])
        }
    }

    if let block = lastEndBlock() { print(block, terminator: "") }
}

// MARK: - Rollout location shared across windows

func newestRollout(_ sessionID: String?) -> String? {
    let sessions = home.appendingPathComponent(".codex/sessions")
    guard let enumerator = FileManager.default.enumerator(
        at: sessions,
        includingPropertiesForKeys: [.contentModificationDateKey])
    else { return nil }
    var candidates: [(URL, Date)] = []
    for case let url as URL in enumerator
    where url.lastPathComponent.hasPrefix("rollout-")
        && url.pathExtension == "jsonl"
    {
        let modified = (try? url.resourceValues(
            forKeys: [.contentModificationDateKey]))?
            .contentModificationDate ?? .distantPast
        candidates.append((url, modified))
    }
    candidates.sort { $0.1 > $1.1 }
    if let sessionID {
        if let hit = candidates.first(where: {
            $0.0.lastPathComponent.contains(sessionID)
        }) { return hit.0.path }
    }
    return candidates.first?.0.path
}

func readJSONLines(_ path: String, _ body: ([String: Any]) -> Void) {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
        return
    }
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        guard let data = line.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any]
        else { continue }
        body(object)
    }
}

// MARK: - PostCompact: archive the summary of one compaction

func compactCaptureSeen() -> Set<String> {
    let url = hookDir.appendingPathComponent(".simigo_compaction_seen.json")
    guard let data = try? Data(contentsOf: url),
        let list = try? JSONSerialization.jsonObject(with: data) as? [String]
    else { return [] }
    return Set(list)
}

func saveCompactCaptureSeen(_ ids: Set<String>) {
    let url = hookDir.appendingPathComponent(".simigo_compaction_seen.json")
    let values = Array(ids.sorted().suffix(500))
    guard let data = try? JSONSerialization.data(withJSONObject: values) else {
        return
    }
    try? data.write(to: url)
}

func digestText(_ text: String, limit: Int = 900) -> String {
    let flat = text
        .replacingOccurrences(of: "\\s+", with: " ",
                              options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if flat.count <= limit { return flat }
    return flat.prefix(limit)
        + " …[压缩摘要共 \(flat.count) 字，全文在 rollout jsonl]"
}

func runCompactCapture() {
    let payload = readStdinJSON()
    let path = argument("transcript")
        ?? payload["transcript_path"] as? String
        ?? newestRollout(payload["session_id"] as? String)
    guard let path, FileManager.default.fileExists(atPath: path) else {
        FileHandle.standardError.write(
            "no transcript; skipped\n".data(using: .utf8)!)
        return
    }
    var compactions: [(String, [String: Any], String)] = []
    readJSONLines(path) { record in
        guard (record["type"] as? String) == "compacted",
            let payload = record["payload"] as? [String: Any]
        else { return }
        let id = payload["compaction_response_id"] as? String
            ?? String(describing: payload["window_id"] ?? "")
        compactions.append((id, payload, record["timestamp"] as? String ?? ""))
    }
    guard !compactions.isEmpty else {
        FileHandle.standardError.write(
            "no compaction in transcript; skipped\n".data(using: .utf8)!)
        return
    }
    let seen = compactCaptureSeen()
    let fresh = compactions.filter { !seen.contains($0.0) }
    guard !fresh.isEmpty else {
        FileHandle.standardError.write(
            "no new compaction (\(compactions.count) known); skipped\n"
                .data(using: .utf8)!)
        return
    }
    // Only the latest: the rollout archives older windows, which are not backfilled.
    let (_, newest, timestamp) = fresh.last!
    let window = newest["window_number"].map { "\($0)" } ?? "?"
    let claim = "上下文窗口 \(window) 压缩留档（\(timestamp)）。"
        + "窗口号只是编号，不是结论；本条是那一窗的摘要本身。\n\n"
        + digestText(newest["message"] as? String ?? "")
    if hasFlag("dry-run") {
        FileHandle.standardError.write(
            String(claim.prefix(200)).appending("\n").data(using: .utf8)!)
        return
    }
    let response = HTTP.post(
        "/v1/simigo/notes", json: ["kind": "window", "claim": claim])
    if let failure = HTTP.failure(response) {
        FileHandle.standardError.write(
            "note write failed: \(failure)\n".data(using: .utf8)!)
        return
    }
    saveCompactCaptureSeen(seen.union(fresh.map { $0.0 }))
    FileHandle.standardError.write(
        "captured window \(window) (\(fresh.count) new, \(compactions.count) total)\n"
            .data(using: .utf8)!)
}

// MARK: - SessionEnd: append this window's rounds to IS

struct Turn {
    var users: [String] = []
    var assistant: String = ""
    var calls: [[String: Any]] = []
    var done: Bool = false
}

let injectedPrefixes = [
    "<environment_context", "<ENVIRONMENT_CONTEXT", "<user_instructions",
    "# AGENTS.md instructions", "<app-context", "<turn_context",
    "<turn_aborted",
]
let backfillBoundary = "（回填）本条由 codex SessionEnd 钩子自 rollout 转写："
    + "模型未在会话内上报本轮，其原 boundary 不可知。"
let envelopeMarker = "\n\n边界（入库时）："

func normalize(_ text: String) -> String {
    text.replacingOccurrences(of: "\\s+", with: "",
                              options: .regularExpression)
}

func stripEnvelope(_ text: String) -> String {
    guard let range = text.range(of: envelopeMarker, options: .backwards)
    else { return text }
    return String(text[..<range.lowerBound])
}

struct RolloutRead {
    var turns: [Turn]
    var sessionID: String?
    var maxIndex: Int
    var model: String
    var completed: Int
}

func parseRollout(_ path: String) -> RolloutRead {
    var turns: [Turn] = []
    var current: Turn?
    var sessionID: String?
    var model = "codex"
    var completed = 0

    func close() {
        if let turn = current,
            !turn.users.isEmpty || !turn.assistant.isEmpty || !turn.calls.isEmpty
        {
            turns.append(turn)
        }
        current = nil
    }

    readJSONLines(path) { record in
        let type = record["type"] as? String
        let payload = record["payload"] as? [String: Any] ?? [:]
        let payloadType = payload["type"] as? String
        if type == "event_msg" && payloadType == "task_started" {
            close()
            current = Turn()
            return
        }
        if type == "event_msg" && payloadType == "task_complete" {
            completed += 1
            if current != nil {
                current?.done = true
                // The end-of-turn event carries the last text shown to the user: that is
                // the round body; the last assistant message may be only a comment.
                let last = (payload["last_agent_message"] as? String ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !last.isEmpty { current?.assistant = last }
            }
            return
        }
        if type == "turn_context", let value = payload["model"] as? String {
            model = value
            return
        }
        if type == "response_item",
            payloadType == "function_call" || payloadType == "custom_tool_call",
            (payload["name"] as? String ?? "").contains("simigo_chat_round")
        {
            let raw = payload["arguments"] as? String
                ?? payload["input"] as? String ?? ""
            let arguments = (try? JSONSerialization.jsonObject(
                with: Data(raw.utf8))) as? [String: Any] ?? [:]
            if let value = arguments["session_id"] as? String {
                sessionID = value
            }
            if current == nil { current = Turn() }
            current?.calls.append(arguments)
            return
        }
        if type == "response_item", payloadType == "message",
            current != nil
        {
            let content = payload["content"] as? [[String: Any]] ?? []
            let text = content.compactMap { $0["text"] as? String }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            switch payload["role"] as? String {
            case "user":
                if !injectedPrefixes.contains(where: { text.hasPrefix($0) }) {
                    current?.users.append(text)
                }
            case "assistant":
                current?.assistant = text
            default:
                break
            }
        }
    }
    close()
    let maxIndex = turns.flatMap { $0.calls }
        .compactMap { $0["turn_index"] as? Int }.max() ?? 0
    return RolloutRead(
        turns: turns, sessionID: sessionID, maxIndex: maxIndex,
        model: model, completed: completed)
}

private let sqliteTransient = unsafeBitCast(
    -1, to: sqlite3_destructor_type.self)

/// Assistant bodies already stored in IS for this session (read-only, latest few dozen).
///
/// Why IS must be consulted: a corrected round still has body text and no chat_round
/// call in the rollout, so rollout-only reconciliation cannot tell it from a real gap.
/// Without comparing stored bodies the hook rewrites the same reply under a new number.
func storedBodies(_ sid: String, limit: Int = 60) -> [String] {
    var database: OpaquePointer?
    guard sqlite3_open_v2(
        databasePath, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK
    else { return [] }
    defer { sqlite3_close(database) }
    let sql = """
        SELECT COALESCE(CAST(o.content AS TEXT), c.content)
        FROM chat_messages c
        LEFT JOIN is_objects o ON o.object_id = c.content_object_id
        WHERE c.session_id=? AND c.role='assistant'
        ORDER BY c.id DESC LIMIT ?
        """
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK
    else { return [] }
    defer { sqlite3_finalize(statement) }
    sqlite3_bind_text(statement, 1, sid, -1, sqliteTransient)
    sqlite3_bind_int(statement, 2, Int32(limit))
    var out: [String] = []
    while sqlite3_step(statement) == SQLITE_ROW {
        if let text = sqlite3_column_text(statement, 0) {
            out.append(String(cString: text))
        }
    }
    return out
}

func classify(
    _ turns: [Turn], _ bodies: [String], assumeDone: Bool
) -> (ok: [Int], mismatch: [Int], missing: [Int]) {
    var ok: [Int] = [], mismatch: [Int] = [], missing: [Int] = []
    for (offset, turn) in turns.enumerated() {
        let index = offset + 1
        let final = turn.assistant
        if final.isEmpty || turn.users.isEmpty { continue }
        if !turn.done && !assumeDone { continue }
        if bodies.contains(where: { stripEnvelope($0) == final }) {
            ok.append(index); continue
        }
        if turn.calls.contains(where: {
            ($0["assistant"] as? String ?? "") == final
        }) {
            ok.append(index); continue
        }
        if turn.calls.isEmpty { missing.append(index) } else { mismatch.append(index) }
    }
    return (ok, mismatch, missing)
}

func endStatePath() -> URL {
    hookDir.appendingPathComponent(".simigo_session_end_seen.json")
}

func loadEndSeen() -> [String: [[String]]] {
    guard let data = try? Data(contentsOf: endStatePath()),
        let raw = try? JSONSerialization.jsonObject(with: data)
            as? [String: Any]
    else { return [:] }
    var out: [String: [[String]]] = [:]
    for (sid, value) in raw {
        out[sid] = (value as? [[String]] ?? [])
    }
    return out
}

func saveEndSeen(_ seen: [String: [[String]]]) {
    var trimmed: [String: Any] = [:]
    for (sid, values) in seen { trimmed[sid] = Array(values.suffix(500)) }
    guard let data = try? JSONSerialization.data(withJSONObject: trimmed)
    else { return }
    try? data.write(to: endStatePath())
}

func writeEndReport(
    sid: String, turns: Int, ok: Int, mismatch: Int, gaps: Int,
    filled: String, dry: Bool
) {
    guard !dry else { return }  // a dry run must never overwrite a real receipt
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let payload: [String: Any] = [
        "sid": sid, "source": "end", "turns": turns,
        "ok": ok, "mismatch": mismatch, "rounds": ok,
        "gaps": gaps, "filled": filled,
        "at": formatter.string(from: Date()),
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: payload)
    else { return }
    try? data.write(to: hookDir.appendingPathComponent(".simigo_last_end.json"))
}

func postRound(
    sid: String, index: Int, user: String, assistant: String,
    model: String, dry: Bool
) -> (Bool, String) {
    let requestID = "t\(index)"
    if dry {
        FileHandle.standardError.write(
            "  [dry] \(requestID) user=\(user.prefix(60)) asst=\(assistant.prefix(60))\n"
                .data(using: .utf8)!)
        return (true, requestID)
    }
    // turn_index is owned by the server: it is not sent here. Sending it gets the
    // request rejected, and a caller checking only HTTP 200 records that as success.
    let body: [String: Any] = [
        "session_id": sid, "request_id": requestID,
        "user": user, "assistant": assistant,
        "boundary": backfillBoundary, "model": model, "provider": "codex",
    ]
    guard let response = HTTP.post(
        "/v1/simigo/chats/rounds", json: body, timeout: 30)
    else {
        logLine("session-end: POST \(sid) \(requestID) no response")
        return (false, requestID)
    }
    if let failure = HTTP.failure(response) {
        logLine("session-end: POST \(sid) \(requestID) failed: \(failure)")
        FileHandle.standardError.write(
            "  POST \(requestID) failed: \(failure)\n".data(using: .utf8)!)
        return (false, requestID)
    }
    return (true, requestID)
}

func runSessionEnd() {
    let dry = hasFlag("dry-run")
    let payload = readStdinJSON()
    let explicit = argument("transcript")
        ?? payload["transcript_path"] as? String
    let uuid = argument("session")
        ?? payload["session_id"] as? String
        ?? payload["sessionId"] as? String ?? ""
    guard explicit != nil || !uuid.isEmpty else {
        // With no stdin or explicit argument, never fall back to the "latest rollout":
        // a finishing codex exec would then claim a live session's sid and turns.
        FileHandle.standardError.write(
            "no stdin payload and no --transcript/--session; skipped\n"
                .data(using: .utf8)!)
        return
    }
    let path = explicit ?? newestRollout(uuid.isEmpty ? nil : uuid)
    guard let path, FileManager.default.fileExists(atPath: path) else {
        FileHandle.standardError.write(
            "no transcript; skipped\n".data(using: .utf8)!)
        return
    }

    let read = parseRollout(path)
    let sid = read.sessionID ?? (uuid.isEmpty ? nil : "codex-\(uuid)")
    guard let sid else {
        FileHandle.standardError.write(
            "no is_sid and no session uuid; skipped\n".data(using: .utf8)!)
        return
    }

    let unfinished = read.completed > 0
        ? read.turns.filter { !$0.done }.count : 0
    let tail = unfinished > 0 ? " / 跳过未完成轮 \(unfinished)" : ""
    let bodies = storedBodies(sid)
    let (ok, mismatch, missing) = classify(
        read.turns, bodies, assumeDone: read.completed == 0)
    let todo = missing.map { read.turns[$0 - 1] }
    for index in mismatch {
        let turn = read.turns[index - 1]
        let wrote = turn.calls.map { ($0["assistant"] as? String ?? "").count }
        logLine(
            "\(sid) turn \(index): 内容不一致，交付 \(turn.assistant.count) B，"
                + "调用写了 \(wrote) B；未自动更正")
    }
    if todo.isEmpty {
        writeEndReport(sid: sid, turns: read.turns.count, ok: ok.count,
                       mismatch: mismatch.count, gaps: 0,
                       filled: "无需回填", dry: dry)
        let line = "IS · \(sid)：转写 \(read.turns.count) 轮 / 已正确上报 \(ok.count) / "
            + "内容不一致 \(mismatch.count) / 缺口 0，无需回填\(tail)"
        logLine(line)
        FileHandle.standardError.write((line + "\n").data(using: .utf8)!)
        return
    }
    if read.completed == 0 {
        let line = "IS · \(sid)：rollout 无 task_complete，退回按轮判断（未验证路径）"
        logLine(line)
        FileHandle.standardError.write((line + "\n").data(using: .utf8)!)
    }

    var seen = loadEndSeen()
    // The index counts completed turns, not segments: an interrupted segment emits
    // no task_complete and no delivered body, yet still consumes a task_started.
    var ordinal: [Int: Int] = [:]
    var counter = 0
    for (offset, turn) in read.turns.enumerated() {
        if read.completed > 0 && !turn.done { continue }
        counter += 1
        ordinal[offset] = counter
    }
    var posted: [[String]] = []
    for turn in todo {
        let hash = String(normalize(turn.assistant).prefix(200))
        guard let offset = read.turns.firstIndex(where: {
            $0.assistant == turn.assistant && $0.users == turn.users
        }), let index = ordinal[offset], index > 0
        else { continue }
        // "I wrote it before" is not evidence: the state file is a self-report, and one
        // false green skips it forever. classify checks the stored body;
        // (session, request_id) idempotency covers duplicates; the file trims logging.
        let (sent, requestID) = postRound(
            sid: sid, index: index,
            user: turn.users.joined(separator: "\n\n"),
            assistant: turn.assistant, model: read.model, dry: dry)
        if sent && !dry { posted.append([requestID, hash]) }
    }
    if !posted.isEmpty && !dry {
        seen[sid] = (seen[sid] ?? []) + posted
        saveEndSeen(seen)
    }
    let filled: String
    if dry { filled = "未写" }
    else if posted.isEmpty { filled = "无" }
    else { filled = "\(posted.count) 轮" }
    writeEndReport(sid: sid, turns: read.turns.count, ok: ok.count,
                   mismatch: mismatch.count, gaps: todo.count,
                   filled: filled, dry: dry)
    let line = "IS · \(sid)：转写 \(read.turns.count) 轮 / 已正确上报 \(ok.count) / "
        + "内容不一致 \(mismatch.count) / 缺口 \(todo.count)，回填 \(filled)"
        + "（自 t\(read.maxIndex + 1) 起）\(tail)\(dry ? "［dry-run］" : "")"
    logLine(line)
    FileHandle.standardError.write((line + "\n").data(using: .utf8)!)
}

// MARK: - isq: read-only lookup

func runSearch(_ query: String) {
    guard let response = HTTP.post(
        "/v1/simigo/search", json: ["query": query], timeout: 30)
    else {
        FileHandle.standardError.write(
            "search failed: no response\n".data(using: .utf8)!)
        exit(1)
    }
    if let failure = HTTP.failure(response) {
        FileHandle.standardError.write(
            "search failed: \(failure)\n".data(using: .utf8)!)
        exit(1)
    }
    let items = response["items"] as? [[String: Any]] ?? []
    var notes: [(String, String, String)] = []
    var others: [(String, String, String)] = []
    var seenNotes = Set<String>()
    for item in items {
        let kind = item["kind"] as? String ?? ""
        let locator = item["locator"] as? String ?? ""
        let text = (item["text"] as? String ?? "")
            .replacingOccurrences(of: "\\s+", with: " ",
                                  options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        if kind == "note" || kind == "note-superseded" {
            // A judgment may match several rows: report once, mark non-current ones.
            guard seenNotes.insert(locator).inserted else { continue }
            notes.append((locator, kind, text))
        } else {
            others.append((locator, kind, text))
        }
    }
    print("## 判断/账本（project_notes）\(notes.count) 条")
    for (locator, kind, text) in notes {
        print("- \(locator)  [\(kind)]  …\(String(text.prefix(160)))")
    }
    print("\n## 事实（对象/会话/文件）\(others.count) 条")
    for (locator, kind, text) in others.prefix(20) {
        print("- \(locator)  [\(kind)]  …\(String(text.prefix(160)))")
    }
    if notes.isEmpty && others.isEmpty {
        let reason = response["empty_reason"] as? String ?? ""
        print("\n（0 命中\(reason.isEmpty ? "" : "：\(reason)")）")
    }
    print("\n(open <note_id前缀> 看判断全文；get <object_id> 看对象全文)")
}

func runOpen(_ prefix: String) {
    guard let response = HTTP.get(
        "/v1/simigo/notes?note_id=\(prefix)", timeout: 10)
    else {
        FileHandle.standardError.write(
            "open failed: no response\n".data(using: .utf8)!)
        exit(1)
    }
    if let failure = HTTP.failure(response) {
        print("no note matches \(prefix)（\(failure)）")
        exit(1)
    }
    for note in response["notes"] as? [[String: Any]] ?? [] {
        print("## \(note["note_id"] as? String ?? "?")  \(note["kind"] as? String ?? "?")  \(note["recorded_at"] as? String ?? "")")
        let supersedes = note["supersedes"] as? String ?? ""
        print("supersedes: \(supersedes.isEmpty ? "-" : supersedes)")
        print("object_id: \(note["object_id"] as? String ?? "")")
        print((note["claim"] as? String ?? "").trimmingCharacters(
            in: .whitespacesAndNewlines))
        print("")
    }
}

func runGet(_ reference: String) {
    let id = reference.trimmingCharacters(in: .whitespaces)
    guard !id.isEmpty else {
        FileHandle.standardError.write(
            "usage: simigo-hook get <object_id>\n".data(using: .utf8)!)
        exit(2)
    }
    guard let response = HTTP.get(
        "/v1/simigo/is/object?id=\(id)", timeout: 20)
    else {
        FileHandle.standardError.write(
            "get failed: no response\n".data(using: .utf8)!)
        exit(1)
    }
    if let failure = HTTP.failure(response) {
        print("no object matches \(id)（\(failure)）")
        exit(1)
    }
    print("## \(response["object_id"] as? String ?? id)")
    if let content = response["content"] as? String {
        let cap = Int(ProcessInfo.processInfo
            .environment["SIMIGO_GET_MAX"] ?? "200000") ?? 200_000
        if content.count > cap {
            print(String(content.prefix(cap)))
            print("\n…truncated at \(cap) of \(content.count) chars")
        } else {
            print(content)
        }
    } else if let payload = response["payload"] {
        print(String(describing: payload))
    } else {
        print(String(describing: response))
    }
}

// MARK: - Entry points

// `isq` is a symlink to the same binary: it has no subcommands; `--open`/`--get`
// are its switches, so one implementation serves both and no script builds SQL.
let invokedAs = (CommandLine.arguments.first as NSString?)?.lastPathComponent ?? ""
var command = CommandLine.arguments.dropFirst().first ?? ""
var parameters = Array(CommandLine.arguments.dropFirst(2))
if invokedAs == "isq" {
    switch command {
    case "--open", "-o":
        command = "open"
        parameters = Array(CommandLine.arguments.dropFirst(2))
    case "--get", "-g":
        command = "get"
        parameters = Array(CommandLine.arguments.dropFirst(2))
    case "":
        break
    default:
        // isq "keywords…": the entire string is the query, first segment included.
        command = "search"
        parameters = Array(CommandLine.arguments.dropFirst(1))
    }
}
switch command {
case "session-start":
    runSessionStart()
case "compact-capture":
    runCompactCapture()
case "session-end":
    runSessionEnd()
case "search":
    let query = parameters.joined(separator: " ")
    guard !query.isEmpty else {
        FileHandle.standardError.write(
            "usage: simigo-hook search \"关键词…\"\n".data(using: .utf8)!)
        exit(2)
    }
    runSearch(query)
case "open":
    runOpen(parameters.first ?? "")
case "get":
    runGet(parameters.first ?? "")
default:
    FileHandle.standardError.write(
        ("usage: simigo-hook <session-start|compact-capture|session-end>\n"
         + "       simigo-hook search \"关键词…\"\n"
         + "       simigo-hook open <note_id前缀>\n"
         + "       simigo-hook get <object_id>\n")
            .data(using: .utf8)!)
    exit(2)
}
exit(0)
