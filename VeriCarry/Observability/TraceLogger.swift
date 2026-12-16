import Foundation
import VeriCarryRuntimeContract

// MARK: - Dedicated File Trace Logger (~/.vericarry/logs)

/// Small serialized file logger used by NativeMLX diagnostics.
///
/// The logger deliberately does not own log formatting, KV diagnostics, or protocol state.
/// External process output keeps a tiny compatibility path for the legacy llama.cpp pipe.
nonisolated public final class RuntimeTraceLogger: @unchecked Sendable {
    public static let shared = RuntimeTraceLogger()

    private let logFileURL: URL
    private let queue = DispatchQueue(label: "com.vericarry.runtime.tracelogger", qos: .utility)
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
        // test root (VERICARRY_HOME) also relocates the trace log. With no override this
        // resolves to <home>/.vericarry/logs; the home is injectable rather than
        // hardcoded.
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

    public func trace(_ message: String) {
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

    /// Diagnostics switch: verbose lines are dropped by default.
    ///
    /// Affects only the granularity of archived evidence, never call-site semantics.
    /// `VERICARRY_TRACE_VERBOSE=1` at launch enables the full output set, including
    /// tool echo and prefix-branch details needed for reproduction.
    static var verboseEnabled: Bool {
        ProcessInfo.processInfo.environment["VERICARRY_TRACE_VERBOSE"] == "1"
    }

    /// Build default: Debug enables all; Release (DMG) keeps only the whitelist.
    static var diagnosticsDefault: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// Master diagnostics switch: production keeps only prefill and perf parameters.
    ///
    /// Debug builds (all tests) enable every category by default; Release builds
    /// — the DMG shipped to users — keep only the `keepsInProduction` categories.
    /// `VERICARRY_TRACE_DIAGNOSTICS=1` enables diagnostics explicitly (=1/0 overrides
    /// the build default); the Settings "Diagnostic Logs" toggle persists to
    /// `config.json`, and `VERICARRY_TRACE_VERBOSE=1` also enables everything.
    ///
    /// Priority: VERBOSE env var > DIAGNOSTICS env var > Settings > build default.
    /// Read on every access, never cached: a Settings change applies to the next line.
    static var diagnosticsEnabled: Bool {
        if verboseEnabled { return true }
        if let raw = ProcessInfo.processInfo.environment["VERICARRY_TRACE_DIAGNOSTICS"] {
            return raw == "1"
        }
        if let stored = Self.settingsOverride?() { return stored }
        return diagnosticsDefault
    }

    /// The Settings toggle, injected by the shell: this file also compiles in
    /// the portable host target, which has no `AppConfig`. Unset = build default.
    nonisolated(unsafe) public static var settingsOverride: (@Sendable () -> Bool?)?

    /// Production keeps only the readings of "how fast this turn ran, how much it
    /// ate, and how wide a fold may be": `[MLX] prefill 17408/17408`,
    /// `[MLX] prefillStep=…`, `[MLX] session=… ttft=… tps=… cacheEff=…`,
    /// `[MEM] … footprint=… swapUsed=…`, `[PERF] prepare …` and the once-per-launch
    /// `[DIGEST_BUDGET] …`.
    ///
    /// Everything else is diagnostic-only: protocol negotiation ([PROTOCOL]), the
    /// digest pipeline ([DIGEST_*], [ELEMENT_*], [LEG_PREFIX]), tool governance
    /// ([ADMIT], [REJECT]), prompt shape ([PROMPT_SHAPE]), budget verdicts
    /// ([BUDGET]), IS phases ([IS_PHASE]), lifecycle ([LC]) and failure audit
    /// ([FAILURE_AUDIT]).
    /// Matching is by prefix, not by tag: the pool events under `[MLX]`
    /// (memPool*/pool*/evict) are mechanism noise and must not ride in with
    /// prefill.
    static let productionPrefixes = [
        "[PERF] ",
        "[MEM] ",
        "[MLX] prefill",  // covers both `prefill 262/262` and `prefillStep=2048`
        "[MLX] session=",
        // Once per launch, before any listener: the render width the fold will
        // use. Dropped by the diagnostics default it would be unobservable,
        // because the Settings toggle is wired after this line is written.
        "[DIGEST_BUDGET] ",
    ]

    static func keepsInProduction(_ message: String) -> Bool {
        productionPrefixes.contains { message.hasPrefix($0) }
    }

    /// Diagnostic trace: the whole line is dropped unless verbose is enabled.
    public func traceVerbose(_ message: String) {
        guard Self.verboseEnabled else { return }
        write(message)
    }

    /// Single compression rule for long IDs in traces: Lifecycle `[LC] r=/s=` and
    /// tool-governance lines both use it so short IDs match byte for byte.
    ///
    /// Why not 6: session/request IDs are UUIDv7; the first 48 bits are a millisecond
    /// timestamp. Six hex chars keep only the top 24 bits — one tick ≈ 4.66 hours, so
    /// windows opened the same afternoon get identical short IDs and are read as one
    /// session. Twelve chars cover the millisecond field, so same-afternoon windows
    /// stay distinct.
    static let shortIDLength = 12

    /// Display truncation only; never used in any decision and not round-trippable.
    public static func short(_ id: String) -> String {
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

    /// Raw stream filter: llama.cpp `I`-level lines (init banner, slot start/stop,
    /// graph realloc, get_available polling) carry no decision dependency, so they are
    /// dropped. Keep W/E/F and the two `print_timing` lines per request (prefill
    /// and generation timing), which still let engine-side latency be verified.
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
