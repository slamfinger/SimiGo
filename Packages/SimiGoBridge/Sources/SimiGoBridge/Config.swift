import Foundation

public struct Grant: Equatable, Sendable {
    public var path: String
    public var name: String?
    public var read: Bool
    public var write: Bool
    public var execute: Bool

    public init(path: String, name: String? = nil, read: Bool = true,
                write: Bool = false, execute: Bool = false) {
        self.path = path
        self.name = name
        self.read = read
        self.write = write
        self.execute = execute
    }

    public var resolved: URL {
        PathPolicy.expand(path)
    }
}

/// The subset of the Python bridge's TOML that this module needs: flat keys
/// plus `[[grants]]` tables. Anything else is ignored, not rejected, so the
/// existing config file keeps working unchanged.
public struct BridgeConfig: Sendable {
    public var host = "127.0.0.1"
    public var port = 8766
    public var authToken = ""
    public var connectorSecret = ""
    public var trustMode = "restricted"
    public var toolProfile = "full"
    public var enableCodexTasks = false
    public var maxFileChars = 200_000
    public var maxWriteChars = 400_000
    public var grants: [Grant] = []

    public init() {}

    public static func defaultPath() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex-chatgpt-bridge/config.toml")
    }

    public static func load(path: URL = BridgeConfig.defaultPath()) throws -> BridgeConfig {
        let text = try String(contentsOf: path, encoding: .utf8)
        return parse(toml: text)
    }

    public static func parse(toml: String) -> BridgeConfig {
        var config = BridgeConfig()
        var currentGrant: Grant?

        func commit() {
            if let grant = currentGrant {
                config.grants.append(grant)
                currentGrant = nil
            }
        }
        func value(_ raw: String) -> String {
            var text = raw.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("\""), text.hasSuffix("\""), text.count >= 2 {
                text = String(text.dropFirst().dropLast())
                text = text.replacingOccurrences(of: "\\\"", with: "\"")
                text = text.replacingOccurrences(of: "\\\\", with: "\\")
            }
            return text
        }

        for rawLine in toml.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line == "[[grants]]" {
                commit()
                currentGrant = Grant(path: "")
                continue
            }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            let rawValue = value(String(line[line.index(after: equals)...]))

            if currentGrant != nil {
                switch key {
                case "path": currentGrant?.path = rawValue
                case "name": currentGrant?.name = rawValue
                case "read": currentGrant?.read = rawValue == "true"
                case "write": currentGrant?.write = rawValue == "true"
                case "execute": currentGrant?.execute = rawValue == "true"
                default: break
                }
                continue
            }
            switch key {
            case "host": config.host = rawValue
            case "port": config.port = Int(rawValue) ?? config.port
            case "auth_token": config.authToken = rawValue
            case "connector_secret": config.connectorSecret = rawValue
            case "trust_mode": config.trustMode = rawValue
            case "tool_profile": config.toolProfile = rawValue
            case "enable_codex_tasks": config.enableCodexTasks = rawValue == "true"
            case "max_file_chars": config.maxFileChars = Int(rawValue) ?? config.maxFileChars
            case "max_write_chars": config.maxWriteChars = Int(rawValue) ?? config.maxWriteChars
            default: break
            }
        }
        commit()
        config.grants = config.grants.filter { !$0.path.isEmpty }
        return config
    }
}
