import Combine
import Foundation
import SimiGoCollection

/// Ingest bridge: **one-shot** import of a chosen directory's existing Qoder sessions.
///
/// Not a resident watcher: it stops at a no-byte pass and releases the state lease.
/// Later sessions enter IS via the agent's MCP calls (`simigo_es_begin` / `es_settle`),
/// not by continuous tailing here.
///
/// Persistence uses `ExternalTurnSink` (IS external-turn contract); delivery is
/// at-least-once. Idempotency key is candidate's source identity: re-runs add no rows.
@MainActor
final class CollectionLifecycle: ObservableObject {
    static let shared = CollectionLifecycle()

    enum Phase: Equatable {
        case idle
        case importing
        case finished(turns: Int, files: Int, undelivered: Int, at: Date)
        case failed(String)
    }

    /// Poll ceiling for one import. Each poll reads at most `maxBytesPerPoll` (4 MiB),
    /// so this ceiling only bounds spinning when a file keeps growing during the scan.
    private static let maxPolls = 1000

    @Published private(set) var phase: Phase = .idle
    /// Import record exists (directory picked, one run); menu and settings rows key off it.
    @Published private(set) var isEnabled: Bool

    var isRunning: Bool { phase == .importing }

    var scanRootPath: String {
        AppConfig.qoderScanRootPath ?? Self.defaultScanRoot.path
    }

    var statusText: String {
        switch phase {
        case .idle:
            return ""
        case .importing:
            return "导入中…"
        case .finished(let turns, let files, let undelivered, _):
            var text = "已导入 \(turns) 轮（\(files) 个文件）"
            if undelivered > 0 { text += "，未投递 \(undelivered)" }
            return text
        case .failed(let reason):
            return "导入失败：\(reason)"
        }
    }

    /// Qoder's own default transcript root, used when the user has not picked a directory.
    static let defaultScanRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".qoder-cn/projects", isDirectory: true)

    private var runner: CollectionRunner?
    private let cancellation = ImportCancellation()

    private init() {
        isEnabled = AppConfig.qoderCollectionEnabled
    }

    /// Directory selection only records the path; `setEnabled(true)` runs the import, so
    /// a panel cancel mutates no state; nil restores the Qoder default root.
    func setScanRoot(_ url: URL?) {
        guard let url else {
            AppConfig.qoderScanRootPath = nil
            return
        }
        var isDirectory: ObjCBool = false
        guard
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else { return }
        AppConfig.qoderScanRootPath = url.standardizedFileURL.path
    }

    /// `true` triggers one import, `false` cancels one in flight. Semantics are "run once",
    /// not "start watching": `isEnabled` stays true after a run, meaning only that it ran.
    func setEnabled(_ enabled: Bool) {
        if enabled {
            beginImport()
        } else {
            cancelImport()
        }
    }

    /// Releases the lease on exit; imports are idempotent and resume from the saved cursor.
    func stop() {
        cancellation.cancel()
        runner?.stop()
        runner = nil
        if phase == .importing { phase = .idle }
    }

    private func cancelImport() {
        stop()
    }

    private func beginImport() {
        guard runner == nil else { return }
        AppConfig.qoderCollectionEnabled = true
        isEnabled = true
        phase = .importing

        let sink = ExternalTurnSink()
        let collector = CollectionRunner(
            configuration: Self.configuration(),
            sink: { batch in try sink.deliver(batch) },
            onError: { message in
                Service.log("SimiGo Qoder collection: \(message)")
            })
        runner = collector
        cancellation.reset()

        let cancellation = self.cancellation
        let maxPolls = Self.maxPolls
        DispatchQueue.global(qos: .utility).async {
            var files = 0
            var turns = 0
            var failure: String?
            for _ in 0..<maxPolls {
                if cancellation.isCancelled { break }
                let report = collector.pollOnce()
                files = max(files, report.scannedFiles)
                turns += report.persistedCandidates
                if let first = report.errors.first {
                    failure = first
                    break
                }
                // No bytes this pass: existing content is fully consumed.
                if report.readBytes == 0 { break }
            }
            let undelivered = collector.statusSnapshot.pendingCount ?? 0
            collector.stop()
            let finalTurns = turns
            let finalFiles = files
            let finalFailure = failure
            Task { @MainActor in
                CollectionLifecycle.shared.finish(
                    turns: finalTurns, files: finalFiles, undelivered: undelivered,
                    failure: finalFailure)
            }
        }
    }

    private func finish(turns: Int, files: Int, undelivered: Int, failure: String?) {
        runner = nil
        // Stop before finish: do not overwrite the cancellation with completion.
        guard phase == .importing else { return }
        phase = failure.map { .failed($0) }
            ?? .finished(turns: turns, files: files, undelivered: undelivered, at: Date())
    }

    /// Standard config with env-var validation; only the scan root is user-chosen.
    private static func configuration() -> CollectionConfiguration {
        let base = CollectionConfiguration.standard()
        // Enabling reads the directory's **existing** sessions, not only later
        // additions; the directory panel selects which directory is ingested.
        let policy: BaselinePolicy = .readExisting
        guard let override = AppConfig.qoderScanRootPath else {
            return CollectionConfiguration(
                scanRoot: base.scanRoot,
                stateDirectory: base.stateDirectory,
                pollInterval: base.pollInterval,
                baselinePolicy: policy,
                configurationError: base.configurationError)
        }
        return CollectionConfiguration(
            scanRoot: URL(fileURLWithPath: override, isDirectory: true),
            stateDirectory: base.stateDirectory,
            pollInterval: base.pollInterval,
            baselinePolicy: policy,
            configurationError: base.configurationError)
    }
}

/// Import loop runs on a global queue; main thread sets cancellation, guarding one Bool.
private final class ImportCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func cancel() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    func reset() {
        lock.lock()
        flag = false
        lock.unlock()
    }
}
