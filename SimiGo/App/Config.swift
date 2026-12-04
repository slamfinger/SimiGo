import Foundation
import SimiGoRuntimeContract

public enum AppKey: String, CaseIterable, Sendable {
    case modelPath = "SelectedModelPath"
    case modelReference = "SelectedModelReference"
    case mlxModelPath = "MLXModelPath"
    case llamaModelPath = "LLaMAModelPath"
    case backendSelection = "BackendSelection"
    case cloudAPIProfile = "CloudAPIProfile"
    /// Declared cloud upstreams: one cloud route per entry, with the provider's
    /// model name as the id itself (no `cloud:` prefix). The singular `cloudAPIProfile`
    /// key remains readable for compatibility; new writes go only here.
    case cloudAPIProfiles = "CloudAPIProfiles"
    case selectedEngine = "SelectedEngine"
    case llamaCppRoot = "LlamaCppRoot"
    case llamaServerBin = "LlamaServerBin"
    case apiListenMode = "APIListenMode"
    case apiPort = "APIPort"
    case bonjourName = "BonjourName"
    case qoderCollectionEnabled = "QoderCollectionEnabled"
    case qoderScanRoot = "QoderScanRoot"
    /// Operator-selected model directories (newline-separated absolute paths). Empty
    /// means scan only Hugging Face cache candidate roots. This stores where to look,
    /// not which model; loading still switches the engine once by `/v1/models` id.
    case localModelRoots = "LocalModelRoots"
    /// Last successfully loaded local model id. A restart drops weights from memory
    /// but keeps which model was last used; startup restores it to avoid "not loaded".
    case lastLocalModelID = "LastLocalModelID"
    case sourceTimeExportDirectory = "simigo.sourceTimeExportDirectory"
    /// User addendum to the IS consumption contract: delivered with the contract but not
    /// written back to the note; an editable body is no longer the same contract.
    case isContractAddendum = "simigo.isContractAddendum"
    /// Diagnostic log master switch. Unset follows build default: on in Debug, off in
    /// Release. When set, it wins; installed Release can enable logs without a rebuild.
    case traceDiagnostics = "simigo.traceDiagnostics"

    nonisolated public var defaultValue: String? {
        switch self {
        case .selectedEngine:
            return "mlx-native"
        case .llamaCppRoot:
            return "\(NSHomeDirectory())/llama.cpp"
        case .llamaServerBin:
            return "\(NSHomeDirectory())/llama.cpp/build/bin/llama-server"
        case .cloudAPIProfile:
            return nil
        case .cloudAPIProfiles:
            return nil
        case .modelPath:
            return nil
        case .modelReference:
            return nil
        case .mlxModelPath:
            return nil
        case .llamaModelPath:
            return nil
        case .backendSelection:
            return BackendSelection.mlx.rawValue
        case .apiListenMode:
            return "localhost"
        case .apiPort:
            return "\(InferenceNodeDefaults.apiPort)"
        case .bonjourName:
            return "SimiGo"
        case .qoderCollectionEnabled:
            // Off unless the operator turns it on: the collector reads a live
            // third-party transcript tree, so it must never start implicitly.
            return "0"
        case .qoderScanRoot:
            // nil means Qoder's default root (~/.qoder-cn/projects). Only a directory
            // chosen in the collection bridge window is persisted.
            return nil
        case .localModelRoots:
            return nil
        case .lastLocalModelID:
            return nil
        case .sourceTimeExportDirectory:
            return nil
        case .isContractAddendum:
            return nil
        case .traceDiagnostics:
            // nil means unset: follow the build default (on in Debug, off in Release).
            return nil
        }
    }
}

/// Time backfill source: the collection directory (one-time import, not a watcher).
/// Settings manual backfill and startup auto-backfill resolve that path only once.
public enum SourceTimeExport {
    public static var directory: URL? {
        guard
            let path = UserDefaults.standard.string(
                forKey: AppKey.sourceTimeExportDirectory.rawValue),
            !path.isEmpty
        else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// Export dirs often have one more level: `deepseek_data-*/conversations.json`
    /// and `<dir>/Google AI Studio/<title>`. Only one level inspected; deeper guesses.
    public static func subdirectories(_ dir: URL) -> [URL] {
        let entries =
            (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return [dir]
            + entries.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
    }

    public static func deepseekFile(_ dir: URL) -> URL? {
        for candidate in subdirectories(dir) {
            let file = candidate.appendingPathComponent("conversations.json")
            if FileManager.default.fileExists(atPath: file.path) { return file }
        }
        return nil
    }
}

public enum APIListenMode: String, CaseIterable, Codable, Sendable {
    case localhost
    case lan

    nonisolated public var host: String {
        switch self {
        case .localhost:
            return InferenceNodeDefaults.defaultBindHost
        case .lan:
            return InferenceNodeDefaults.lanBindHost
        }
    }

    nonisolated public var displayName: String {
        switch self {
        case .localhost:
            return "仅本机"
        case .lan:
            return "局域网"
        }
    }
}

public struct AppConfig: Sendable {
    nonisolated(unsafe) private static let defs = UserDefaults.standard
    nonisolated private static let modelPrefix = "model_cfg_"

    nonisolated public static func set(_ val: String?, for key: AppKey) {
        if let val {
            defs.set(val, forKey: key.rawValue)
        } else {
            defs.removeObject(forKey: key.rawValue)
        }
    }

    nonisolated public static func get(_ key: AppKey) -> String? {
        let value = defs.string(forKey: key.rawValue)
        return (value?.isEmpty ?? true) ? key.defaultValue : value
    }

    nonisolated public static func reset(_ key: AppKey) {
        defs.removeObject(forKey: key.rawValue)
    }

    nonisolated public static func resetAll() {
        AppKey.allCases.forEach(reset)
    }

    // MARK: - Cloud API profile (non-secret settings only)

    nonisolated public static var cloudAPIProfile: CloudAPIProfile? {
        get {
            guard let raw = get(.cloudAPIProfile),
                  let data = raw.data(using: .utf8)
            else { return nil }
            return try? JSONDecoder().decode(CloudAPIProfile.self, from: data)
        }
        set {
            if let newValue,
               let data = try? JSONEncoder().encode(newValue),
               let raw = String(data: data, encoding: .utf8) {
                set(raw, for: .cloudAPIProfile)
            } else {
                set(nil, for: .cloudAPIProfile)
            }
        }
    }

    /// Cloud upstreams declared to agents: each entry is one route in `/v1/models` with
    /// the model name as id; different agents on one SimiGo can pick different routes.
    ///
    /// The singular `cloudAPIProfile` key is read only when the list key is absent;
    /// once list exists, read/write use only it; deleting last entry cannot revive it.
    nonisolated public static var cloudAPIProfiles: [CloudAPIProfile] {
        get {
            if let raw = get(.cloudAPIProfiles),
               let data = raw.data(using: .utf8),
               let list = try? JSONDecoder().decode([CloudAPIProfile].self, from: data) {
                return list
            }
            return cloudAPIProfile.map { [$0] } ?? []
        }
        set {
            if newValue.isEmpty {
                set(nil, for: .cloudAPIProfiles)
                set(nil, for: .cloudAPIProfile)
                return
            }
            if let data = try? JSONEncoder().encode(newValue),
               let raw = String(data: data, encoding: .utf8) {
                set(raw, for: .cloudAPIProfiles)
            }
            // The singular key mirrors the last entry: a reader of the key still gets a
            // usable configuration, not a ghost left behind after deletion.
            cloudAPIProfile = newValue.last
        }
    }

    // MARK: - API Network Configuration

    nonisolated public static var apiListenMode: APIListenMode {
        get {
            APIListenMode(rawValue: get(.apiListenMode) ?? "localhost") ?? .localhost
        }
        set {
            set(newValue.rawValue, for: .apiListenMode)
        }
    }

    nonisolated public static var isLANEnabled: Bool {
        get {
            apiListenMode == .lan
        }
        set {
            apiListenMode = newValue ? .lan : .localhost
        }
    }

    nonisolated public static func setLANEnabled(_ enabled: Bool) {
        apiListenMode = enabled ? .lan : .localhost
    }

    nonisolated public static var apiHost: String {
        switch apiListenMode {
        case .localhost:
            return InferenceNodeDefaults.defaultBindHost
        case .lan:
            return InferenceNodeDefaults.localAdvertisedHost
        }
    }

    nonisolated public static var apiPort: Int {
        get {
            let value = Int(get(.apiPort) ?? "\(InferenceNodeDefaults.apiPort)") ?? InferenceNodeDefaults.apiPort
            return max(1, min(value, 65535))
        }
        set {
            set(String(max(1, min(newValue, 65535))), for: .apiPort)
        }
    }

    nonisolated public static var apiListenPort: Int {
        isLANEnabled
            ? InferenceNodeDefaults.listenerPort(forConfiguredPort: apiPort)
            : apiPort
    }

    nonisolated public static var apiListenAddress: String {
        "\(apiHost):\(apiListenPort)"
    }

    nonisolated public static var localAPIBaseURL: URL {
        URL(string: "http://\(InferenceNodeDefaults.defaultBindHost):\(apiPort)/v1")!
    }

    nonisolated public static var lanAPIBaseURL: URL {
        URL(string: "https://\(InferenceNodeDefaults.localAdvertisedHost):\(InferenceNodeDefaults.listenerPort(forConfiguredPort: apiPort))/v1")!
    }

    nonisolated public static var currentAPIBaseURL: URL {
        switch apiListenMode {
        case .localhost:
            return localAPIBaseURL
        case .lan:
            return lanAPIBaseURL
        }
    }

    nonisolated public static var localAPIAddress: String {
        "http://\(InferenceNodeDefaults.defaultBindHost):\(apiPort)/v1"
    }

    nonisolated public static var lanAPIAddress: String {
        "https://\(InferenceNodeDefaults.localAdvertisedHost):\(InferenceNodeDefaults.listenerPort(forConfiguredPort: apiPort))/v1"
    }

    nonisolated public static var currentAPIAddress: String {
        switch apiListenMode {
        case .localhost:
            return localAPIAddress
        case .lan:
            return lanAPIAddress
        }
    }

    // MARK: - Bonjour

    nonisolated public static var bonjourName: String {
        get {
            let value = get(.bonjourName) ?? "SimiGo"
            return value.isEmpty ? "SimiGo" : value
        }
        set {
            let value = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            set(value.isEmpty ? "SimiGo" : value, for: .bonjourName)
        }
    }

    // MARK: - Qoder collection (opt-in, read-only)

    nonisolated public static var qoderCollectionEnabled: Bool {
        get {
            get(.qoderCollectionEnabled) == "1"
        }
        set {
            set(newValue ? "1" : "0", for: .qoderCollectionEnabled)
        }
    }

    /// Collection bridge scan root. nil means Qoder's default `~/.qoder-cn/projects`.
    nonisolated public static var qoderScanRootPath: String? {
        get {
            guard let raw = get(.qoderScanRoot) else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        set {
            set(newValue, for: .qoderScanRoot)
        }
    }

    // MARK: - Local model roots

    /// Last successfully loaded local model (`/v1/models` id). Used only for startup
    /// restore; loading itself still switches the engine once by id.
    nonisolated public static var lastLocalModelID: String? {
        get {
            let value = (get(.lastLocalModelID) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        set { set(newValue, for: .lastLocalModelID) }
    }

    /// Model discovery directories. Order is scan order; empty means scan only HF cache.
    nonisolated public static var localModelRoots: [String] {
        get {
            (get(.localModelRoots) ?? "")
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        set {
            let cleaned = newValue
                .map { ($0 as NSString).expandingTildeInPath }
                .filter { !$0.isEmpty }
            set(cleaned.isEmpty ? nil : cleaned.joined(separator: "\n"),
                for: .localModelRoots)
        }
    }

    // MARK: - Portable model reference (root_id + relative identity)

    /// The durable, portable identity of the selected model. SimiGo persists
    /// (root_id + relative_path), never an absolute local path as the authority;
    /// the machine locator is resolved from the external Hugging Face cache at
    /// runtime, and a model is never copied into `.simigo`.
    nonisolated public static var selectedModelReference: ModelReference? {
        get {
            guard let raw = get(.modelReference), let data = raw.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(ModelReference.self, from: data)
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue),
               let str = String(data: data, encoding: .utf8) {
                set(str, for: .modelReference)
            } else {
                set(nil, for: .modelReference)
            }
        }
    }

    /// Resolve the persisted reference to a current-machine file URL, or nil when
    /// it is absent under every external cache root (fail-closed, never invents).
    nonisolated public static var resolvedSelectedModelURL: URL? {
        guard let ref = selectedModelReference else { return nil }
        return ModelDiscovery.resolve(ref)
    }

    /// Persist a portable reference derived from a selected absolute path when the
    /// path lives under an external cache root; clears it otherwise.
    nonisolated public static func persistReference(forAbsolutePath path: String) {
        if let ref = ModelDiscovery.reference(forAbsolutePath: path) {
            selectedModelReference = ref
        } else {
            selectedModelReference = nil
        }
    }

    // MARK: - Model Config

    nonisolated public static func savedConfig(for path: String) -> ModelConfig? {
        let key = modelPrefix + modelName(from: path)
        guard let data = defs.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(ModelConfig.self, from: data)
    }

    nonisolated public static func save(_ config: ModelConfig, for path: String) {
        let key = modelPrefix + modelName(from: path)
        if let data = try? JSONEncoder().encode(config) {
            defs.set(data, forKey: key)
        }
    }

    nonisolated public static func recommendedConfig(for path: String) -> ModelConfig? {
        ModelConfig.fromModel(path)
    }

    nonisolated public static func remove(for path: String) {
        defs.removeObject(forKey: modelPrefix + modelName(from: path))
    }

    // MARK: - LLaMA.cpp

    nonisolated public static var llamaCppRoot: URL? {
        url(for: .llamaCppRoot, exec: false)
    }

    nonisolated public static var llamaServerBin: URL? {
        url(for: .llamaServerBin, exec: true)
    }

    private nonisolated static func url(for key: AppKey, exec: Bool) -> URL? {
        guard let path = get(key) else { return nil }
        let url = URL(fileURLWithPath: path)
        let reachable = (try? url.checkResourceIsReachable()) == true
        let executable = !exec || FileManager.default.isExecutableFile(atPath: path)
        return reachable && executable ? url : nil
    }

    nonisolated public static var defaultLlamaCppPath: String {
        "\(NSHomeDirectory())/llama.cpp"
    }

    nonisolated public static var defaultLlamaServerBinPath: String {
        "\(defaultLlamaCppPath)/build/bin/llama-server"
    }

    // MARK: - Reset Network Settings

    nonisolated public static func resetAPISettings() {
        reset(.apiListenMode)
        reset(.apiPort)
        reset(.bonjourName)
    }
}
