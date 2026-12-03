import Foundation
import AppKit
import SwiftUI
import Combine
import Synchronization
import SimiGoRuntimeContract
import Darwin

// MARK: - Error

public enum ServiceError: LocalizedError, Sendable {
    case notLoaded
    case portInUse(Int)
    case startupTimeout
    case backendNotAvailable(String)

    public var errorDescription: String? {
        switch self {
        case .notLoaded: return "运行时未加载模型"
        case .portInUse(let port): return "端口 \(port) 已被占用"
        case .startupTimeout: return "服务启动超时"
        case .backendNotAvailable(let msg): return msg
        }
    }
}

// MARK: - Global Shared Process Helpers

/// The one entry point to a local-model switch, callable from outside the main
/// actor (the HTTP door runs off it). It only forwards to the owner; the
/// arbitration itself stays in `Service.loadHubModel(id:)`.
@MainActor
public func loadLocalModel(id: String) async throws -> String {
    try await Service.shared.loadHubModel(id: id)
}

nonisolated private func runShell(_ command: String) async -> String {
    await Task.detached(priority: .utility) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-c", command]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }.value
}

nonisolated private func processIDsOnPort(_ port: Int) async -> [Int32] {
    let output = await runShell("lsof -nP -tiTCP:\(port) -sTCP:LISTEN 2>/dev/null")
    return output.split(whereSeparator: \.isNewline).compactMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
}

nonisolated private func processCommandLine(_ pid: Int32) async -> String {
    await runShell("ps -p \(pid) -o command= 2>/dev/null")
}

nonisolated private func isProcessMatch(_ command: String, executable: String) -> Bool {
    let expectedName = URL(fileURLWithPath: executable).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !expectedName.isEmpty else { return false }
    return command.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().contains(expectedName)
}

nonisolated private func cleanupOwnedProcessesOnPort(_ port: Int, executable: String) async -> Bool {
    let pids = await processIDsOnPort(port)
    guard !pids.isEmpty else { return true }
    var foundForeignProcess = false
    for pid in pids {
        let command = await processCommandLine(pid)
        if isProcessMatch(command, executable: executable) {
            kill(pid, SIGKILL)
        } else {
            foundForeignProcess = true
        }
    }
    if foundForeignProcess { return false }
    try? await Task.sleep(nanoseconds: 150_000_000)
    return (await processIDsOnPort(port)).isEmpty
}

// MARK: - Backend Configuration

public struct BackendConfig: Sendable {
    public let name: String
    private let customExecutable: String?

    /// `executable` together with WHICH of the four fallback levels produced it.
    /// The engine identity ledger records the level, because "some binary
    /// answered" is not the same evidence as "the operator-pinned binary
    /// answered" (spec §1.1). Semantics of `executable` are unchanged.
    public var executableResolution: (path: String, resolver: String) {
        guard kind == .gguf else { return ("", "not-gguf") }
        if let custom = customExecutable, !custom.isEmpty { return (custom, "custom") }
        if let configured = AppConfig.llamaServerBin?.path, FileManager.default.fileExists(atPath: configured) {
            return (configured, "app-config")
        }
        if let system = EnvManager.findSystemLlamaServer() { return (system, "system") }
        return (AppConfig.defaultLlamaServerBinPath, "default")
    }

    public var executable: String { executableResolution.path }

    /// ModelInfo + ModelConfig + Port → 一次性编译为 launchArgs。
    /// ProcessRuntime 不重新生成参数。
    public let args: @Sendable (ModelInfo, ModelConfig, Int) -> [String]
    public let healthEndpoint: String
    public let startupTimeout: TimeInterval
    public let kind: ModelKind

    public init(name: String, customExecutable: String? = nil, args: @escaping @Sendable (ModelInfo, ModelConfig, Int) -> [String], healthEndpoint: String, startupTimeout: TimeInterval, kind: ModelKind) {
        self.name = name
        self.customExecutable = customExecutable
        self.args = args
        self.healthEndpoint = healthEndpoint
        self.startupTimeout = startupTimeout
        self.kind = kind
    }

    // MARK: - llama.cpp Argument Builder

    nonisolated public static let llama = BackendConfig(
        name: "llama.cpp",
        customExecutable: nil,
        args: { info, config, port in
            let modelAlias = modelName(from: info.path)
            let endpoint = InferenceNodeConfiguration.shared.snapshot()
            let environment = ProcessInfo.processInfo.environment
            let configuredParallel = Int(environment["SIMIGO_LLAMA_PARALLEL"] ?? "1") ?? 1
            // 上限 4 由 owner 2026-10-30 放开（此前为 2）；默认仍为 1。
            let parallelSlots = max(1, min(4, configuredParallel))
            let configuredNGL = Int(environment["SIMIGO_LLAMA_NGL"] ?? "\(config.gpuLayers)") ?? config.gpuLayers
            let gpuLayers = max(0, min(999, configuredNGL))
            var args: [String] = [
                "--model", info.path,
                "--port", "\(port)",
                "--host", endpoint.bindHost,
                "--alias", modelAlias,
                "--parallel", "\(parallelSlots)",
                "--cache-prompt",
                "--slots",
                "--cache-type-k", "q4_0",
                "--cache-type-v", "q4_0",
                "-ngl", "\(gpuLayers)",
                "-b", "1024",
                "-ub", "512",
                "--ctx-size", "\(max(1024, config.ctxSize))"
            ]
            args.reserveCapacity(42)

            // MARK: Chat Template / Jinja

            if config.useChatTemplate {
                let lowerPath = info.path.lowercased()
                let template: String
                if !config.chatTemplate.isEmpty {
                    template = config.chatTemplate
                } else if lowerPath.contains("qwen") || config.codexMode {
                    template = "chatml"
                } else {
                    template = ""
                }
                if !template.isEmpty {
                    args.append(contentsOf: ["--chat-template", template])
                }
                if config.jinja || config.codexMode || !config.chatTemplate.isEmpty {
                    args.append("--jinja")
                }
            }

            // MARK: Speculative Decoding

            let speculativeEnabled = config.useMTP
            if speculativeEnabled {
                if let draft = info.draftModelPath, !draft.isEmpty, FileManager.default.fileExists(atPath: draft) {
                    let draftName = URL(fileURLWithPath: draft).lastPathComponent
                    let specType = Detector.isDFlashModel(draftName) ? "draft-dflash" : "draft-mtp"
                    let defaultNMax = max(1, config.specDraftNMax)
                    let configuredNMax = Int(environment["SIMIGO_LLAMA_SPEC_NMAX"] ?? "\(defaultNMax)") ?? defaultNMax
                    let nMax = max(1, min(8, configuredNMax))
                    args.append(contentsOf: ["--model-draft", draft, "--spec-type", specType, "--spec-draft-n-max", "\(nMax)"])
                    if gpuLayers > 0 {
                        args.append(contentsOf: ["--spec-draft-ngl", "\(gpuLayers)"])
                    }
                    Service.log("⚡ Speculative Decoding: ON | type=\(specType) | nMax=\(nMax) | draft=\(draftName)")
                } else {
                    Service.log("⚠️ Speculative Decode 已启用，但未找到有效 Draft 模型，跳过。", level: .warning)
                }
            }

            // MARK: Flash Attention

            let flashAttention = environment["SIMIGO_LLAMA_FLASH_ATTN"] ?? "on"
            let flashEnabled = !["off", "0", "false"].contains(flashAttention.lowercased())
            args.append(contentsOf: ["--flash-attn", flashEnabled ? "on" : "off"])

            // MARK: Multi-Modal Projector

            if let mmproj = info.mmprojPath, !mmproj.isEmpty, FileManager.default.fileExists(atPath: mmproj) {
                args.append(contentsOf: ["--mmproj", mmproj])
            }

            // MARK: Sampling

            args.append(contentsOf: [
                "--temp", "\(config.temperature)",
                "--top-p", "\(config.topP)",
                "--top-k", "\(config.topK)",
                "--min-p", "\(config.minP)",
                "--repeat-penalty", "\(config.repeatPenalty)",
                "--presence-penalty", "\(config.presencePenalty)"
            ])

            return args
        },
        healthEndpoint: "/health",
        startupTimeout: 180,
        kind: .gguf
    )
}

// MARK: - Runtime Protocol

public protocol Runtime: AnyObject, Sendable {
    var isRunning: Bool { get }
    var isGenerating: Bool { get }
    var isInProcess: Bool { get }
    /// 常驻网关的后端视图：本地引擎以 `servesHTTP: false` 装载时提供。
    var gatewayBackend: HTTPServer.Backend? { get }
    func start(_ info: ModelInfo, port: Int) async throws
    func start(port: Int) async throws
    func stop() async
    func checkHealth() async -> Bool
}

public extension Runtime {
    /// Model-backed runtimes keep their existing ModelInfo entry point. A
    /// runtime that can start without local weights (Cloud API / IS host)
    /// implements this overload explicitly.
    func start(port: Int) async throws {
        throw ServiceError.backendNotAvailable(
            "当前推理后端需要本地模型，不能使用无模型启动入口")
    }

    /// 常驻网关的后端视图：本地引擎以 `servesHTTP: false` 装载时提供，
    /// 由网关代持唯一的监听器。外部进程 / 云端路由没有这一份。
    var gatewayBackend: HTTPServer.Backend? { nil }
}

// MARK: - External Process Runtime

final class ProcessRuntime: Runtime, @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var process: Process?
        var isRunning = false
        var isStopping = false
        var port = InferenceNodeDefaults.apiPort
        var healthURLString = ""
    }

    private let state = Mutex(State())
    private let config: BackendConfig
    private let launchArgs: [String]

    var isInProcess: Bool { false }
    var isRunning: Bool { state.withLock { $0.isRunning } }
    var isGenerating: Bool { false }

    init(config: BackendConfig, launchArgs: [String]) {
        self.config = config
        self.launchArgs = launchArgs
    }

    // MARK: Process Creation

    private func createProcess(with info: ModelInfo, port: Int) -> Process {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: config.executable)
        task.arguments = launchArgs

        var environment = ProcessRunner.env()
        if config.kind == .gguf {
            let binDirectory = (config.executable as NSString).deletingLastPathComponent
            environment["PATH"] = "\(binDirectory):/opt/homebrew/bin:/usr/local/bin:\(environment["PATH"] ?? "")"
        }

        task.environment = environment
        task.qualityOfService = .userInitiated

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        task.standardOutput = stdoutPipe
        task.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            RuntimeTraceLogger.shared.rawProcessOutput(data)
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            RuntimeTraceLogger.shared.rawProcessOutput(data)
        }

        task.terminationHandler = { [weak self] process in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil

            let remainingStdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let remainingStderr = stderrPipe.fileHandleForReading.readDataToEndOfFile()

            if !remainingStdout.isEmpty {
                RuntimeTraceLogger.shared.rawProcessOutput(remainingStdout)
            }
            if !remainingStderr.isEmpty {
                RuntimeTraceLogger.shared.rawProcessOutput(remainingStderr)
            }

            guard let self else { return }
            let stopping = self.state.withLock { $0.isStopping }
            if stopping { return }

            let exitCode = process.terminationStatus
            if exitCode != 0 {
                Service.log("❌ \(self.config.name) 异常退出 (Exit Code: \(exitCode))", level: .error)
            }

            self.state.withLock {
                $0.isRunning = false
                $0.process = nil
            }

            RuntimeTraceLogger.shared.flush()
        }

        return task
    }

    // MARK: Start

    func start(_ info: ModelInfo, port: Int) async throws {
        state.withLock {
            $0.port = port
            $0.isStopping = false
            $0.healthURLString = "http://127.0.0.1:\(port)" + config.healthEndpoint
        }

        Service.log("🌐 \(config.name) Endpoint: bind=127.0.0.1:\(port)")

        // 引擎身份账本：这一次 launch 用的是哪一枚二进制、由哪一级回落解析出来、
        // 自述什么版本、入口与同目录 dylib 集合的摘要、启动参数摘要。
        // 只记不判：不 gate 启动、不校验自述（spec §6）。
        let resolution = config.executableResolution
        if !resolution.path.isEmpty {
            EngineIdentityLedger.record(
                reason: EngineIdentityLedger.Reason.launch,
                executablePath: resolution.path,
                resolver: resolution.resolver,
                launchArgs: launchArgs)
        }

        let pids = await processIDsOnPort(port)

        if !pids.isEmpty {
            var foreignProcessFound = false

            for pid in pids {
                let command = await processCommandLine(pid)
                if isProcessMatch(command, executable: config.executable) {
                    kill(pid, SIGKILL)
                } else {
                    foreignProcessFound = true
                }
            }

            if foreignProcessFound {
                throw ServiceError.portInUse(port)
            }

            try? await Task.sleep(nanoseconds: 150_000_000)

            if !(await processIDsOnPort(port)).isEmpty {
                throw ServiceError.portInUse(port)
            }
        }

        let task = createProcess(with: info, port: port)
        Service.log("🚀 启动外部推理后端 \(config.name) | 端口: \(port)")

        do {
            try task.run()
        } catch {
            state.withLock {
                $0.process = nil
                $0.isRunning = false
            }
            throw ServiceError.backendNotAvailable("无法启动 \(config.name): \(error.localizedDescription)")
        }

        state.withLock {
            $0.process = task
            $0.isRunning = true
        }

        do {
            try await waitReady(port, timeout: config.startupTimeout)
        } catch {
            state.withLock {
                $0.isStopping = true
                $0.isRunning = false
            }

            task.terminationHandler = nil

            if let stdout = task.standardOutput as? Pipe {
                stdout.fileHandleForReading.readabilityHandler = nil
            }
            if let stderr = task.standardError as? Pipe {
                stderr.fileHandleForReading.readabilityHandler = nil
            }

            if task.isRunning {
                kill(task.processIdentifier, SIGKILL)
            }

            if task.isRunning {
                task.waitUntilExit()
            }

            state.withLock {
                $0.process = nil
                $0.isRunning = false
                $0.isStopping = false
            }

            RuntimeTraceLogger.shared.flush()
            throw error
        }

        state.withLock {
            $0.isStopping = false
        }
    }

    // MARK: Stop

    func stop() async {
        let (process, port) = state.withLock { currentState -> (Process?, Int) in
            currentState.isStopping = true
            let process = currentState.process
            let port = currentState.port
            currentState.process = nil
            currentState.isRunning = false
            return (process, port)
        }

        guard let process else {
            _ = await cleanupOwnedProcessesOnPort(port, executable: config.executable)
            state.withLock { $0.isStopping = false }
            RuntimeTraceLogger.shared.flush()
            return
        }

        let pid = process.processIdentifier
        process.terminationHandler = nil

        if let stdout = process.standardOutput as? Pipe {
            stdout.fileHandleForReading.readabilityHandler = nil
        }
        if let stderr = process.standardError as? Pipe {
            stderr.fileHandleForReading.readabilityHandler = nil
        }

        if process.isRunning {
            kill(pid, SIGKILL)
        }

        await killProcessTree(pid: pid)

        if process.isRunning {
            process.waitUntilExit()
        }

        _ = await cleanupOwnedProcessesOnPort(port, executable: config.executable)

        state.withLock {
            $0.process = nil
            $0.isRunning = false
            $0.isStopping = false
        }

        RuntimeTraceLogger.shared.flush()
    }

    // MARK: Process Tree

    private func killProcessTree(pid: Int32) async {
        _ = await runShell("pkill -9 -P \(pid) 2>/dev/null")
    }

    // MARK: Ready Check

    private func waitReady(_ port: Int, timeout: TimeInterval) async throws {
        let start = Date()
        try await Task.sleep(nanoseconds: 250_000_000)

        while Date().timeIntervalSince(start) < timeout {
            try Task.checkCancellation()

            let alive = state.withLock { $0.isRunning }
            guard alive else {
                throw ServiceError.startupTimeout
            }

            if await checkHealth() {
                let elapsed = Date().timeIntervalSince(start)
                Service.log("✅ \(config.name) 后端就绪 (\(String(format: "%.1f", elapsed))秒)")
                return
            }

            try await Task.sleep(nanoseconds: 400_000_000)
        }

        throw ServiceError.startupTimeout
    }

    // MARK: Health

    func checkHealth() async -> Bool {
        let healthURLString = state.withLock { $0.healthURLString }

        guard !healthURLString.isEmpty, let url = URL(string: healthURLString) else {
            return false
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 1.0

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }
}

// MARK: - Service

/// Which listener this process is hosting. The ES/IS host serves `/mcp` and
/// the IS read routes without a model; it is not a model backend.
public enum HostMode: Equatable, Sendable {
    case idle
    case model
    case informationSpace
}

/// 一行 `/v1/models` 的本地投影。设置面板的选择器和 Agent 看到的是同一份
/// 列表：id 是装载的唯一入口，engine/state 只用于显示。
public struct ModelCatalogChoice: Identifiable, Hashable, Sendable {
    public let id: String
    public let engine: String
    public let state: String
    public var isCloud: Bool { ModelRouteID.isCloud(id) }
    public var isLoaded: Bool { state == "loaded" }
}

public extension Service {
    /// 面板和菜单只列"真能选的东西"：探测到的云端路由 + 本机权重。
    /// 代称 `local`、引擎名（mlx / llama / gguf…）是路由标签，不是可装的
    /// 模型，列出来只会让人点了没反应。
    static let pseudoModelIDs: Set<String> = [
        "local", "mlx", "llama", "llama.cpp", "gguf", "mlx-native",
    ]
}

@MainActor
public final class Service: ObservableObject {
    public static let shared = Service()

    public enum LogLevel: Int {
        case debug
        case info
        case warning
        case error
    }

    @Published public var status = "已停止"
    @Published public var isRunning = false
    @Published public var modelPath = ""
    @Published public var mlxModelPath = ""
    @Published public var llamaModelPath = ""
    @Published public var backendSelection: BackendSelection {
        didSet { AppConfig.set(backendSelection.rawValue, for: .backendSelection) }
    }
    @Published public private(set) var hostMode: HostMode = .idle
    @Published public var config = ModelConfig()
    @Published public private(set) var inferenceNode = InferenceNodeConfiguration.shared
    /// Execution State 窗口的引擎只读投影（nil = 无进程内执行状态）。
    @Published public private(set) var executionState: EngineExecutionStateSnapshot?

    /// 去哪些目录找模型（换行存的绝对路径）。与"用哪个模型"分开：这里改了
    /// 只是重扫发现列表，不碰正在服务的引擎。
    @Published public private(set) var modelRoots: [String] = []
    /// `/v1/models` 的本地投影。云端路由在时它也含云端条目——id 就是模型名，
    /// 本地条目是 `org/name`，靠有没有 `/` 分家（`ModelRouteID`）。
    @Published public private(set) var modelChoices: [ModelCatalogChoice] = []
    @Published public var selectedModelChoiceID = ""
    /// 声明过的云端上游（面板里那一列）。每条在 `/v1/models` 里是一个
    /// 以模型名为 id 的路由；这里只是同一份声明的可观察副本。
    @Published public private(set) var cloudAPIProfiles: [CloudAPIProfile] = []
    /// 每条声明实际可选到的模型：探测得到的清单；探测不可用时就是手工兜底
    /// 的那一个。面板照它显示「探测到 N 个」，Agent 只认路由表里的 id。
    @Published public private(set) var cloudAPIDiscoveredModels: [String: [String]] = [:]

    private let runtimeState = Mutex<Runtime?>(nil)
    /// 常驻网关：唯一监听器（/mcp、IS 路由、云端转发、本地引擎）由它持有。
    /// 换本地模型只替换它背后的后端，不重建 listener、不动 connection 表。
    private var hostRuntime: InformationSpaceRuntime?
    private let cloudAPIRoutes = CloudAPIRouteRegistry()
    private var healthTask: Task<Void, Never>?
    /// Invalidates delayed restart work as soon as a health loop is cancelled or replaced.
    private var healthTaskGeneration = UUID()
    private var backendKind: ModelKind?
    private var isStarting = false
    private var isRestarting = false
    /// 每轮 refresh 自增。探测是网络 I/O，回来时配置可能已经又变了——旧一轮
    /// 的结果必须丢掉，否则面板上刚删掉的那条会在几秒后「复活」。
    private var cloudRouteGeneration = 0

    // MARK: Init

    public init() {
        let savedPath = AppConfig.get(.modelPath) ?? ""
        self.modelPath = savedPath
        self.backendSelection = BackendSelection(rawValue: AppConfig.get(.backendSelection) ?? "") ?? .mlx
        self.mlxModelPath = AppConfig.get(.mlxModelPath) ?? ""
        self.llamaModelPath = AppConfig.get(.llamaModelPath) ?? ""

        if savedPath.isEmpty {
            switch backendSelection {
            case .mlx: modelPath = mlxModelPath
            case .llamaCpp: modelPath = llamaModelPath
            case .cloudAPI: modelPath = ""
            }
        } else if backendSelection == .cloudAPI {
            // Local model paths remain persisted independently so switching
            // back from Cloud API does not lose the selected local checkpoints.
            modelPath = ""
        }

        if !savedPath.isEmpty {
            self.config = resolveConfig(for: savedPath)
        }

        // Unified path resolution: when the persisted portable reference resolves to
        // a live model under the external cache, prefer it over any stale absolute
        // path (this survives a cache relocation) and refresh the runtime locators.
        if backendSelection != .cloudAPI, let url = AppConfig.resolvedSelectedModelURL {
            let resolved = url.path
            if resolved != modelPath, FileManager.default.fileExists(atPath: resolved) {
                modelPath = resolved
                AppConfig.set(resolved, for: .modelPath)
                switch ModelDetector.detect(path: resolved).kind {
                case .mlx: mlxModelPath = resolved; AppConfig.set(resolved, for: .mlxModelPath)
                case .gguf: llamaModelPath = resolved; AppConfig.set(resolved, for: .llamaModelPath)
                }
                self.config = resolveConfig(for: resolved)
            }
        }

        let node = InferenceNodeConfiguration.fromEnvironment(defaultPort: AppConfig.apiPort)

        InferenceNodeConfiguration.configure(
            bindHost: node.bindHost,
            advertisedHost: node.advertisedHost,
            port: node.configuredPort,
            bonjourEnabled: node.bonjourEnabled
        )

        inferenceNode = InferenceNodeConfiguration.shared
        cloudAPIProfiles = AppConfig.cloudAPIProfiles
        refreshCloudAPIProvider()
        modelRoots = AppConfig.localModelRoots
        // The protocol layer asks for a load by id and never learns what an
        // engine is; this closure is the whole of that knowledge it can reach.
        ModelArbitration.load = { id in
            try await loadLocalModel(id: id)
        }
    }

    /// Rebuild the Cloud API routes without replacing the active listener or
    /// unloading a local model. Runtime HTTPServers read this registry live.
    ///
    /// 列表里的每一条声明就是一个以模型名为 id 的路由；缺 Key 的那条被跳过并记
    /// 一条日志，其余照常上线——一份 Key 没读到不该让整张表变空。
    public func refreshCloudAPIProvider() {
        cloudRouteGeneration += 1
        let generation = cloudRouteGeneration
        let profiles = AppConfig.cloudAPIProfiles
        guard !profiles.isEmpty else {
            publishCloudRoutes([])
            return
        }
        // 读 Keychain 可能弹系统授权框。这一句原来在 Service.init() 的同步路径上，
        // 于是 applicationDidFinishLaunching 会停在这里等一个人点「允许」——
        // app 的 HTTP 服务、数据库、菜单栏全都起不来，而日志里一个字都没有。
        // 路由装配本身是惰性的（HTTPServer 实时读 registry），晚一轮 runloop
        // 完成结果完全相同，但启动不再依赖一个需要人干预的对话框。
        var runnable: [CloudAPIProfile] = []
        for profile in profiles where (try? profile.validate()) != nil {
            runnable.append(profile)
        }
        if runnable.count != profiles.count {
            Self.log(
                "Cloud API: \(profiles.count - runnable.count) 条声明未通过校验，已跳过",
                level: .warning)
        }
        guard !runnable.isEmpty else {
            publishCloudRoutes([])
            return
        }
        Task.detached(priority: .utility) {
            var providers: [CloudAPIGenerationProvider] = []
            var missing: [String] = []
            for profile in runnable {
                let read = Result {
                    try CloudAPIKeychainStore.shared.read(
                        credentialID: profile.credentialID)
                }
                let apiKey: String
                switch read {
                case .success(let storedKey?):
                    apiKey = storedKey
                case .failure(let error):
                    missing.append("\(profile.name): \(error.localizedDescription)")
                    continue
                case .success(nil):
                    missing.append(profile.name)
                    continue
                }

                // 供应商有哪些模型，由 SimiGo 拿自己的 Key 去问。Key 不出
                // Keychain 一步，Agent 只认 `/v1/models` 里出来的 id。
                var models: [ProbedCloudModel] = []
                do {
                    models = try await OpenAICompatibleClient.probeModels(
                        profile: profile, apiKey: apiKey)
                } catch {
                    Self.log(
                        "Cloud API: \(profile.name) 探测模型清单失败"
                            + "（\(error.localizedDescription)）",
                        level: .warning)
                }
                if models.isEmpty {
                    let fallback = profile.model.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    guard !fallback.isEmpty else {
                        Self.log(
                            "Cloud API: \(profile.name) 没探测到模型，也没有"
                                + "手工兜底模型名，已跳过",
                            level: .warning)
                        missing.append("\(profile.name): 探测不到模型")
                        continue
                    }
                    Self.log(
                        "Cloud API: \(profile.name) 没探测到模型，退回手工兜底 "
                            + fallback,
                        level: .warning)
                    models = [ProbedCloudModel(id: fallback)]
                } else {
                    Self.log(
                        "Cloud API: \(profile.name) 探测到 \(models.count) 个模型")
                }
                for model in models {
                    if let provider = try? CloudAPIGenerationProvider(
                        profile: profile, apiKey: apiKey, model: model.id,
                        displayName: model.displayName,
                        contextWindow: model.contextWindow) {
                        providers.append(provider)
                    }
                }
            }
            await MainActor.run {
                guard self.cloudRouteGeneration == generation else {
                    Self.log(
                        "Cloud API: 这一轮探测回来时配置已变，结果丢弃"
                            + "（generation \(generation)）")
                    return
                }
                self.publishCloudRoutes(providers, missing: missing)
            }
        }
    }

    /// 路由表只有一个写入口：装路由、记账、再把 `/v1/models` 的本地投影刷一遍，
    /// 免得面板里的选择器比实际路由晚一拍。
    private func publishCloudRoutes(
        _ providers: [CloudAPIGenerationProvider], missing: [String] = []
    ) {
        cloudAPIRoutes.install(providers)
        var discovered: [String: [String]] = [:]
        for provider in providers {
            discovered[provider.profile.id, default: []]
                .append(provider.providerModelID)
            Self.log(
                "[CLOUD_ROUTE] enabled id=\(provider.routeModelID) "
                    + "provider=\(provider.providerModelID)")
        }
        cloudAPIDiscoveredModels = discovered.mapValues { $0.sorted() }
        if !missing.isEmpty {
            Self.log(
                "Cloud API: 未启用 \(missing.joined(separator: ", "))"
                    + "（缺 Keychain 凭据，或探测不到模型且无兜底）",
                level: .warning)
        }
        Task { await refreshModelChoices() }
    }

    /// 声明表变了（面板增删改）之后调一次：可观察副本 + 路由一起更新。
    public func reloadCloudProfiles() {
        cloudAPIProfiles = AppConfig.cloudAPIProfiles
        refreshCloudAPIProvider()
    }

    public var hasStartTarget: Bool {
        switch backendSelection {
        case .mlx: return canStartLocal(.mlx)
        case .llamaCpp: return canStartLocal(.gguf)
        case .cloudAPI:
            return AppConfig.cloudAPIProfiles.contains { profile in
                (try? profile.validate()) != nil
                    && (try? CloudAPIKeychainStore.shared.read(
                        credentialID: profile.credentialID)) != nil
            }
        }
    }

    public func canStartLocal(_ expectedKind: ModelKind) -> Bool {
        let path = expectedKind == .gguf ? llamaModelPath : mlxModelPath
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return false }
        return ModelDetector.detect(path: path).kind == expectedKind
    }

    public var isInformationSpaceHostRunning: Bool {
        isRunning && hostMode == .informationSpace
    }

    public var backendDisplayName: String {
        switch backendSelection {
        case .mlx: return ModelKind.mlx.displayName
        case .llamaCpp: return ModelKind.gguf.displayName
        case .cloudAPI: return "Cloud API"
        }
    }

    public func selectModel(_ path: String) {
        guard FileManager.default.fileExists(atPath: path) else { return }

        switch ModelDetector.detect(path: path).kind {
        case .mlx:
            mlxModelPath = path
            AppConfig.set(path, for: .mlxModelPath)
        case .gguf:
            llamaModelPath = path
            AppConfig.set(path, for: .llamaModelPath)
        }

        modelPath = path
        AppConfig.set(path, for: .modelPath)
        // Portable identity: persist (root_id + relative) when the model lives in an
        // external cache root; the absolute path remains only as a runtime locator.
        AppConfig.persistReference(forAbsolutePath: path)
    }

    public func start(_ selection: BackendSelection) async {
        if selection == .cloudAPI {
            // Enabling Cloud API adds a request route to the listener that is
            // already serving (or starts the model-free IS host if none is).
            // It must never load local weights: the button says "Cloud API",
            // and a click that cold-loads an 18 GB MLX model is a different
            // action than the one the operator asked for (measured 2026-12-02
            // 01:22:21 — save+enable unloaded the old model and started MLX).
            await startCloudAPI()
            return
        }
        backendSelection = selection
        await startSelected()
    }

    // MARK: Logging

    nonisolated private static var consoleLoggingEnabled: Bool {
        let value = ProcessInfo.processInfo.environment["SIMIGO_LOG_CONSOLE"]?.lowercased()
        return value == "1" || value == "true" || value == "on"
    }

    nonisolated public static func log(_ message: String, level: LogLevel = .info) {
        let icon: String

        switch level {
        case .debug: icon = "🔍"
        case .info: icon = "ℹ️"
        case .warning: icon = "⚠️"
        case .error: icon = "❌"
        }

        let line = "\(icon) \(message)"
        // debug 档归入 verbose（2026-11-05）：逐帧轮询类提示默认不落档，
        // `SIMIGO_TRACE_VERBOSE=1` 时与旧行为一致。
        if level == .debug {
            RuntimeTraceLogger.shared.traceVerbose(line)
        } else {
            RuntimeTraceLogger.shared.trace(line)
        }

        if consoleLoggingEnabled || level.rawValue >= LogLevel.warning.rawValue {
            print(line)
        }
    }

    // MARK: Public Config

    public var currentConfig: ModelConfig {
        config
    }

    // MARK: Configuration Resolution

    private nonisolated func resolveConfig(for path: String) -> ModelConfig {
        if let saved = AppConfig.savedConfig(for: path) {
            return saved
        }

        if let recommended = AppConfig.recommendedConfig(for: path) {
            return recommended
        }

        return ModelConfig.fromModel(path)
    }

    // MARK: Config Logging

    /// 启动配置收口为一行（2026-11-05 日志瘦身）：此前 source= 与 ctx= 是
    /// 两行、且 source 每次 resolve 都打一遍（含不加载模型的恢复路径）；
    /// 现在 1 行带齐 model/source/ctx/采样开关，逐次启动仍是独立证据。
    private func logResolvedConfig(_ config: ModelConfig, path: String) {
        let source = AppConfig.savedConfig(for: path) != nil
            ? "saved"
            : (AppConfig.recommendedConfig(for: path) != nil ? "recommended" : "default")
        Self.log(
            "[CFG] source=\(source) model=\(modelName(from: path))"
            + " ctx=\(config.ctxSize) gpu=\(config.gpuLayers)" +
            " temp=\(config.temperature) topP=\(config.topP) topK=\(config.topK) minP=\(config.minP)" +
            " rep=\(config.repeatPenalty) pres=\(config.presencePenalty) flash=\(config.flashAttention)" +
            " jinja=\(config.jinja) codex=\(config.codexMode) mtp=\(config.useMTP)" +
            " draftN=\(config.specDraftNMax) thinkOff=\(config.disableThinking)"
        )
    }

    // MARK: Node Configuration

    public var inferenceBaseURL: String {
        inferenceNode.baseURLString
    }

    public var inferenceAPIBaseURL: String {
        inferenceNode.apiBaseURLString
    }

    public var isLANEnabled: Bool {
        inferenceNode.isLANEnabled
    }

    public func configureInferenceNode(bindHost: String, advertisedHost: String? = nil, port: Int = AppConfig.apiPort, bonjourEnabled: Bool = true) {
        guard !isRunning else {
            Self.log("⚠️ 服务运行中不能修改推理节点地址，请先停止服务。", level: .warning)
            return
        }

        InferenceNodeConfiguration.configure(
            bindHost: bindHost,
            advertisedHost: advertisedHost,
            port: port,
            bonjourEnabled: bonjourEnabled
        )

        inferenceNode = InferenceNodeConfiguration.shared

        Self.log("🌐 推理节点配置: bind=\(inferenceNode.bindHost):\(inferenceNode.port), advertised=\(inferenceNode.advertisedHost):\(inferenceNode.port), LAN=\(inferenceNode.isLANEnabled)")
    }

    public func configureLocalNode(port: Int = AppConfig.apiPort) {
        configureInferenceNode(
            bindHost: InferenceNodeDefaults.defaultBindHost,
            advertisedHost: InferenceNodeDefaults.defaultBindHost,
            port: port,
            bonjourEnabled: false
        )
    }

    public func configureLANNode(advertisedHost: String = InferenceNodeDefaults.localAdvertisedHost, port: Int = AppConfig.apiPort, bonjourEnabled: Bool = true) {
        configureInferenceNode(
            bindHost: InferenceNodeDefaults.lanBindHost,
            advertisedHost: advertisedHost,
            port: port,
            bonjourEnabled: bonjourEnabled
        )
    }

    // MARK: Start

    public func start(path: String, loadingID: String? = nil) async {
        guard !isStarting, !isRestarting else {
            Self.log("⚠️ 服务正在启动或重启中，忽略重复启动请求", level: .warning)
            return
        }

        isStarting = true
        defer { isStarting = false }

        await internalStart(path: path, loadingID: loadingID)
    }

    /// 按 `/v1/models` 里的 id 装载本地模型——选择、卸载旧的、起新的，只有这
    /// 一条路径。仲裁因此不是调用方的自觉：engine 由快照决定（GGUF 只能给
    /// llama.cpp，量化 config 只能给 MLX），旧引擎先停干净再起新的，两个引擎
    /// 永不同时在。代价是一次冷 prefill（物理事实），`[ENGINE]` 记这笔账。
    ///
    /// 幂等：已经就是它在服务时直接返回，不白付一次冷 prefill。
    @discardableResult
    public func loadHubModel(id: String) async throws -> String {
        guard let plan = ModelHubCatalog.plan(for: id) else {
            throw ServiceError.backendNotAvailable(
                "\(id)：本机没发现这个可装载的模型"
                    + "（不在 Hugging Face 缓存里，也不在设置面板登记的模型目录里；"
                    + "或缺权重文件、无法判定该用哪个引擎）")
        }
        let kind: ModelKind = plan.engine == "llama" ? .gguf : .mlx
        if isRunning, hostMode == .model, !isStarting,
           modelPath == plan.path, ModelArbitration.current.loaded == id {
            return "loaded"
        }
        let from = hostMode == .model ? modelName(from: modelPath) : "none"
        Self.log(
            "[ENGINE] switch from=\(from) to=\(id) engine=\(plan.engine) "
                + "cold_prefill=required")
        backendSelection = kind == .gguf ? .llamaCpp : .mlx
        selectModel(plan.path)
        await start(path: plan.path, loadingID: id)
        // `start` refuses to run twice, so a second switch accepted while this
        // one is in flight comes back here with the *other* model serving (or
        // nothing serving). Reporting "loaded" then would be a lie; there is one
        // switch at a time, and the caller waits for `GET /v1/models`.
        guard isRunning, hostMode == .model, ModelArbitration.current.loaded == id else {
            throw ServiceError.backendNotAvailable(status)
        }
        return "loaded"
    }

    // MARK: - Model catalog (settings panel)

    /// 重读目录列表。目录本身只是发现范围，改了不会动正在服务的引擎。
    public func reloadLocalModelRoots() {
        modelRoots = AppConfig.localModelRoots
    }

    /// 把 `/v1/models` 的同一份列表搬到面板里。扫描在后台线程做：操作者选的
    /// 根可能是多层目录，不能拿它卡主线程。
    public func refreshModelChoices() async {
        reloadLocalModelRoots()
        let cloud = cloudAPIRoutes.modelEntries
        let choices = await Task.detached(priority: .utility) {
            (cloud + ModelHubCatalog.entries()).compactMap { entry -> ModelCatalogChoice? in
                guard let id = entry["id"] as? String else { return nil }
                // 给人看的列表里不放伪条目：`local` 是给 Agent 用的代称（它不指
                // 向某份权重），`mlx`/`llama`/`gguf` 是引擎名——它们是扫描
                // 出来的目录名，不是可装载的模型。留着只会让人以为选它有用。
                guard !Self.pseudoModelIDs.contains(id) else { return nil }
                return ModelCatalogChoice(
                    id: id,
                    engine: (entry["engine"] as? String) ?? "",
                    state: (entry["state"] as? String) ?? "")
            }
        }.value
        modelChoices = choices
        // 不替人挑：刷新列表不是"选模型"这个动作。硬点到第一条会让面板
        // 的 onChange 立刻去装一个谁都没点的权重。
        if !choices.contains(where: { $0.id == selectedModelChoiceID }) {
            selectedModelChoiceID = choices.first(where: \.isLoaded)?.id ?? ""
        }
    }

    /// 面板/菜单的可选项：去掉代称与引擎名这类伪条目。
    public var selectableModelChoices: [ModelCatalogChoice] {
        modelChoices.filter { !Self.pseudoModelIDs.contains($0.id) }
    }

    public func addLocalModelRoot(_ path: String) {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        var roots = AppConfig.localModelRoots
        guard !roots.contains(standardized) else { return }
        roots.append(standardized)
        AppConfig.localModelRoots = roots
        ModelHubCatalog.invalidate()
        Task { await refreshModelChoices() }
    }

    public func removeLocalModelRoot(_ path: String) {
        AppConfig.localModelRoots = AppConfig.localModelRoots.filter { $0 != path }
        ModelHubCatalog.invalidate()
        Task { await refreshModelChoices() }
    }

    public func rescanModelRoots() {
        ModelHubCatalog.invalidate()
        Task { await refreshModelChoices() }
    }

    /// 一级列表（菜单「启动 / 切换」）点哪个就挂哪个：云端的 id 只是把请求交给
    /// 已注册的转发路由，本地 id 则是一次引擎切换（旧引擎先卸载，再起新的）。
    /// 设置面板不走这里——那里选模型只为编辑参数，不装载。
    public func chooseModel(id: String) async {
        guard !id.isEmpty else { return }
        selectedModelChoiceID = id
        if ModelRouteID.isCloud(id) {
            backendSelection = .cloudAPI
            if !isRunning { await startCloudAPI() }
            await refreshModelChoices()
            return
        }
        do {
            try await loadHubModel(id: id)
        } catch {
            status = "❌ \(error)"
        }
        await refreshModelChoices()
    }

    /// 设置面板编辑某个本地模型的参数草稿：读它自己的已存配置，读不到就按
    /// 权重目录的推荐值。纯读，不装载。
    public func editableModelConfig(forModelID id: String) -> ModelConfig? {
        guard let plan = ModelHubCatalog.plan(for: id) else { return nil }
        return resolveConfig(for: plan.path)
    }

    /// 设置面板存参数：只写这个模型的配置，不启动、不碰正在服务的引擎。
    /// 下一次从一级列表点它时，`resolveConfig` 会把这份配置带上。
    public func saveModelConfig(_ config: ModelConfig, forModelID id: String) {
        guard let plan = ModelHubCatalog.plan(for: id) else { return }
        AppConfig.save(config, for: plan.path)
        Self.log("💾 已保存模型配置: \(modelName(from: plan.path))（未装载）")
    }

    public func startSelected() async {
        switch backendSelection {
        case .mlx:
            await startLocal(expectedKind: .mlx)
        case .llamaCpp:
            await startLocal(expectedKind: .gguf)
        case .cloudAPI:
            await startCloudAPI()
        }
    }

    private func startCloudAPI() async {
        guard !isStarting, !isRestarting else { return }
        refreshCloudAPIProvider()
        if isRunning {
            if hostMode == .model {
                status = "● 运行中 (本地模型 + Cloud API)"
                return
            }
            status = "● 运行中 (信息空间 + Cloud API)"
            RuntimeStateReporter.shared.setContext(
                backend: "Cloud API",
                model: cloudAPIRoutes.defaultModelID ?? "cloud-api",
                enginePort: nil)
            return
        }

        isStarting = true
        defer { isStarting = false }
        await internalStartCloudAPI()
    }

    private func internalStartCloudAPI() async {
        refreshCloudAPIProvider()
        // Cloud API is a request route on the shared product HTTPServer, not
        // a competing listener. The IS host keeps it available with no local weights.
        await internalStartInformationSpaceService()
        if isRunning {
            RuntimeStateReporter.shared.setContext(
                backend: "Cloud API",
                model: cloudAPIRoutes.defaultModelID ?? "cloud-api",
                enginePort: nil)
        }
    }

    public func startMLX() async { await start(.mlx) }

    public func startLLaMACpp() async { await start(.llamaCpp) }

    /// 启动不依赖模型的 ES/IS 服务宿主：HTTP listener、`/mcp` 与 IS 读路由
    /// 都由它自己持有，不需要先加载 MLX / llama.cpp。
    public func startInformationSpaceService() async {
        guard !isStarting, !isRestarting else {
            Self.log("⚠️ 服务正在启动或重启中，忽略重复启动请求", level: .warning)
            return
        }

        isStarting = true
        defer { isStarting = false }
        await internalStartInformationSpaceService()
    }

    private func startLocal(expectedKind: ModelKind) async {
        let path = expectedKind == .gguf ? llamaModelPath : mlxModelPath
        backendSelection = expectedKind == .gguf ? .llamaCpp : .mlx

        guard !path.isEmpty else {
            status = "❌ 请先选择 \(expectedKind.displayName) 模型"
            return
        }

        modelPath = path
        await start(path: path)
    }

    public func restartSelected() async {
        guard isRunning, !isRestarting, !isStarting else { return }

        isRestarting = true
        defer { isRestarting = false }

        let restartingInformationSpace = hostMode == .informationSpace
        await stop()
        if restartingInformationSpace {
            await internalStartInformationSpaceService()
        } else if backendSelection == .cloudAPI {
            await internalStartCloudAPI()
        } else {
            await startSelected()
        }
    }

    /// 常驻网关的监听器只起一次：之后换模型只换它背后的后端。
    /// 已经起来就原样返回，绝不为了"重启服务"把它 cancel 掉。
    private func ensureHostListening() async -> InformationSpaceRuntime? {
        let wantedPort = inferenceNode.port
        if let hostRuntime, hostRuntime.listeningPort == wantedPort { return hostRuntime }
        if let hostRuntime {
            await hostRuntime.stop()
            self.hostRuntime = nil
        }
        let node = inferenceNode
        let runtime = InformationSpaceRuntime(cloudAPIRoutes: cloudAPIRoutes)
        do {
            try await runtime.start(port: node.port)
            hostRuntime = runtime
            Self.log("[READY] \(node.apiBaseURLString) host=informationSpace")
            return runtime
        } catch {
            Self.log("❌ 信息空间服务启动失败: \(error.localizedDescription)", level: .error)
            await runtime.stop()
            return nil
        }
    }

    private func internalStartInformationSpaceService() async {
        // 回到宿主后端 = 卸载本地引擎；监听器本身不动。
        await stopLocalEngine()
        guard let host = await ensureHostListening() else {
            status = "❌ 信息空间服务启动失败"
            isRunning = false
            hostMode = .idle
            return
        }
        // No local engine behind the gateway: the listener itself stays up.
        host.installLocalBackend(nil)
        runtimeState.withLock { $0 = nil }
        backendKind = nil
        isRunning = true
        hostMode = .informationSpace
        status = cloudAPIRoutes.modelEntries.isEmpty
            ? "● 运行中 (信息空间服务)"
            : "● 运行中 (信息空间 + Cloud API)"
        startHealthCheck()
        await refreshModelChoices()
        // 增量归属失败的持久化重试（#187）：跨重启恢复，不靠人点补录。
        TurnDigestScheduler.replayPendingRoomAssignmentsAtLaunch()
        // 摘要待办只在内存里：进程退出就没了，按库里的缺口重建（R11）。
        TurnDigestScheduler.replayPendingDigestsAtLaunch()
        // 轮账与时间不吃模型：每次打开都该是齐的，不该等人点「开始」。
        TurnDigestScheduler.backfillSourceTimesAtLaunch()
    }

    /// `loadingID` is the `/v1/models` id a switch was accepted for. It is the
    /// only thing that lets the discovery list say "loading" instead of
    /// "on_disk" while the engines hand over — see `ModelArbitration`.
    private func internalStart(path: String, loadingID: String? = nil) async {
        // 只卸载旧引擎：常驻监听器不跟着动，在飞的云端流不受影响。
        await stopLocalEngine()
        ModelArbitration.stopServing()

        guard !path.isEmpty else {
            ModelArbitration.fail()
            await fallBackToInformationSpaceHost(after: "路径为空")
            return
        }

        guard FileManager.default.fileExists(atPath: path) else {
            ModelArbitration.fail()
            await fallBackToInformationSpaceHost(after: "模型文件不存在：\(path)")
            return
        }

        modelPath = path

        let resolvedConfig = resolveConfig(for: path)
        applyConfig(resolvedConfig)
        logResolvedConfig(resolvedConfig, path: path)

        let info = ModelDetector.detect(path: path)
        backendKind = info.kind

        // The switch was accepted for this id: from here on the list says
        // `loading` until the runtime is serving or the attempt is abandoned.
        if let loadingID {
            ModelArbitration.begin(
                loading: loadingID, engine: info.kind == .gguf ? "llama" : "mlx")
        }

        // 引擎由权重决定：MLX 目录 → mlx，`.gguf` → llama.cpp。持久化下来的
        // 「引擎选择」不挡在中间——选错引擎只该被自动纠正，不该变成一次拒绝。
        let expectedKind: ModelKind = info.kind
        backendSelection = info.kind == .gguf ? .llamaCpp : .mlx

        let node = inferenceNode

        Self.log("[NODE] backend=\(info.backendName) bind=\(node.bindHost):\(node.port) advertised=\(node.advertisedHost):\(node.port) lan=\(node.isLANEnabled)")

        let runtime: Runtime

        switch info.kind {
        case .mlx:
            runtime = NativeMLX(
                info: info, config: currentConfig, cloudAPIRoutes: cloudAPIRoutes,
                servesHTTP: false)

        case .gguf:
            let backendConfig = BackendConfig.llama

            guard FileManager.default.fileExists(atPath: backendConfig.executable) else {
                let errorMessage = "❌ 未找到 llama-server 可执行文件"
                Self.log(errorMessage, level: .error)
                await fallBackToInformationSpaceHost(after: "未找到 llama-server 可执行文件")
                return
            }

            runtime = ManagedGGUFRuntime(
                config: resolvedConfig, backendConfig: backendConfig,
                cloudAPIRoutes: cloudAPIRoutes, servesHTTP: false)
        }

        runtimeState.withLock {
            $0 = runtime
        }

        do {
            try await runtime.start(info, port: node.port)

            // 网关：监听器若还没起就先起它，然后把这份引擎的后端装上去。
            // 从这里往后 8000 上的 listener 与已有连接都没有被动过。
            guard let gateway = await ensureHostListening() else {
                throw ServiceError.backendNotAvailable("信息空间网关没有起来")
            }
            gateway.installLocalBackend(runtime.gatewayBackend)

            let statusLabel = info.backendName
            isRunning = true
            hostMode = .model
            status = "● 运行中 (\(statusLabel))"
            // 增量归属失败的持久化重试（#187）：跨重启恢复，不靠人点补录。
            TurnDigestScheduler.replayPendingRoomAssignmentsAtLaunch()
            // 摘要待办只在内存里：进程退出就没了，按库里的缺口重建（R11）。
            TurnDigestScheduler.replayPendingDigestsAtLaunch()
            // 轮账与时间不吃模型：每次打开都该是齐的，不该等人点「开始」。
            TurnDigestScheduler.backfillSourceTimesAtLaunch()

            // 结构化状态快照的后端身份（2026-11-06）：外部工具从
            // state/runtime.json 读引擎内部端口，不从 trace 文本反推。
            RuntimeStateReporter.shared.setContext(
                backend: info.backendName,
                model: modelName(from: info.path),
                enginePort: (runtime as? ManagedGGUFRuntime)?.enginePort)
            Self.log("[READY] \(node.apiBaseURLString)")
            let servingEngine = info.kind == .gguf ? "llama" : "mlx"
            let servingID = loadingID ?? ModelHubCatalog.id(forPath: path)
                ?? modelName(from: info.path)
            ModelArbitration.settle(loaded: servingID, engine: servingEngine)
            // 下次打开按它恢复：内存里的权重留不到下一次启动，但「上次用的是
            // 哪个」要留住，否则客户端第一轮就撞上「尚未加载」。
            AppConfig.lastLocalModelID = servingID
            // 换模型 / 换引擎 = 一次冷 prefill。这是物理事实（权重换了、前缀
            // 池清了），不是缺陷，也不进 digest 折叠的账：记在这里，好让
            // 「这一轮的冷」与「摘要没折」永远是两件事。
            Self.log(
                "[ENGINE] ready engine=\(servingEngine) model=\(modelName(from: info.path)) "
                    + "exclusive=1 cold_prefill=paid")
            await refreshModelChoices()

            if info.kind == .gguf {
                let environment = ProcessInfo.processInfo.environment
                let configuredSlots = Int(environment["SIMIGO_LLAMA_PARALLEL"] ?? "1") ?? 1
                let slots = max(1, min(4, configuredSlots))
                let ngl = environment["SIMIGO_LLAMA_NGL"] ?? "\(resolvedConfig.gpuLayers)"
                let flashAttn = environment["SIMIGO_LLAMA_FLASH_ATTN"] ?? "on"
                let specNMax = environment["SIMIGO_LLAMA_SPEC_NMAX"] ?? "\(max(1, resolvedConfig.specDraftNMax))"
                Self.log("🧩 llama.cpp 性能配置: parallel=\(slots) | ngl=\(ngl) | specNMax=\(specNMax) | flash-attn=\(flashAttn)")
            }

            startHealthCheck()
        } catch {
            Self.log("❌ 启动失败: \(error.localizedDescription)", level: .error)
            status = "❌ \(error.localizedDescription)"
            isRunning = false
            await runtime.stop()

            runtimeState.withLock {
                $0 = nil
            }

            // 模型没起来不等于产品不该服务：`/mcp` 与 IS 读写接口由信息空间宿主
            // 自己持有，不依赖模型加载成功。实测 2026-11-10：llama.cpp 启动失败
            // （exit 6 → 服务启动超时）之后，端口 8000 上再无监听者，MCP 整个消失，
            // 直到 App 重启才回来——因为 internalStart 一开始就 stop() 掉了宿主，
            // 失败路径却没有把它放回去。
            await fallBackToInformationSpaceHost(after: error.localizedDescription)
        }
    }

    /// 把同一端口交还无模型的信息空间宿主。与 `stopModelService()` 是同一条契约：
    /// 模型缺席（用户停下、或启动失败）时，MCP 与 IS 读写接口都要继续可用。
    /// 状态里保留失败原因，免得"运行中"掩盖"模型没起来"。
    private func fallBackToInformationSpaceHost(after reason: String) async {
        // Nothing is serving after this point, and the discovery list must not
        // keep claiming one is.
        ModelArbitration.fail()
        Self.log("↩️ 模型未启动，回落到信息空间服务：\(reason)", level: .warning)
        await internalStartInformationSpaceService()
        if hostMode == .informationSpace {
            status = "● 运行中 (信息空间服务) — 模型启动失败：\(reason)"
        } else {
            status = "❌ \(reason)"
        }
    }

    private func applyConfig(_ config: ModelConfig) {
        self.config = config
    }

    // MARK: Model Config Persistence

    public func saveCurrentConfigAsModelDefault() {
        guard !modelPath.isEmpty else {
            Self.log("⚠️ 当前没有模型，无法保存模型配置", level: .warning)
            return
        }

        AppConfig.save(currentConfig, for: modelPath)
        Self.log("💾 已保存模型配置: \(modelName(from: modelPath))")
    }

    public func clearModelConfig() {
        guard !modelPath.isEmpty else { return }

        AppConfig.remove(for: modelPath)

        let restored = resolveConfig(for: modelPath)
        applyConfig(restored)

        Self.log("🧹 已清除用户模型配置，恢复默认配置: \(modelName(from: modelPath))")
    }

    // MARK: Stop

    /// 停止当前监听者（模型或信息空间宿主）。不自动回落：接管、重启、
    /// 网络模式切换和退出都走这里；只有用户明确停止模型时才回落到宿主。
    public func stop() async {
        stopHealthCheck()

        // 归零前先记住是否真有运行实体：停两次（stopModelService 后再调
        // stop）此前会打两遍「服务已停止」，第二遍是空操作噪音。
        let wasRunning = isRunning || runtimeState.withLock { $0 != nil }
        await stopLocalEngine()
        if backendKind == .gguf {
            let node = inferenceNode
            _ = await cleanupOwnedProcessesOnPort(
                node.configuredPort,
                executable: BackendConfig.llama.executable
            )
        }

        malloc_zone_pressure_relief(nil, 0)
        RuntimeTraceLogger.shared.flush()

        // 显式停止 = 连网关一起停（用户按停止 / 退出 / 换端口）。
        // 换本地模型走的是 `internalStart`，那条路只卸载引擎、不动监听器。
        if let host = hostRuntime {
            hostRuntime = nil
            await host.stop()
        }
        isRunning = false
        hostMode = .idle
        backendKind = nil
        status = "已停止"
        // No engine is serving this listener any more; the list must say so.
        // A switch that is still in flight re-states `loading` right after this
        // call (internalStart begins it only once the old runtime is gone).
        ModelArbitration.forget()
        RuntimeStateReporter.shared.clearContext()

        if wasRunning {
            Self.log("✅ 服务已停止，显存/内存已清空", level: .info)
        }
    }

    /// 只卸载本地引擎。监听器与已接受的连接属于常驻网关，一律不动——
    /// 换模型 / 卸模型都不能切断一条在飞的云端流。
    private func stopLocalEngine() async {
        // 先把网关换回宿主后端，再停引擎：引擎的 HTTPServer 外壳与网关共用
        // 同一个 admission scheduler，先停外壳会把它一起关掉。
        hostRuntime?.installLocalBackend(nil)
        let runtime = runtimeState.withLock { state -> Runtime? in
            let runtime = state
            state = nil
            return runtime
        }
        if let runtime {
            await runtime.stop()
        }
    }

    /// 用户停止模型：卸载模型后把同一端口交还无模型的信息空间宿主，
    /// MCP 与 IS 读写接口不随模型卸载而消失。
    public func stopModelService() async {
        guard hostMode == .model else { return }
        await stop()
        // 人明确停掉本地模型：下次打开就别自作主张把它装回来。
        AppConfig.lastLocalModelID = nil
        await startInformationSpaceService()
    }

    // MARK: Execution State 投影

    /// 刷新引擎执行状态只读投影（Execution State 窗口消费）。native
    /// 运行时才有会话图；外部进程 / 信息空间宿主置 nil——不伪造状态。
    /// 同步锁内快照，无 IO。
    public func refreshExecutionState() {
        let runtime = runtimeState.withLock { $0 }
        guard let native = runtime as? NativeMLX else {
            if executionState != nil { executionState = nil }
            return
        }
        executionState = native.executionStateSnapshot()
    }

    // MARK: Restart

    public func restart(path: String) async {
        guard !path.isEmpty else { return }
        guard isRunning, !isRestarting, !isStarting else { return }

        isRestarting = true
        defer { isRestarting = false }

        await stop()
        await internalStart(path: path)
    }

    public func forceRestart() async {
        guard hasStartTarget || isInformationSpaceHostRunning else {
            Self.log("⚠️ 没有可启动的 backend，跳过重启", level: .warning)
            return
        }

        guard !isStarting, !isRestarting else { return }

        if isRunning {
            await restartSelected()
        } else {
            await startSelected()
        }
    }

    // MARK: Slot State

    /// Slot activity is read from the current runtime's own engine port, not
    /// from the product listener. Non-GGUF runtimes answer `unknown`.
    private func slotActivity(for runtime: Runtime?) async -> SlotActivity {
        await SlotActivityResolver.activity(for: runtime)
    }

    private func waitForIdle(timeout: TimeInterval = 10) async -> Bool {
        let start = Date()

        while Date().timeIntervalSince(start) < timeout {
            if Task.isCancelled {
                return false
            }

            let runtime = runtimeState.withLock { $0 }
            let activity = await slotActivity(for: runtime)
            // Cancellation can race with a successful URLSession response too;
            // an idle sample from a cancelled wait must not be reported as ready.
            if Task.isCancelled { return false }
            if activity == .idle {
                return true
            }

            do {
                try await Task.sleep(nanoseconds: 500_000_000)
            } catch {
                return false
            }
        }

        return false
    }

    // MARK: Health Check

    #if SIMIGO_HEALTH_CHECK_FAILURE_INJECTION
    /// Validation-build-only, one-shot health failure. The environment is read
    /// inside this compile condition, so a normal Release build has neither the
    /// state nor the symbol.
    ///
    /// This injects a *result*, it does not make the engine's `/health`
    /// endpoint answer 503. The real endpoint is not contacted on the cycle
    /// that consumes this flag.
    private static let injectedHealthFailureState = Mutex(false)

    nonisolated static func consumeInjectedHealthFailureIfRequested() -> Bool {
        guard
            ProcessInfo.processInfo.environment["SIMIGO_HEALTH_CHECK_FAIL_NEXT"]
                == "fail-next-health-check"
        else { return false }
        return injectedHealthFailureState.withLock { consumed in
            guard !consumed else { return false }
            consumed = true
            return true
        }
    }
    #endif

    private func startHealthCheck() {
        let generation = UUID()
        healthTaskGeneration = generation
        healthTask?.cancel()

        healthTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled else { return }

            while !Task.isCancelled {
                guard let self else { break }
                guard self.healthTaskGeneration == generation, self.isRunning else { break }

                let currentRuntime = self.runtimeState.withLock { $0 }
                #if SIMIGO_HEALTH_CHECK_FAILURE_INJECTION
                var injectedHealthFailure = false
                #else
                let injectedHealthFailure = false
                #endif

                if let runtime = currentRuntime {
                    if runtime.isGenerating {
                        try? await Task.sleep(nanoseconds: 30_000_000_000)
                        guard !Task.isCancelled,
                              self.healthTaskGeneration == generation,
                              self.runtimeState.withLock({ $0 === runtime })
                        else { return }
                        continue
                    }

                    #if SIMIGO_HEALTH_CHECK_FAILURE_INJECTION
                    if self.backendKind == .gguf {
                        injectedHealthFailure =
                            Self.consumeInjectedHealthFailureIfRequested()
                    }
                    if injectedHealthFailure {
                        Self.log(
                            "🧪 [VALIDATION] 一次性注入健康检查失败结果；"
                                + "本轮未请求引擎 /health。",
                            level: .warning)
                    }
                    #endif

                    // NativeMLX: suspend is best-effort, but cancellation or
                    // replacement during the await ends this loop immediately.
                    if self.backendKind == .mlx,
                       let nativeMLX = runtime as? NativeMLX {
                        let _ = await nativeMLX.suspendIfIdle()
                        guard !Task.isCancelled,
                              self.healthTaskGeneration == generation,
                              self.runtimeState.withLock({ $0 === runtime })
                        else { return }
                    }

                    // GGUF: a confirmed busy slot skips this health probe.
                    // Unknown is not treated as idle; injected failures still
                    // exercise the post-failure busy-slot protection below.
                    if !injectedHealthFailure,
                       !runtime.isInProcess,
                       self.backendKind == .gguf {
                        let activity = await self.slotActivity(for: runtime)
                        guard !Task.isCancelled,
                              self.healthTaskGeneration == generation,
                              self.runtimeState.withLock({ $0 === runtime })
                        else { return }

                        if GGUFHealthCheckPolicy.shouldSkipPreflight(
                            isGGUF: true, isInProcess: false,
                            injectedFailure: false, slotActivity: activity) {
                            Self.log(
                                "⏸ llama.cpp 当前存在活动 slot，跳过健康检查。",
                                level: .debug)
                            try? await Task.sleep(nanoseconds: 30_000_000_000)
                            guard !Task.isCancelled,
                                  self.healthTaskGeneration == generation,
                                  self.runtimeState.withLock({ $0 === runtime })
                            else { return }
                            continue
                        }
                    }
                }

                let healthy = injectedHealthFailure
                    ? false
                    : (await currentRuntime?.checkHealth() ?? false)

                // Do not act on an obsolete health result. A cancelled loop or
                // a runtime replaced while checkHealth was suspended has no
                // authority to restart anything.
                guard !Task.isCancelled,
                      self.healthTaskGeneration == generation,
                      self.runtimeState.withLock({ $0 === currentRuntime })
                else { return }

                if !healthy {
                    var activity = SlotActivity.unknown
                    if self.backendKind == .gguf {
                        activity = await self.slotActivity(for: currentRuntime)
                        guard !Task.isCancelled,
                              self.healthTaskGeneration == generation,
                              self.runtimeState.withLock({ $0 === currentRuntime })
                        else { return }
                    }

                    guard GGUFHealthCheckPolicy.shouldRestartAfterFailure(
                        isCancelled: Task.isCancelled,
                        runtimeIsCurrent: self.runtimeState.withLock({ $0 === currentRuntime }),
                        isGGUF: self.backendKind == .gguf,
                        slotActivity: activity)
                    else {
                        Self.log(
                            "⏸ Health 检查失败但 llama.cpp 仍有活动 slot，暂不重启。",
                            level: .warning)
                        try? await Task.sleep(nanoseconds: 30_000_000_000)
                        guard !Task.isCancelled,
                              self.healthTaskGeneration == generation,
                              self.runtimeState.withLock({ $0 === currentRuntime })
                        else { return }
                        continue
                    }

                    Self.log("⚠ 模型服务无响应，触发解耦重启...", level: .warning)

                    Task { @MainActor [weak self] in
                        guard let self,
                              self.healthTaskGeneration == generation,
                              self.runtimeState.withLock({ $0 === currentRuntime })
                        else { return }
                        await self.forceRestart()
                    }
                    return
                }

                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled,
                      self.healthTaskGeneration == generation,
                      self.runtimeState.withLock({ $0 === currentRuntime })
                else { return }
            }
        }
    }

    // MARK: - Health Check Tuning

    // 空闲挂起超时自适应（NativeMLX.adaptiveIdleTimeout），两个窗口分开（2026-11-09）：
    // 无热 KV → 120 s（驻留只值一次 5 s 重载）；有热 KV → 240–360 s（卸载即丢会话，
    // 下次整段冷 prefill 58–98 s，KV 存续归上游，故不缩短）。估算按上下文档实测吞吐。
    // 健康检查循环周期 30s，实际挂起延迟收敛到 idleTimeout～idleTimeout+30s。

    private func stopHealthCheck() {
        healthTaskGeneration = UUID()
        healthTask?.cancel()
        healthTask = nil
    }
}
