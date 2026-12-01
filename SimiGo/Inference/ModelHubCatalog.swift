import Foundation

/// What is on disk under the Hugging Face hub cache, as a discovery list.
///
/// Discovery only, and read-only: it answers "which local checkpoints exist and
/// which engine would serve each one" so a client can pick a model before
/// asking SimiGo to load it. It never loads, unloads or arbitrates anything —
/// that is the runtime's job, and the two engines are mutually exclusive. What
/// it *does* carry is the honest `state` of each id while a switch is in
/// flight, because that is the one fact a discovery list must not guess.
///
/// No filesystem paths are published: the bootstrap document deliberately
/// carries none, and a client selects a model by id, not by where it sits.
enum ModelHubCatalog {
    /// A resolvable load target: the id a client asked for, the path the
    /// runtime needs, and the engine that can serve it. Absent means "cannot
    /// be loaded", never "load it with whatever engine is free".
    struct Plan: Sendable {
        let id: String
        let path: String
        let engine: String
    }

    /// Rebuilt at most this often; a directory walk per request would be a
    /// needless syscall storm on a hot discovery endpoint.
    private static let ttl: TimeInterval = 15
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: (at: Date, entries: [[String: Any]])?

    static var hubRoot: URL {
        if let override = ProcessInfo.processInfo.environment["SIMIGO_MODEL_HUB"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
    }

    static func entries(now: Date = Date()) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        if let cache, now.timeIntervalSince(cache.at) < ttl { return cache.entries }
        let scanned = scan()
        cache = (now, scanned)
        return scanned
    }

    /// Test seam: forget the cached scan.
    static func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        cache = nil
    }

    private static func scan() -> [[String: Any]] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: hubRoot.path) else {
            return []
        }
        let arbitration = ModelArbitration.current
        var out: [[String: Any]] = []
        for name in names.sorted() where name.hasPrefix("models--") {
            let parts = name.dropFirst("models--".count)
                .components(separatedBy: "--")
            guard parts.count >= 2 else { continue }
            let id = parts.joined(separator: "/")
            let repo = hubRoot.appendingPathComponent(name, isDirectory: true)
            guard let snapshot = newestSnapshot(of: repo) else { continue }
            let (engine, bits) = classify(snapshot: snapshot)
            var entry: [String: Any] = [
                "id": id,
                "object": "model",
                "created": Int(modificationTime(snapshot)?.timeIntervalSince1970
                    ?? Date().timeIntervalSince1970),
                "owned_by": "huggingface-hub",
                "engine": engine,
            ]
            if let bits { entry["quantization_bits"] = bits }
            // `state` is the one thing this list must not guess. `loaded` is the
            // model actually serving this listener; `loading` is the one a
            // switch is bringing up (nothing is serving during the gap);
            // everything else is on disk and costs exactly one cold prefill to
            // become the serving model, because the engines are exclusive and
            // the old one is unloaded before the new one starts.
            if arbitration.loaded == id {
                entry["state"] = "loaded"
            } else if arbitration.loading == id {
                entry["state"] = "loading"
            } else {
                entry["state"] = "on_disk"
                entry["switch"] = "cold_prefill"
            }
            out.append(entry)
        }
        return out
    }

    private static func newestSnapshot(of repo: URL) -> URL? {
        let fm = FileManager.default
        let snapshots = repo.appendingPathComponent("snapshots", isDirectory: true)
        guard let revs = try? fm.contentsOfDirectory(
            at: snapshots, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return nil }
        return revs.max { a, b in
            (modificationTime(a) ?? .distantPast) < (modificationTime(b) ?? .distantPast)
        }
    }

    private static func modificationTime(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
    }

    /// A GGUF is llama.cpp's format and nothing else loads it. A quantized
    /// config.json is MLX's own conversion. Anything else is stated as unknown
    /// rather than guessed — a wrong engine label is a failed load.
    private static func classify(snapshot: URL) -> (engine: String, bits: Int?) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(
            atPath: snapshot.path)) ?? []
        if files.contains(where: { isLoadableGGUF($0) }) {
            return ("llama", nil)
        }
        let config = snapshot.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: config),
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else {
            return ("unknown", nil)
        }
        if let quant = json["quantization"] as? [String: Any] {
            // `Detector.detect` calls fatalError on a directory it cannot
            // recognise, and a snapshot with a config but no weights is exactly
            // that. The load door is reachable over HTTP, so the check has to
            // live here rather than being discovered by a crash.
            guard files.contains(where: isMLXWeights) else { return ("unknown", nil) }
            return ("mlx", quant["bits"] as? Int)
        }
        return ("unknown", nil)
    }

    private static func isLoadableGGUF(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".gguf") && !lower.contains("mmproj")
    }

    private static func isMLXWeights(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".safetensors") || lower.hasSuffix(".bin")
            || lower.hasSuffix(".weights")
    }

    // MARK: - Load target

    /// The id a client read from `/v1/models` → the thing to load. Fails closed
    /// on every uncertainty: the repo or a snapshot must exist, the engine must
    /// be decidable, and the files that engine needs must be there.
    static func plan(for id: String) -> Plan? {
        guard !id.isEmpty, !id.contains("--"), !id.hasPrefix("/") else { return nil }
        let repo = hubRoot.appendingPathComponent(
            "models--" + id.replacingOccurrences(of: "/", with: "--"),
            isDirectory: true)
        guard let snapshot = newestSnapshot(of: repo) else { return nil }
        switch classify(snapshot: snapshot) {
        case ("mlx", _):
            return Plan(id: id, path: snapshot.path, engine: "mlx")
        case ("llama", _):
            // The directory, not the file: the detector pairs a main GGUF with
            // its mmproj and draft siblings, which a single path would hide.
            return Plan(id: id, path: snapshot.path, engine: "llama")
        default:
            return nil
        }
    }

    /// Reverse of `plan(for:)`: which id, if any, this loaded path came from.
    /// Used only to label the one entry that is actually serving, so a path
    /// outside the hub correctly labels nothing.
    static func id(forPath path: String) -> String? {
        let root = hubRoot.standardizedFileURL.path.hasSuffix("/")
            ? hubRoot.standardizedFileURL.path
            : hubRoot.standardizedFileURL.path + "/"
        guard path.hasPrefix(root) else { return nil }
        let rest = path.dropFirst(root.count)
        guard rest.hasPrefix("models--") else { return nil }
        let repo = rest.prefix { $0 != "/" }
        let parts = repo.dropFirst("models--".count).components(separatedBy: "--")
        guard parts.count >= 2 else { return nil }
        return parts.joined(separator: "/")
    }
}

/// Who is serving, and who a switch is bringing up.
///
/// One process, one engine. The two engines (MLX in-process, llama.cpp as a
/// child process) are mutually exclusive: a switch unloads the old runtime and
/// waits for it — weights released, prefix pool purged, port free — before the
/// new one starts. That is a physical constraint, not a policy: both would want
/// the same memory, and two listeners cannot share one port.
///
/// This type carries only the *naming* of that state, so the discovery list can
/// say "loaded / loading / on_disk" truthfully instead of only "on_disk". The
/// actual stop-then-start has one owner (`Service`), which is also the only
/// writer here. Nothing reads this to decide whether a request may run.
enum ModelArbitration {
    struct Snapshot: Sendable {
        var loaded: String?
        var loading: String?
        var engine: String?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var state = Snapshot()
    /// Installed once by the app owner. The protocol layer asks for a load by id
    /// and never learns what an engine is.
    nonisolated(unsafe) static var load: (@Sendable (String) async throws -> String)?

    static var current: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    /// A switch to `id` has been accepted and has not finished. The model that
    /// was serving keeps its `loaded` label until `stopServing()` — it is still
    /// answering during the stop handshake.
    static func begin(loading id: String, engine: String) {
        lock.lock()
        defer { lock.unlock() }
        state.loading = id
        state.engine = engine
    }

    /// The previous runtime is gone. Whatever the list says next, it cannot say
    /// that model is serving.
    static func stopServing() {
        lock.lock()
        defer { lock.unlock() }
        state.loaded = nil
    }

    static func settle(loaded id: String, engine: String) {
        lock.lock()
        defer { lock.unlock() }
        state.loaded = id
        state.loading = nil
        state.engine = engine
    }

    /// The switch did not produce a serving model. `loaded` stays nil: the old
    /// engine is gone, and saying otherwise would be a lie the next request
    /// pays for.
    static func fail() {
        lock.lock()
        defer { lock.unlock() }
        state.loading = nil
        state.loaded = nil
    }

    /// User stop / shutdown. No switch is in flight by the time this runs.
    static func forget() {
        lock.lock()
        defer { lock.unlock() }
        state = Snapshot()
    }
}
