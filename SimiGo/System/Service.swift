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
    /// answered". Semantics of `executable` are unchanged.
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

    /// ModelInfo + ModelConfig + Port → compiled once into launchArgs.
    /// ProcessRuntime does not regenerate arguments.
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
            // The upper limit is 4; the default remains 1.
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
    /// Resident gateway backend view: local engine loaded with `servesHTTP: false`.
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

    /// Resident gateway's backend view: provided when a local engine loads with
    /// `servesHTTP: false`; gateway holds the sole listener. No external/cloud copy.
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

        // Engine identity ledger for this launch: binary, fallback tier resolved it,
        // self-reported version, entry and sibling dylib digests, launch args digest.
        // Record only, never judge: no startup gating, no validation of self-reports.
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

/// Local projection of a `/v1/models` entry. Settings picker and Agent share one
/// list: id is the only load entry; engine/state are display-only.
public struct ModelCatalogChoice: Identifiable, Hashable, Sendable {
    public let id: String
    public let engine: String
    public let state: String
    public var isCloud: Bool { ModelRouteID.isCloud(id) }
    public var isLoaded: Bool { state == "loaded" }
}

public extension Service {
    /// Menus and panels list only real choices: detected cloud routes + local weights.
    /// Aliases `local` and engine names (mlx / llama / gguf…) are route labels, not
    /// models; listing them gives a click that does nothing.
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
    /// Read-only engine projection for Execution State (nil = no in-process state).
    @Published public private(set) var executionState: EngineExecutionStateSnapshot?

    /// Directories to search for models (newline-separated absolute paths). Separate
    /// from model choice: changing this only rescans discovery, not the serving engine.
    @Published public private(set) var modelRoots: [String] = []
    /// Local projection of `/v1/models`: cloud entries use the model name as id, local
    /// entries use `org/name`, split by `/` (`ModelRouteID`).
    @Published public private(set) var modelChoices: [ModelCatalogChoice] = []
    @Published public var selectedModelChoiceID = ""
    /// Declared cloud upstreams (the panel column). Each is a `/v1/models` route
    /// with the model name as id; this is only an observable copy of the declarations.
    @Published public private(set) var cloudAPIProfiles: [CloudAPIProfile] = []
    /// Models selectable per declaration: the probed list; if probing fails, the manual
    /// fallback. Panel shows "detected N" from it; Agent trusts only route-table ids.
    @Published public private(set) var cloudAPIDiscoveredModels: [String: [String]] = [:]

    private let runtimeState = Mutex<Runtime?>(nil)
    /// Resident gateway: sole listener (/mcp, IS routes, cloud proxy, local engine).
    /// Local model switch swaps only backend; listener and connection table persist.
    private var hostRuntime: InformationSpaceRuntime?
    private let cloudAPIRoutes = CloudAPIRouteRegistry()
    private var healthTask: Task<Void, Never>?
    /// Invalidates delayed restart work as soon as a health loop is cancelled or replaced.
    private var healthTaskGeneration = UUID()
    private var backendKind: ModelKind?
    private var isStarting = false
    private var isRestarting = false
    /// Increments per refresh. Probing is network I/O; config may change before return—
    /// stale results must be dropped, or a deleted panel entry reappears seconds later.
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
    /// Each declaration in the list is a route with the model name as id; a missing Key
    /// skips and logs it; others go live—one unreadable Key must not empty all routes.
    public func refreshCloudAPIProvider() {
        cloudRouteGeneration += 1
        let generation = cloudRouteGeneration
        let profiles = AppConfig.cloudAPIProfiles
        guard !profiles.isEmpty else {
            publishCloudRoutes([])
            return
        }
        // Reading the Keychain can raise a system authorization dialog; on the
        // synchronous Service.init() path it stalls applicationDidFinishLaunching
        // until someone clicks Allow, so the HTTP server, database, and menu bar
        // never start and the log says nothing. Route assembly is lazy (HTTPServer
        // reads the registry live), so one runloop later gives the same result.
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

                // SimiGo asks the provider for its model list with its own key. The key
                // never leaves the Keychain; the Agent only knows ids from `/v1/models`.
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

    /// Single write entry point for the route table: install routes, record them, then
    /// refresh the `/v1/models` projection so the panel picker never lags the routes.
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

    /// Called after the declaration table changes: copy and routes update together.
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
            // and a click that cold-loads an 18 GB MLX model performs a different
            // action than the one the operator asked for.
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
        // debug folds into verbose: per-frame polling hints are not logged by default,
        // and `SIMIGO_TRACE_VERBOSE=1` turns them back on.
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

    /// Startup configuration is one line: model/source/ctx/sampling switches together,
    /// with `source=` printed once per resolve — including the recovery path that loads
    /// no model — so every launch stays a single self-contained piece of evidence.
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

    /// Loads a local model by its id in `/v1/models` — select, unload the old, start
    /// the new; this is the only path. Arbitration is not left to callers: the engine
    /// follows the snapshot (GGUF only to llama.cpp, a quantized config only to MLX),
    /// the old engine stops fully before the new one starts, and the two are never
    /// live at once. Cost: one cold prefill (physical fact), booked by `[ENGINE]`.
    ///
    /// Idempotent: returns at once when it already serves, sparing a cold prefill.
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

    /// Re-reads the listing; directories bound discovery only, never the live engine.
    public func reloadLocalModelRoots() {
        modelRoots = AppConfig.localModelRoots
    }

    /// Mirrors the `/v1/models` list into the panel. The scan runs on a background
    /// thread: the chosen root may be deeply nested and must not block the main thread.
    public func refreshModelChoices() async {
        reloadLocalModelRoots()
        let cloud = cloudAPIRoutes.modelEntries
        let choices = await Task.detached(priority: .utility) {
            (cloud + ModelHubCatalog.entries()).compactMap { entry -> ModelCatalogChoice? in
                guard let id = entry["id"] as? String else { return nil }
                // No pseudo-entries in the human-facing list: `local` is the Agent's
                // alias (it points at no weights), and `mlx`/`llama`/`gguf` are engine
                // names — directory names found by the scan, not loadable models.
                // Listing them only suggests that selecting one would do something.
                guard !Self.pseudoModelIDs.contains(id) else { return nil }
                return ModelCatalogChoice(
                    id: id,
                    engine: (entry["engine"] as? String) ?? "",
                    state: (entry["state"] as? String) ?? "")
            }
        }.value
        modelChoices = choices
        // No picking on the operator's behalf: refreshing is not "choosing a model",
        // and snapping to the first entry would make the panel's onChange load it.
        if !choices.contains(where: { $0.id == selectedModelChoiceID }) {
            selectedModelChoiceID = choices.first(where: \.isLoaded)?.id ?? ""
        }
    }

    /// Panel/menu choices: pseudo-entries (aliases, engine names) are dropped.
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

    /// Top-level list (menu "Start / Switch") mounts whatever is clicked: a cloud id
    /// only forwards to a registered route, a local id switches engines (old unloaded
    /// first). Settings never comes here — selecting there only edits, never loads.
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

    /// Edits a parameter draft for one local model in the settings panel: reads its
    /// stored config, else weight-directory recommendations. Read-only, no load.
    public func editableModelConfig(forModelID id: String) -> ModelConfig? {
        guard let plan = ModelHubCatalog.plan(for: id) else { return nil }
        return resolveConfig(for: plan.path)
    }

    /// Settings stores parameters: writes only this model's config, no engine start.
    /// The next top-level selection of this model passes its config to `resolveConfig`.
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

    /// Starts the model-independent ES/IS host: it owns the HTTP listener, `/mcp`,
    /// and IS read routes, so MLX / llama.cpp need not load first.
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

    /// The resident gateway listener starts once: model changes swap only its backend.
    /// If already running, return it as-is; never cancel it to "restart the service".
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
        // Returning to the host backend unloads the local engine; the listener stays put.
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
        // Failed incremental attribution retries persist across restarts.
        TurnDigestScheduler.replayPendingRoomAssignmentsAtLaunch()
        // Summary backlog is memory-only: lost on exit, rebuilt from gaps in the store.
        TurnDigestScheduler.replayPendingDigestsAtLaunch()
        // Turn accounting and timing need no model: complete on open, no user Start.
        TurnDigestScheduler.backfillSourceTimesAtLaunch()
    }

    /// `loadingID` is the `/v1/models` id a switch was accepted for. It is the
    /// only thing that lets the discovery list say "loading" instead of
    /// "on_disk" while the engines hand over — see `ModelArbitration`.
    private func internalStart(path: String, loadingID: String? = nil) async {
        // Unload only the replaced engine; listener and in-flight cloud streams stay put.
        await stopLocalEngine()
        ModelArbitration.stopServing()
        // An engine that outlived its app is invisible to arbitration: the table
        // says nothing is loaded while the weights still hold memory. Clear those
        // before loading, or the new engine coexists with the orphan.
        await EngineOrphanSweep.sweep(executables: [BackendConfig.llama.executable])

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

        // The engine follows the weights: MLX directory → mlx, `.gguf` → llama.cpp.
        // A persisted engine choice must not block this; a wrong choice is auto-corrected.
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
            // Listener first: it belongs to the information space, not to the model.
            // A cold load that hangs or dies must not take 8000 off the air — cloud
            // forwarding, IS read/write and /mcp stay reachable while the engine is
            // still loading (and after it fails).
            guard let gateway = await ensureHostListening() else {
                throw ServiceError.backendNotAvailable("信息空间网关没有起来")
            }
            try await runtime.start(info, port: node.port)
            // The engine serves: install its backend. The listener and its existing
            // connections are untouched by the swap.
            gateway.installLocalBackend(runtime.gatewayBackend)

            let statusLabel = info.backendName
            isRunning = true
            hostMode = .model
            status = "● 运行中 (\(statusLabel))"
            // Failed incremental attribution retries persist across restarts.
            TurnDigestScheduler.replayPendingRoomAssignmentsAtLaunch()
            // Summary backlog is memory-only: lost on exit, rebuilt from store gaps.
            TurnDigestScheduler.replayPendingDigestsAtLaunch()
            // Turn accounting and timing need no model: complete on open, no Start.
            TurnDigestScheduler.backfillSourceTimesAtLaunch()

            // State snapshot backend identity: external tools read the engine's
            // internal port from state/runtime.json, not inferred from trace text.
            RuntimeStateReporter.shared.setContext(
                backend: info.backendName,
                model: modelName(from: info.path),
                enginePort: (runtime as? ManagedGGUFRuntime)?.enginePort)
            Self.log("[READY] \(node.apiBaseURLString)")
            let servingEngine = info.kind == .gguf ? "llama" : "mlx"
            let servingID = loadingID ?? ModelHubCatalog.id(forPath: path)
                ?? modelName(from: info.path)
            ModelArbitration.settle(loaded: servingID, engine: servingEngine)
            // Next open restores from this: in-memory weights cannot survive a launch,
            // the selected engine must persist, else round one is "not loaded".
            AppConfig.lastLocalModelID = servingID
            // Switching model or engine costs one cold prefill: weights change, prefix
            // pool clears. Physics, not a defect; outside the digest folding account:
            // "cold this round" and "digest did not fold" stay separate facts.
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

            // Model load failure must not take the service down: the IS read/write
            // endpoints and `/mcp` belong to the information space host, independent of
            // model load success. Every failure path of `internalStart` must restore
            // that host to the port; stopping the host up front and never restoring it
            // leaves port 8000 with no listener and MCP gone.
            await fallBackToInformationSpaceHost(after: error.localizedDescription)
        }
    }

    /// Hand the same port back to the model-less information space host, per the
    /// `stopModelService()` contract: model absence (user stop, start failure) must
    /// not take MCP or IS read/write down; status keeps the failure reason visible.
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

    /// Stop the current listener (model or host) without automatic fallback: takeover,
    /// restart, network switch and quit use it; only an explicit model stop falls back.
    public func stop() async {
        stopHealthCheck()

        // Record whether a live entity exists before zeroing it: a second stop (after
        // `stopModelService`) must not log "service stopped" again — no-op noise.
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

        // Explicit stop stops the gateway too (user presses stop, quits, changes port).
        // Switching local models uses `internalStart`: unload engine, keep the listener.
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

    /// Unload the local engine only. Listener and accepted connections belong to the
    /// gateway: model switch or unload must never cut an in-flight cloud stream.
    private func stopLocalEngine() async {
        // Point the gateway back at the host backend first: the engine's HTTPServer shell
        // shares the gateway's admission scheduler, so stopping it first closes both.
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

    /// User stops the model: unload it, then hand the same port back to the model-less
    /// information space host so MCP and IS read/write do not disappear with the model.
    public func stopModelService() async {
        guard hostMode == .model else { return }
        await stop()
        // User explicitly stopped the local model: do not auto-install it on next launch.
        AppConfig.lastLocalModelID = nil
        await startInformationSpaceService()
    }

    // MARK: Execution State projection

    /// Refresh the read-only engine execution-state projection (consumed by the
    /// Execution State window). Only the native runtime has a session graph; external
    /// processes and the host get nil — no fabricated state; lock-held snapshot, no IO.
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

    // Adaptive idle-suspend timeout (NativeMLX.adaptiveIdleTimeout): no hot KV →
    // 120 s (residency only buys a 5 s reload); hot KV → 240–360 s, because unload
    // drops the session and the next cold prefill costs 58–98 s. KV lifetime is
    // upstream's, so do not shorten. 30 s health-check loop ⇒ idleTimeout…+30 s.

    private func stopHealthCheck() {
        healthTaskGeneration = UUID()
        healthTask?.cancel()
        healthTask = nil
    }
}
