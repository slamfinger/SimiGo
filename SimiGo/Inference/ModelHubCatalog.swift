import Foundation

/// What is on disk under the Hugging Face hub cache, as a discovery list.
///
/// Discovery only, and read-only: it answers "which local checkpoints exist and
/// which engine would serve each one" so a client can pick a model before
/// asking SimiGo to load it. It never loads, unloads or arbitrates anything —
/// that is the runtime's job, and the two engines are mutually exclusive.
///
/// No filesystem paths are published: the bootstrap document deliberately
/// carries none, and a client selects a model by id, not by where it sits.
enum ModelHubCatalog {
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
                "state": "on_disk",
            ]
            if let bits { entry["quantization_bits"] = bits }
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
        if files.contains(where: { $0.hasSuffix(".gguf") }) {
            return ("llama", nil)
        }
        let config = snapshot.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: config),
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else {
            return ("unknown", nil)
        }
        if let quant = json["quantization"] as? [String: Any] {
            return ("mlx", quant["bits"] as? Int)
        }
        return ("unknown", nil)
    }
}
