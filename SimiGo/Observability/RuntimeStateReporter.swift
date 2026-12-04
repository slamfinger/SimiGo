import Foundation
import SimiGoRuntimeContract

/// Structured machine-readable surface for runtime state.
///
/// `native_mlx_trace.log` is a human-readable evidence stream for post-hoc audit.
/// Parsing it to make decisions (for example, whether a generation is in flight
/// before a bench run) treats a side effect as a state machine: a format change,
/// a filtered line, or log rotation silently invalidates the decision.
/// Cross-process consumers need a structured snapshot; `state/runtime.json` holds it
/// with atomic writes; in-process readers use `RuntimeLifecycleCoordinator.snapshot()`.
///
/// Write policy: coalesced (150 ms debounce), latest only; state, not a stream.
nonisolated final class RuntimeStateReporter: @unchecked Sendable {
    static let shared = RuntimeStateReporter()

    private struct Payload {
        var lifecycle = LifecycleSnapshot(byState: [:], transitions: [:], registered: 0)
        var backend: String?
        var model: String?
        var enginePort: Int?
        var active: Int?
        var waiting: Int?
    }

    private static let debounce: DispatchTimeInterval = .milliseconds(150)

    private let queue = DispatchQueue(label: "com.simigo.state.reporter", qos: .utility)
    private let liveLock = NSLock()
    private var admissionLive: (active: Int, waiting: Int) = (0, 0)
    private var localInferenceRequestIDs = Set<String>()
    private var liveBackendContext: String?
    private var latest = Payload()
    private var writePending = false
    private let fileURL: URL

    private init() {
        // Shares the managed root with the trace log (redirected with `SIMIGO_HOME`),
        // but uses a separate directory: logs/ is for humans, state/ is for machines.
        self.fileURL = ManagedPaths.managedRoot()
            .appendingPathComponent("state", isDirectory: true)
            .appendingPathComponent("runtime.json")
    }

    /// Lifecycle snapshot change (register/migrate/close)—pushed by the coordinator.
    func report(_ snapshot: LifecycleSnapshot) {
        queue.async { [self] in
            latest.lifecycle = snapshot
            scheduleWriteLocked()
        }
    }

    /// Admission window (concurrency slots) change—pushed by the protocol layer.
    func setAdmission(active: Int, waiting: Int) {
        // In-process copy for direct reads: digest backfill checks engine idleness here.
        // File reads wait for the debounce; background tasks cannot afford 150 ms.
        liveLock.lock()
        admissionLive = (active, waiting)
        liveLock.unlock()
        queue.async { [self] in
            latest.active = active
            latest.waiting = waiting
            scheduleWriteLocked()
        }
    }

    /// In-process admission reading; same-process use only, not an external API.
    func admissionLiveness() -> (active: Int, waiting: Int) {
        liveLock.lock()
        defer { liveLock.unlock() }
        return admissionLive
    }

    /// Backend identity. Engine-internal ports appear only here, not in logs.
    func setContext(backend: String?, model: String?, enginePort: Int?) {
        liveLock.lock()
        liveBackendContext = backend
        liveLock.unlock()
        queue.async { [self] in
            latest.backend = backend
            latest.model = model
            latest.enginePort = enginePort
            scheduleWriteLocked()
        }
    }

    /// True only while a local model request is inside its inference runtime.
    /// Cloud provider requests do not enter this set and never make the local
    /// summarizer think the local engine is busy.
    func beginLocalInference(_ requestID: String) {
        liveLock.lock()
        localInferenceRequestIDs.insert(requestID)
        liveLock.unlock()
    }

    func endLocalInference(_ requestID: String) {
        liveLock.lock()
        localInferenceRequestIDs.remove(requestID)
        liveLock.unlock()
    }

    var isLocalInferenceBusy: Bool {
        liveLock.lock()
        defer { liveLock.unlock() }
        // A queued local inference request also owns the next useful idle
        // window. Cloud provider requests bypass this queue and remain excluded.
        return !localInferenceRequestIDs.isEmpty || admissionLive.waiting > 0
    }

    var hasLocalModelBackend: Bool {
        liveLock.lock()
        defer { liveLock.unlock() }
        guard let backend = liveBackendContext?.lowercased() else { return false }
        return backend != "cloud api" && backend != "information space"
    }

    /// Clear identity on stop but keep the no-in-flight fact, so no stale port leaks.
    func clearContext() {
        liveLock.lock()
        liveBackendContext = nil
        liveLock.unlock()
        setContext(backend: nil, model: nil, enginePort: nil)
    }

    /// Flush immediately (test/exit paths) and bypass the debounce.
    func flush() {
        queue.sync {
            writeLocked()
        }
    }

    private func scheduleWriteLocked() {
        guard !writePending else { return }
        writePending = true
        queue.asyncAfter(deadline: .now() + Self.debounce) { [self] in
            writePending = false
            writeLocked()
        }
    }

    private func writeLocked() {
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)

        let snapshot = latest.lifecycle
        var document: [String: Any] = [
            "schema": 1,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "updated_at": Self.iso.string(from: Date()),
            "in_flight": snapshot.inFlight,
            "tracked": snapshot.byState.values.reduce(0, +),
            "registered": snapshot.registered,
            "by_state": snapshot.byState,
            "transitions": snapshot.transitions,
        ]
        if let backend = latest.backend { document["backend"] = backend }
        if let model = latest.model { document["model"] = model }
        if let enginePort = latest.enginePort { document["engine_port"] = enginePort }
        if let active = latest.active, let waiting = latest.waiting {
            document["admission"] = ["active": active, "waiting": waiting]
        }

        guard let data = try? JSONSerialization.data(
            withJSONObject: document, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return }
        // Atomic write: readers always see a complete copy, never half a JSON document.
        try? data.write(to: fileURL, options: .atomic)
    }

    private static let iso: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}
