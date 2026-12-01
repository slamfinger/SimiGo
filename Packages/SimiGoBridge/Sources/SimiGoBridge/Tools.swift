import Foundation

public struct ToolError: Error, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// The MCP tool surface of the bridge, ported from the Python implementation:
/// read/search inside grants, optional write, and delegation to a local Codex.
public struct Toolbox {
    public let config: BridgeConfig

    public init(config: BridgeConfig) {
        self.config = config
    }

    public var delegateEnabled: Bool { config.enableCodexTasks }

    /// The Python bridge's `delegate` profile exposes only status plus the
    /// Codex tools; file tools exist in the `full` profile.
    private var fileToolsVisible: Bool { config.toolProfile != "delegate" }

    public func definitions() -> [[String: Any]] {
        var tools: [[String: Any]] = [
            [
                "name": "bridge_status",
                "description": "Check whether the local bridge is alive and which capabilities are available.",
                "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
            ],
        ]
        if fileToolsVisible {
            tools += [
            [
                "name": "list_grants",
                "description": "List user-approved local directories and their read, write, and execute permissions.",
                "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
            ],
            [
                "name": "search_files",
                "description": "Search text in user-approved readable directories.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "minLength": 1, "maxLength": 240],
                        "root": ["type": ["string", "null"], "default": NSNull()],
                        "max_results": ["type": "integer", "minimum": 1, "maximum": 200, "default": 50],
                    ],
                    "required": ["query"],
                    "additionalProperties": false,
                ],
            ],
            [
                "name": "read_file",
                "description": "Read a UTF-8 text file inside a user-approved readable directory.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "minLength": 1, "maxLength": 1000],
                        "max_chars": ["type": ["integer", "null"], "minimum": 1, "default": NSNull()],
                    ],
                    "required": ["path"],
                    "additionalProperties": false,
                ],
            ],
            [
                "name": "write_file",
                "description": "Write UTF-8 text to a file inside a user-approved writable directory.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "minLength": 1, "maxLength": 1000],
                        "content": ["type": "string", "maxLength": config.maxWriteChars],
                        "create_parents": ["type": "boolean", "default": false],
                    ],
                    "required": ["path", "content"],
                    "additionalProperties": false,
                ],
            ],
            ]
        }
        if delegateEnabled {
            tools.append([
                "name": "codex_delegate",
                "description": "Delegate one concrete local task to local Codex when the user explicitly asks for it. Returns the Codex thread id and its final message.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "task": ["type": "string", "minLength": 1, "maxLength": 20_000],
                        "cwd": ["type": ["string", "null"], "default": NSNull()],
                        "expected_result": ["type": ["string", "null"], "default": NSNull()],
                        "sandbox_mode": [
                            "type": ["string", "null"],
                            "enum": ["read_only", "workspace_write", "danger_full_access", NSNull()],
                            "default": NSNull(),
                        ],
                        "bridge_session_id": ["type": ["string", "null"], "default": NSNull()],
                        "wait_timeout_s": ["type": "number", "exclusiveMinimum": 0, "maximum": 1200, "default": 600],
                    ],
                    "required": ["task"],
                    "additionalProperties": false,
                ],
            ])
        }
        return tools
    }

    public func call(name: String, arguments: [String: Any]) throws -> String {
        switch name {
        case "bridge_status": return status()
        case "list_grants": return grants()
        case "search_files": return try search(arguments)
        case "read_file": return try read(arguments)
        case "write_file": return try write(arguments)
        case "codex_delegate": return try delegate(arguments)
        default: throw ToolError("unknown tool: \(name)")
        }
    }

    private func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    private func status() -> String {
        json([
            "status": "ok",
            "server": "simigo-bridge",
            "version": "0.1.0",
            "trust_mode": config.trustMode,
            "tool_profile": config.toolProfile,
            "codex_tasks": delegateEnabled,
            "grants": config.grants.count,
            "pid": ProcessInfo.processInfo.processIdentifier,
        ])
    }

    private func grants() -> String {
        json(config.grants.map { grant -> [String: Any] in
            var item: [String: Any] = [
                "path": grant.resolved.path,
                "read": grant.read,
                "write": grant.write,
                "execute": grant.execute,
            ]
            if let name = grant.name { item["name"] = name }
            return item
        })
    }

    private func string(_ arguments: [String: Any], _ key: String) throws -> String {
        guard let value = arguments[key] as? String, !value.isEmpty else {
            throw ToolError("\(key) must be a non-empty string")
        }
        return value
    }

    private func search(_ arguments: [String: Any]) throws -> String {
        let query = try string(arguments, "query")
        let maxResults = min(max((arguments["max_results"] as? Int) ?? 50, 1), 200)
        let roots: [URL]
        if let rawRoot = arguments["root"] as? String, !rawRoot.isEmpty {
            let url = PathPolicy.expand(rawRoot)
            _ = try PathPolicy.grant(for: url, in: config.grants, access: .read)
            roots = [url]
        } else {
            roots = config.grants.filter(\.read).map(\.resolved)
        }
        guard !roots.isEmpty else { throw ToolError("no readable grant is configured") }

        var hits: [String] = []
        var scanned = 0
        let skipped: Set<String> = [".git", "node_modules", ".build", "DerivedData", ".swiftpm"]
        for root in roots where hits.count < maxResults {
            let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey]
            guard let walker = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles], errorHandler: { _, _ in true }
            ) else { continue }
            for case let file as URL in walker {
                scanned += 1
                if scanned > 20_000 || hits.count >= maxResults { break }
                if skipped.contains(file.lastPathComponent) {
                    walker.skipDescendants()
                    continue
                }
                guard (try? file.resourceValues(forKeys: Set(keys)))?.isRegularFile == true else { continue }
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    if line.range(of: query, options: .caseInsensitive) != nil {
                        let relative = file.path.replacingOccurrences(of: root.path + "/", with: "")
                        hits.append("\(root.lastPathComponent)/\(relative):\(index + 1): \(line.prefix(400))")
                        if hits.count >= maxResults { break }
                    }
                }
            }
        }
        return json(["query": query, "scanned_files": scanned, "count": hits.count, "hits": hits])
    }

    private func read(_ arguments: [String: Any]) throws -> String {
        let rawPath = try string(arguments, "path")
        let url = PathPolicy.expand(rawPath)
        _ = try PathPolicy.grant(for: url, in: config.grants, access: .read)
        guard let data = try? Data(contentsOf: url) else {
            throw ToolError("cannot read: \(url.path)")
        }
        guard var text = String(data: data, encoding: .utf8) else {
            throw ToolError("file is not UTF-8 text: \(url.path)")
        }
        let requested = (arguments["max_chars"] as? Int) ?? config.maxFileChars
        let limit = min(max(requested, 1), config.maxFileChars)
        var truncated = false
        if text.count > limit {
            text = String(text.prefix(limit))
            truncated = true
        }
        return json([
            "path": url.path, "chars": text.count,
            "truncated": truncated, "content": text,
        ])
    }

    private func write(_ arguments: [String: Any]) throws -> String {
        let rawPath = try string(arguments, "path")
        guard let content = arguments["content"] as? String else {
            throw ToolError("content must be a string")
        }
        guard content.count <= config.maxWriteChars else {
            throw ToolError("content exceeds \(config.maxWriteChars) characters")
        }
        let url = PathPolicy.expand(rawPath)
        _ = try PathPolicy.grant(for: url, in: config.grants, access: .write, sensitiveCheck: false)
        if arguments["create_parents"] as? Bool == true {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
        }
        try content.write(to: url, atomically: true, encoding: .utf8)
        return json(["path": url.path, "chars": content.count, "written": true])
    }

    private func delegate(_ arguments: [String: Any]) throws -> String {
        guard delegateEnabled else {
            throw ToolError("codex_delegate is disabled; set enable_codex_tasks = true")
        }
        let task = try string(arguments, "task")
        let timeout = min(max((arguments["wait_timeout_s"] as? Double) ?? 600, 1), 1200)
        let sandbox = arguments["sandbox_mode"] as? String
        let resume = arguments["bridge_session_id"] as? String

        let cwd: URL
        if let rawCwd = arguments["cwd"] as? String, !rawCwd.isEmpty {
            cwd = PathPolicy.expand(rawCwd)
            _ = try PathPolicy.grant(for: cwd, in: config.grants, access: .execute)
        } else if let first = config.grants.first(where: \.execute) {
            cwd = first.resolved
        } else {
            throw ToolError("no executable grant is configured for codex_delegate")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw ToolError("cwd does not exist or is not a directory: \(cwd.path)")
        }

        var prompt = task
        if let expected = arguments["expected_result"] as? String, !expected.isEmpty {
            prompt += "\n\nExpected result: \(expected)"
        }
        let result = try CodexRunner.run(
            prompt: prompt, cwd: cwd, sandbox: sandbox, resume: resume, timeout: timeout
        )
        return json([
            "thread_id": result.threadID ?? NSNull(),
            "answer": result.answer,
            "exit_code": result.exitCode,
            "timed_out": result.timedOut,
            "cwd": cwd.path,
        ])
    }
}

public struct CodexOutcome {
    public let answer: String
    public let threadID: String?
    public let exitCode: Int32
    public let timedOut: Bool
}

public enum CodexRunner {
    public static func run(prompt: String, cwd: URL, sandbox: String?,
                           resume: String?, timeout: TimeInterval) throws -> CodexOutcome {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("simigo-bridge-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let answerFile = work.appendingPathComponent("answer.md")
        let eventsFile = work.appendingPathComponent("events.jsonl")
        let errorFile = work.appendingPathComponent("stderr.log")
        FileManager.default.createFile(atPath: eventsFile.path, contents: nil)
        FileManager.default.createFile(atPath: errorFile.path, contents: nil)

        var arguments = ["codex", "exec", "--json", "--skip-git-repo-check",
                         "--cd", cwd.path, "-o", answerFile.path]
        if let sandbox { arguments += ["-s", sandbox] }
        if let resume, !resume.isEmpty {
            arguments += ["resume", resume]
        }
        arguments.append("-")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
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
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            _ = finished.wait(timeout: .now() + 10)
        }
        try? outHandle.close()
        try? errHandle.close()

        let answer = (try? String(contentsOf: answerFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let threadID = threadID(in: eventsFile)
        if !timedOut, process.terminationStatus != 0, answer.isEmpty {
            let detail = (try? String(contentsOf: errorFile, encoding: .utf8)) ?? ""
            throw ToolError("codex exited with \(process.terminationStatus): \(detail.suffix(500))")
        }
        return CodexOutcome(
            answer: answer, threadID: threadID ?? resume,
            exitCode: timedOut ? 124 : process.terminationStatus, timedOut: timedOut
        )
    }

    static func threadID(in events: URL) -> String? {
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
