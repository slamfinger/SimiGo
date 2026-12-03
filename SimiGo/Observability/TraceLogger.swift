import Foundation
import SimiGoRuntimeContract

// MARK: - Dedicated File Trace Logger (~/.simigo/logs)

/// Small serialized file logger used by NativeMLX diagnostics.
///
/// The logger deliberately does not own log formatting, KV diagnostics, or protocol state.
/// External process output keeps a tiny compatibility path for the legacy llama.cpp pipe.
nonisolated final class RuntimeTraceLogger: @unchecked Sendable {
    static let shared = RuntimeTraceLogger()

    private let logFileURL: URL
    private let queue = DispatchQueue(label: "com.simigo.runtime.tracelogger", qos: .utility)
    private var fileHandle: FileHandle?
    private var isClosed = false
    private var bytesWritten: UInt64 = 0

    /// Bound the diagnostic file: rotate at 8 MB and keep four generations
    /// (~40 MB total). The readings the traces exist for stay available for
    /// recent history; the unbounded single file (37.9 MB after two weeks)
    /// was the actual bloat.
    private static let maximumBytes: UInt64 = 8 * 1024 * 1024
    private static let retainedArchives = 4

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    private init() {
        // Resolved through the shared runtime path resolver so that an isolated
        // test/experiment root (SIMIGO_HOME) also relocates the trace log. With no
        // override this is still <home>/.simigo/logs: default behaviour is unchanged,
        // only the previously hardcoded home is now injectable.
        let logsDirectory = ManagedPaths.logs

        try? FileManager.default.createDirectory(
            at: logsDirectory,
            withIntermediateDirectories: true
        )

        self.logFileURL = logsDirectory.appendingPathComponent("native_mlx_trace.log")
    }

    deinit {
        queue.sync {
            try? fileHandle?.close()
            fileHandle = nil
            isClosed = true
        }
    }

    func trace(_ message: String) {
        guard Self.diagnosticsEnabled || Self.keepsInProduction(message) else { return }
        write(message)
    }

    private func write(_ message: String) {
        queue.async { [weak self] in
            guard let self else { return }

            let timestamp = Self.timestampFormatter.string(from: Date())
            let line = "[\(timestamp)] \(message)\n"
            guard let data = line.data(using: .utf8) else { return }

            self.writeLocked(data)
        }
    }

    /// 诊断档开关（2026-11-05 日志瘦身）：默认不落 verbose 行。
    ///
    /// 只影响“留档取证”的粒度，不改变任何调用点语义 —— 需要复现
    /// 1.7 时代的工具回显/前缀分叉细节时，`SIMIGO_TRACE_VERBOSE=1`
    /// 启动即恢复全量。
    static var verboseEnabled: Bool {
        ProcessInfo.processInfo.environment["SIMIGO_TRACE_VERBOSE"] == "1"
    }

    /// 构建默认：Debug（含全部测试）全开；Release（装机用的 DMG）只留白名单。
    static var diagnosticsDefault: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// 诊断档总开关（owner 2026-12-03：日志太吵，生产只留 prefill 与性能参数）。
    ///
    /// Debug 构建（含全部测试）默认全开，行为与改动前一致；Release 构建
    /// ——也就是装机用的 DMG——默认只留 `keepsInProduction` 那几类。
    /// `SIMIGO_TRACE_DIAGNOSTICS=1` 显式打开（=1/0 优先于构建配置），
    /// 设置面板里的「诊断日志」开关落成 UserDefaults，人不开 Xcode 也能开；
    /// 旧的 `SIMIGO_TRACE_VERBOSE=1` 依旧等于全开。
    ///
    /// 优先级：VERBOSE 环境变量 > DIAGNOSTICS 环境变量 > 设置面板 > 构建默认。
    /// 每次读而不缓存：设置里一拨，下一行就生效。
    static var diagnosticsEnabled: Bool {
        if verboseEnabled { return true }
        if let raw = ProcessInfo.processInfo.environment["SIMIGO_TRACE_DIAGNOSTICS"] {
            return raw == "1"
        }
        if let stored = UserDefaults.standard.object(forKey: diagnosticsDefaultsKey) as? Bool {
            return stored
        }
        return diagnosticsDefault
    }

    /// 与 `AppKey.traceDiagnostics` 同一个键；这里不 import App 层，只借字面量。
    static let diagnosticsDefaultsKey = "simigo.traceDiagnostics"

    /// 生产只留"这一轮跑了多快、吃了多少"的四类读数（owner 2026-12-03 21:2x）：
    /// `[MLX] prefill 17408/17408`、`[MLX] prefillStep=…`、
    /// `[MLX] session=… ttft=… tps=… cacheEff=…`、`[MEM] … footprint=… swapUsed=…`、
    /// `[PERF] prepare …`。
    ///
    /// 其余全部只在诊断档：协议协商（[PROTOCOL]）、digest 管线（[DIGEST_*]、
    /// [ELEMENT_*]、[LEG_PREFIX]）、工具治理（[ADMIT]、[REJECT]）、提示形状
    /// （[PROMPT_SHAPE]）、预算判定（[BUDGET]）、IS 分阶段（[IS_PHASE]）、
    /// 生命周期（[LC]）与失败审计（[FAILURE_AUDIT]）。
    /// 按前缀而不是按标签：`[MLX]` 底下池事件（memPool*/pool*/evict）是机制日志，
    /// 不该跟着 prefill 一起进来。
    static let productionPrefixes = [
        "[PERF] ",
        "[MEM] ",
        "[MLX] prefill",  // 同时覆盖 `prefill 262/262` 与 `prefillStep=2048`
        "[MLX] session=",
    ]

    static func keepsInProduction(_ message: String) -> Bool {
        productionPrefixes.contains { message.hasPrefix($0) }
    }

    /// 诊断档 trace：未开 verbose 时整行丢弃。
    func traceVerbose(_ message: String) {
        guard Self.verboseEnabled else { return }
        write(message)
    }

    /// trace 内长标识的统一压缩口径。全仓只此一份：Lifecycle 的 `[LC] r=/s=`、
    /// 工具治理行都走这里，短 id 才能逐字节互相对上。
    ///
    /// 为什么不是 6：会话/请求 id 是 UUIDv7，**头 48 位就是毫秒时间戳**。取 6 个
    /// 十六进制字符等于只留时间戳的高 24 位，一格 ≈ 4.66 小时——同一个下午开的
    /// 两个窗口短 id 完全相同，读日志的人把它们当成同一个会话（2026-12-02 实际
    /// 发生过）。12 字符覆盖到毫秒位，跨窗口不再撞。
    static let shortIDLength = 12

    /// 只做展示截断，不参与任何判定（不可回读）。
    static func short(_ id: String) -> String {
        var value = id
        for prefix in ["req-", "info-"] where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count))
        }
        return value.count > shortIDLength
            ? String(value.prefix(shortIDLength)) : value
    }

    /// Compatibility path for the external llama.cpp stdout/stderr pipe.
    /// Keeps the raw stream outside the normal diagnostic formatter.
    func rawProcessOutput(_ data: Data, prefix: String = "[llama.cpp] ") {
        guard !data.isEmpty else { return }
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return }

        queue.async { [weak self] in
            guard let self else { return }
            let normalized = text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            for line in normalized.split(separator: "\n", omittingEmptySubsequences: true)
            where Self.verboseEnabled || Self.keepRawProcessLine(line) {
                let output = "[\(Self.timestampFormatter.string(from: Date()))] \(prefix)\(line)\n"
                guard let encoded = output.data(using: .utf8) else { continue }
                self.writeLocked(encoded)
            }
        }
    }

    /// 原始流过滤（2026-11-05 瘦身）：llama.cpp 的 `I` 级行（初始化横幅、
    /// slot 启停、graph realloc、get_available 轮询）是 1.7 GGUF 时代验证
    /// 启动参数的取证手段，现在既无对应问题也无判定依赖；只留 W/E/F 与
    /// 每请求两行 `print_timing`（预填耗时、生成耗时），引擎侧时延仍可核。
    private static func keepRawProcessLine(_ line: Substring) -> Bool {
        guard line.contains(" I ") else { return true }
        return line.contains(" n_gen = ") || line.contains("prompt processing")
    }

    func flush() {
        queue.sync {
            fileHandle?.synchronizeFile()
        }
    }

    private func openFileHandleLocked() {
        guard fileHandle == nil else { return }

        if !FileManager.default.fileExists(atPath: logFileURL.path) {
            try? Data().write(to: logFileURL)
        }

        guard let handle = try? FileHandle(forWritingTo: logFileURL) else { return }
        handle.seekToEndOfFile()
        bytesWritten = handle.offsetInFile
        fileHandle = handle
        isClosed = false
    }

    private func rotateLocked() {
        closeFileHandleLocked()
        let fm = FileManager.default
        func archive(_ index: Int) -> URL { logFileURL.appendingPathExtension("\(index)") }
        try? fm.removeItem(at: archive(Self.retainedArchives))
        for index in stride(from: Self.retainedArchives - 1, through: 1, by: -1) {
            guard fm.fileExists(atPath: archive(index).path) else { continue }
            try? fm.moveItem(at: archive(index), to: archive(index + 1))
        }
        try? fm.moveItem(at: logFileURL, to: archive(1))
        bytesWritten = 0
        openFileHandleLocked()
    }

    private func closeFileHandleLocked() {
        try? fileHandle?.close()
        fileHandle = nil
        isClosed = true
    }

    private func writeLocked(_ data: Data) {
        if isClosed || fileHandle == nil {
            openFileHandleLocked()
        }

        if bytesWritten + UInt64(data.count) > Self.maximumBytes {
            rotateLocked()
        }

        guard let handle = fileHandle else {
            guard let fallback = try? FileHandle(forWritingTo: logFileURL) else { return }
            fallback.seekToEndOfFile()
            do {
                try fallback.write(contentsOf: data)
            } catch {
                try? fallback.close()
                return
            }
            try? fallback.close()
            return
        }

        do {
            try handle.write(contentsOf: data)
            bytesWritten += UInt64(data.count)
        } catch {
            closeFileHandleLocked()
        }
    }
}
