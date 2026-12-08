import Foundation
import Synchronization
import SimiGo2Experimental

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The host-side runtime seam, kept out of `Service.swift` because that file is
/// the macOS shell: it imports AppKit, SwiftUI and Combine. Nothing here needs
/// any of them, so a Windows/Linux host can compile this file — and the GGUF
/// backend that conforms to it — without the UI.
///
/// `Runtime` is the lifecycle half; `HTTPServer.Backend` is the answering half.
/// The gateway installs whichever backend the loaded weights chose.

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

    /// Serialises start/stop as one transaction. `Mutex<State>` guards fields;
    /// it cannot hold a decision across `await processIDsOnPort` / `waitReady`,
    /// so a stop landing mid-start used to be overwritten by the start's tail.
    private let lifecycleLock = AsyncLock()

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
        await lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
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
        await lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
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

// MARK: - Child-process helpers

/// Shared by the host and the process-backed runtime. They are shell calls,
/// not UI: a port replaces these five functions, nothing else.
nonisolated func runShell(_ command: String) async -> String {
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

nonisolated func processIDsOnPort(_ port: Int) async -> [Int32] {
    let output = await runShell("lsof -nP -tiTCP:\(port) -sTCP:LISTEN 2>/dev/null")
    return output.split(whereSeparator: \.isNewline).compactMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
}

nonisolated func processCommandLine(_ pid: Int32) async -> String {
    await runShell("ps -p \(pid) -o command= 2>/dev/null")
}

nonisolated func isProcessMatch(_ command: String, executable: String) -> Bool {
    let expectedName = URL(fileURLWithPath: executable).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !expectedName.isEmpty else { return false }
    return command.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().contains(expectedName)
}

nonisolated func cleanupOwnedProcessesOnPort(_ port: Int, executable: String) async -> Bool {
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
