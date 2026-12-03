import Foundation
import SimiGoRuntimeContract

public enum AppKey: String, CaseIterable, Sendable {
    case modelPath = "SelectedModelPath"
    case modelReference = "SelectedModelReference"
    case mlxModelPath = "MLXModelPath"
    case llamaModelPath = "LLaMAModelPath"
    case backendSelection = "BackendSelection"
    case cloudAPIProfile = "CloudAPIProfile"
    /// 云端上游的声明列表：每条一个云端路由，id 就是供应商的模型名本身
    /// （2026-12-02 起不再加 `cloud:` 前缀）。单条的老键 `cloudAPIProfile`
    /// 仍被读取（迁移），但新写入只落到这里。
    case cloudAPIProfiles = "CloudAPIProfiles"
    case selectedEngine = "SelectedEngine"
    case llamaCppRoot = "LlamaCppRoot"
    case llamaServerBin = "LlamaServerBin"
    case apiListenMode = "APIListenMode"
    case apiPort = "APIPort"
    case bonjourName = "BonjourName"
    case qoderCollectionEnabled = "QoderCollectionEnabled"
    case qoderScanRoot = "QoderScanRoot"
    /// 操作者选过的模型目录（换行分隔的绝对路径）。空 = 只扫 Hugging Face
    /// 缓存候选根。这里存的是"去哪些目录找"，不是"用哪个模型"——装载仍按
    /// `/v1/models` 的 id 走一次引擎切换。
    case localModelRoots = "LocalModelRoots"
    /// 最后一次真正装载成功的本地模型 id。重启不保留内存里的权重，但保留
    /// 「上次用的是哪个」——启动时按它恢复，客户端才不会撞上「尚未加载」。
    case lastLocalModelID = "LastLocalModelID"
    case sourceTimeExportDirectory = "simigo.sourceTimeExportDirectory"
    /// 人在设置里给 IS 消费契约加的一段自定义追加：跟着契约一起交付，
    /// 但不写回 note——正文一旦可编辑，就不再是同一份约定了。
    case isContractAddendum = "simigo.isContractAddendum"
    /// 诊断日志总开关。不设 = 跟构建默认走（Debug 开、Release 关），
    /// 设了就以它为准——装机后的 Release 也要能不开具重编就把日志打开。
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
            // nil = Qoder 自己的默认根（~/.qoder-cn/projects）。用户在采集桥
            // 窗口里选过的目录才落盘。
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
            // nil = 没设过，跟构建默认走（Debug 开、Release 关）。
            return nil
        }
    }
}

/// 时间回填的来源目录：信息采集时选的同一个目录（一次性导入，不是监听器）。
/// 设置页的手动补录与启动时的自动补时间吃同一份路径，所以只在这里解一次。
public enum SourceTimeExport {
    public static var directory: URL? {
        guard
            let path = UserDefaults.standard.string(
                forKey: AppKey.sourceTimeExportDirectory.rawValue),
            !path.isEmpty
        else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// 导出目录下面还常有一层：`<目录>/deepseek_data-*/conversations.json`、
    /// `<目录>/Google AI Studio/<标题>`。只往下看一层——再深就是在猜别人的目录结构了。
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

    /// 声明给 Agent 的云端上游列表。每条在 `/v1/models` 里就是一个
    /// 以模型名为 id 的路由；不同 Agent 可以在同一个 SimiGo 上选不同的那条。
    ///
    /// 老的单条键 `cloudAPIProfile` 只在列表键不存在时读一次（迁移），
    /// 一旦有了列表，读写都只看列表——否则「删掉最后一条」会被迁移复活。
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
            // 单条键跟着最后一条走：旧版本读到的仍是「一个能用的配置」，
            // 而不是删除后残留的幽灵。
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

    /// 采集桥的扫描根。nil = Qoder 默认 `~/.qoder-cn/projects`。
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

    /// 上次装载成功的本地模型（`/v1/models` 的 id）。只用于启动恢复；
    /// 装载本身仍按 id 走一次引擎切换。
    nonisolated public static var lastLocalModelID: String? {
        get {
            let value = (get(.lastLocalModelID) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        set { set(newValue, for: .lastLocalModelID) }
    }

    /// 模型发现用的目录列表。顺序即扫描顺序；空列表表示只扫 HF 缓存。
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
