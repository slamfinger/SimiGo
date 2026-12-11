import Foundation
import SimiGoRuntimeContract
#if canImport(Dispatch)
import Dispatch
#endif

/// The review channel: three MCP tools a cloud session can use to look at
/// local work — search, read, and one delegated Codex task.
///
/// This is not a second server. The transport, JSON-RPC envelope, identity and
/// grant-free containment all come from the MCP facade next door; the only new
/// authority here is "a registered path root is the boundary". Registered roots
/// already carry the user's approval, so no parallel grant table is introduced.
extension HTTPServer {
    static let reviewChannelToolNames: Set<String> = [
        "simigo_file_search",
        "simigo_file_read",
        "simigo_codex_delegate",
    ]

    static var reviewChannelToolDefinitions: [[String: Any]] {
        [
            [
                "name": "simigo_file_search",
                "description":
                    "Search text inside registered work roots (locator_type=path). "
                    + "Returns file:line hits. Read-only; candidates are not conclusions.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string"],
                        "root_id": ["type": "string"],
                        "max_results": ["type": "integer"],
                    ],
                    "required": ["query"],
                ],
            ],
            [
                "name": "simigo_file_read",
                "description":
                    "Read a UTF-8 text file inside a registered work root. "
                    + "Credential-shaped paths are refused.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string"],
                        "max_chars": ["type": "integer"],
                    ],
                    "required": ["path"],
                ],
            ],
            [
                "name": "simigo_codex_delegate",
                "description":
                    "Hand one concrete local task to Codex inside a registered work root. "
                    + "Returns the Codex thread id and its final message. "
                    + "The answer is advisory and is not written to the Information Space.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "task": ["type": "string"],
                        "cwd": ["type": "string"],
                        "expected_result": ["type": "string"],
                        "sandbox_mode": ["type": "string"],
                        "session_id": ["type": "string"],
                        "timeout_seconds": ["type": "integer"],
                    ],
                    "required": ["task"],
                ],
            ],
        ]
    }

    static func runReviewChannelTool(
        name: String, arguments: [String: Any],
        databaseURL: URL = ManagedPaths.databaseURL
    ) throws -> [String: Any] {
        let roots = try reviewRoots(databaseURL: databaseURL)
        guard !roots.isEmpty else {
            throw MCPToolError.invalidArguments(
                "no registered path root; register one with simigo_root_register first")
        }
        switch name {
        case "simigo_file_search":
            return try reviewSearch(arguments: arguments, roots: roots)
        case "simigo_file_read":
            return try reviewRead(arguments: arguments, roots: roots)
        case "simigo_codex_delegate":
            return try reviewDelegate(arguments: arguments, roots: roots)
        default:
            throw MCPToolError.unknownTool(name)
        }
    }

    // MARK: - boundary

    private struct ReviewRoot {
        let id: String
        let path: String
        let url: URL
    }

    private static func reviewRoots(databaseURL: URL) throws -> [ReviewRoot] {
        let rows = try openESISDatabase(databaseURL).listRoots(category: "work")
        return rows.compactMap { row in
            guard row.locatorType == "path",
                  let raw = row.displayName, raw.hasPrefix("/") else { return nil }
            let url = URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { return nil }
            return ReviewRoot(id: row.rootID, path: url.path, url: url)
        }
    }

    private static func reviewContained(_ raw: String, roots: [ReviewRoot]) throws -> (ReviewRoot, URL) {
        guard raw.hasPrefix("/") else {
            throw MCPToolError.invalidArguments("path must be absolute")
        }
        let url = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
            .resolvingSymlinksInPath().standardizedFileURL
        for root in roots where url.path == root.path || url.path.hasPrefix(root.path + "/") {
            return (root, url)
        }
        throw MCPToolError.invalidArguments("path is outside every registered work root")
    }

    private static let reviewSensitiveSuffixes: Set<String> = [
        ".pem", ".key", ".p12", ".pfx", ".crt", ".cer",
    ]
    private static let reviewSensitiveNames: Set<String> = [
        ".env", ".envrc", ".netrc", ".npmrc", ".pypirc", "credentials.json",
        "id_rsa", "id_ed25519", "known_hosts",
    ]
    private static let reviewSensitiveKeywords = [
        "api_key", "apikey", "auth_token", "credential", "oauth", "password", "secret",
    ]

    private static func reviewIsSensitive(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        let suffix = url.pathExtension.lowercased()
        if reviewSensitiveNames.contains(name) || name.hasPrefix(".env.") { return true }
        if !suffix.isEmpty, reviewSensitiveSuffixes.contains("." + suffix) { return true }
        let parts = url.pathComponents.map { $0.lowercased() }
        if parts.contains(where: { [".ssh", ".aws", ".gnupg", ".kube", ".docker"].contains($0) }) {
            return true
        }
        return reviewSensitiveKeywords.contains(where: { name.contains($0) })
    }

    // MARK: - tools

    private static func reviewSearch(
        arguments: [String: Any], roots: [ReviewRoot]
    ) throws -> [String: Any] {
        guard let query = arguments["query"] as? String, !query.isEmpty else {
            throw MCPToolError.invalidArguments("query is required")
        }
        let limit = min(max((arguments["max_results"] as? Int) ?? 50, 1), 200)
        let scoped: [ReviewRoot]
        if let rootID = arguments["root_id"] as? String, !rootID.isEmpty {
            scoped = roots.filter { $0.id == rootID }
            guard !scoped.isEmpty else {
                throw MCPToolError.invalidArguments("unknown root_id: \(rootID)")
            }
        } else {
            scoped = roots
        }

        let skipped: Set<String> = [".git", "node_modules", ".build", "DerivedData", ".swiftpm"]
        var hits: [String] = []
        var scanned = 0
        for root in scoped where hits.count < limit {
            // Roots often carry a symlink prefix (/var vs /private/var, temp dirs too),
            // but the enumerator returns the real path. Stripping a literal "/" fails,
            // leaves an absolute path; `note.txt:2:` offsets vanish. Normalize both first.
            let base = root.url.standardizedFileURL.resolvingSymlinksInPath().path
            guard let walker = FileManager.default.enumerator(
                at: root.url, includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles], errorHandler: { _, _ in true }
            ) else { continue }
            for case let file as URL in walker {
                scanned += 1
                if scanned > 20_000 || hits.count >= limit { break }
                if skipped.contains(file.lastPathComponent) {
                    walker.skipDescendants()
                    continue
                }
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                      !reviewIsSensitive(file),
                      let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    guard line.range(of: query, options: .caseInsensitive) != nil else { continue }
                    let full = file.standardizedFileURL.resolvingSymlinksInPath().path
                    let relative = full.hasPrefix(base + "/")
                        ? String(full.dropFirst(base.count + 1))
                        : file.lastPathComponent
                    hits.append("\(relative):\(index + 1): \(line.prefix(400))")
                    if hits.count >= limit { break }
                }
            }
        }
        return ["query": query, "scanned_files": scanned, "count": hits.count, "hits": hits]
    }

    private static func reviewRead(
        arguments: [String: Any], roots: [ReviewRoot]
    ) throws -> [String: Any] {
        guard let path = arguments["path"] as? String, !path.isEmpty else {
            throw MCPToolError.invalidArguments("path is required")
        }
        let (_, url) = try reviewContained(path, roots: roots)
        guard !reviewIsSensitive(url) else {
            throw MCPToolError.invalidArguments("path looks like a credential store")
        }
        guard let data = try? Data(contentsOf: url),
              var text = String(data: data, encoding: .utf8) else {
            throw MCPToolError.invalidArguments("not a readable UTF-8 file: \(url.path)")
        }
        let limit = min(max((arguments["max_chars"] as? Int) ?? 200_000, 1), 400_000)
        var truncated = false
        if text.count > limit {
            text = String(text.prefix(limit))
            truncated = true
        }
        return ["path": url.path, "chars": text.count, "truncated": truncated, "content": text]
    }

    private static func reviewDelegate(
        arguments: [String: Any], roots: [ReviewRoot]
    ) throws -> [String: Any] {
        guard let task = arguments["task"] as? String, !task.isEmpty else {
            throw MCPToolError.invalidArguments("task is required")
        }
        let root: ReviewRoot
        if let raw = arguments["cwd"] as? String, !raw.isEmpty {
            (root, _) = try reviewContained(raw, roots: roots)
        } else {
            root = roots[0]
        }
        var prompt = task
        if let expected = arguments["expected_result"] as? String, !expected.isEmpty {
            prompt += "\n\nExpected result: \(expected)"
        }
        let timeout = min(max((arguments["timeout_seconds"] as? Int) ?? 600, 1), 1200)
        let outcome = try runReviewCodex(
            prompt: prompt, cwd: root.url,
            sandbox: arguments["sandbox_mode"] as? String,
            resume: arguments["session_id"] as? String,
            timeout: timeout
        )
        return [
            "thread_id": outcome.threadID ?? "",
            "answer": outcome.answer,
            "exit_code": outcome.exitCode,
            "timed_out": outcome.timedOut,
            "cwd": root.url.path,
        ]
    }

    private struct ReviewCodexOutcome {
        let answer: String
        let threadID: String?
        let exitCode: Int
        let timedOut: Bool
    }

    /// A bundle launched from Finder inherits launchd's PATH, which holds none of the
    /// directories a user-installed CLI lands in — so `env codex` exited 127 even
    /// though `~/.local/bin/codex` existed. Widening the child's search path is
    /// lookup, not a gate: nothing is allowed or refused by it.
    static func delegateSearchPath(
        current: String, home: String = NSHomeDirectory()
    ) -> String {
        let extra = [
            "\(home)/.local/bin",
            "\(home)/.codex/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
        let present = current.split(separator: ":").map(String.init)
        return (present + extra.filter { !present.contains($0) }).joined(separator: ":")
    }

    /// The delegate's environment: the app's own, with the two variables a CLI needs
    /// to exist and to find its own configuration.
    static func delegateEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var environment = base
        if environment["HOME"]?.isEmpty ?? true {
            environment["HOME"] = NSHomeDirectory()
        }
        // The child's HOME decides where its own binaries live, so read it back.
        environment["PATH"] = delegateSearchPath(
            current: base["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin",
            home: environment["HOME"] ?? NSHomeDirectory())
        return environment
    }

    private static func runReviewCodex(
        prompt: String, cwd: URL, sandbox: String?,
        resume: String?, timeout: Int
    ) throws -> ReviewCodexOutcome {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("simigo-review-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let answerFile = work.appendingPathComponent("answer.md")
        let eventsFile = work.appendingPathComponent("events.jsonl")
        let errorFile = work.appendingPathComponent("stderr.log")
        FileManager.default.createFile(atPath: eventsFile.path, contents: nil)
        FileManager.default.createFile(atPath: errorFile.path, contents: nil)

        var arguments = ["codex", "exec", "--json", "--skip-git-repo-check",
                         "--cd", cwd.path, "-o", answerFile.path]
        if let sandbox, !sandbox.isEmpty { arguments += ["-s", sandbox] }
        if let resume, !resume.isEmpty { arguments += ["resume", resume] }
        arguments.append("-")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        process.environment = delegateEnvironment()
        process.currentDirectoryURL = cwd
        let stdin = Pipe()
        process.standardInput = stdin
        let outHandle = try FileHandle(forWritingTo: eventsFile)
        let errHandle = try FileHandle(forWritingTo: errorFile)
        process.standardOutput = outHandle
        process.standardError = errHandle
        try process.run()
        stdin.fileHandleForWriting.write(Data(prompt.utf8))
        try? stdin.fileHandleForWriting.close()

        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            process.waitUntilExit()
            finished.signal()
        }
        var timedOut = false
        if finished.wait(timeout: .now() + .seconds(timeout)) == .timedOut {
            timedOut = true
            process.terminate()
            _ = finished.wait(timeout: .now() + 10)
        }
        try? outHandle.close()
        try? errHandle.close()

        let answer = (try? String(contentsOf: answerFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let threadID = reviewThreadID(eventsFile)
        if !timedOut, process.terminationStatus != 0, answer.isEmpty {
            let detail = (try? String(contentsOf: errorFile, encoding: .utf8)) ?? ""
            throw MCPToolError.invalidArguments(
                "codex exited with \(process.terminationStatus): \(detail.suffix(400))")
        }
        return ReviewCodexOutcome(
            answer: answer, threadID: threadID ?? resume,
            exitCode: timedOut ? 124 : Int(process.terminationStatus), timedOut: timedOut)
    }

    private static func reviewThreadID(_ events: URL) -> String? {
        guard let text = try? String(contentsOf: events, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] as? String == "thread.started",
                  let id = object["thread_id"] as? String, !id.isEmpty else { continue }
            return id
        }
        return nil
    }
}
