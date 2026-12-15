import Foundation
import SimiGoRuntimeContract
import SimiGoInferenceHost

/// The portable host's settings as the shell edits them.
///
/// There is one file — `~/.simigo/config.json` — and one owner of each key.
/// This type reads and writes only the keys `PortableHost.Configuration`
/// consumes (`APIPort`, `LLaMAModelPath`, `LlamaServerBin`) inside the file's
/// `settings` block; `models`, `tuning`, `version` and every other key are
/// carried through untouched. A file that does not parse is never overwritten:
/// the shell reports it and leaves the bytes for the operator.
public struct ShellSettings: Equatable, Sendable {
    public var port: Int
    public var modelPath: String
    public var engineBinary: String

    public init(
        port: Int = InferenceNodeDefaults.apiPort,
        modelPath: String = "",
        engineBinary: String = ""
    ) {
        self.port = port
        self.modelPath = modelPath
        self.engineBinary = engineBinary
    }

    /// The one config file, resolved by the same managed root the host uses.
    public static func configURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        ManagedPaths.managedRoot(env: environment)
            .appendingPathComponent("config.json")
    }

    /// The host keys as saved. An absent or unreadable file yields the values
    /// the host itself falls back to, so the settings window still opens on a
    /// machine that has never been configured or whose file was damaged.
    public static func load(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ShellSettings {
        let defaults = ShellSettings()
        guard let data = try? Data(contentsOf: configURL(environment: environment)),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              let document = parsed as? [String: Any],
              let settings = document["settings"] as? [String: Any]
        else { return defaults }

        func text(_ key: String) -> String {
            if let value = settings[key] as? String { return value }
            if let number = settings[key] as? NSNumber { return number.stringValue }
            return ""
        }

        let rawPort = text("APIPort")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let port = rawPort.isEmpty ? defaults.port : (Int(rawPort) ?? defaults.port)
        return ShellSettings(
            port: port,
            modelPath: text("LLaMAModelPath")
                .trimmingCharacters(in: .whitespacesAndNewlines),
            engineBinary: text("LlamaServerBin")
                .trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Writes the host keys back into the same `config.json`. Every other block
    /// and key is preserved; a file that is not a JSON object is refused rather
    /// than replaced.
    public func save(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        guard (1...65535).contains(port) else {
            throw ShellSettingsError.invalidPort(port)
        }
        let url = Self.configURL(environment: environment)
        var document: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: url.path) {
            guard let parsed = try? JSONSerialization.jsonObject(with: data),
                  let existing = parsed as? [String: Any]
            else {
                throw ShellSettingsError.unreadableConfig(url.path)
            }
            document = existing
        }
        var settings = document["settings"] as? [String: Any] ?? [:]
        settings["APIPort"] = String(port)
        let model = modelPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if model.isEmpty {
            settings.removeValue(forKey: "LLaMAModelPath")
        } else {
            settings["LLaMAModelPath"] = model
        }
        let engine = engineBinary.trimmingCharacters(in: .whitespacesAndNewlines)
        if engine.isEmpty {
            settings.removeValue(forKey: "LlamaServerBin")
        } else {
            settings["LlamaServerBin"] = engine
        }
        document["settings"] = settings
        if document["version"] == nil { document["version"] = 3 }

        let data = try JSONSerialization.data(
            withJSONObject: document, options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
    }
}

public enum ShellSettingsError: Error, LocalizedError, Equatable {
    case invalidPort(Int)
    case unreadableConfig(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPort(let port):
            return "端口 \(port) 不在 1...65535 内"
        case .unreadableConfig(let path):
            return "\(path) 不是可解析的 JSON，未覆盖原文件"
        }
    }
}
