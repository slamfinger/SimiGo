import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// What is on disk, as a discovery list.
///
/// Discovery only, and read-only: it answers "which local checkpoints exist and
/// which engine would serve each one" so a client can pick a model before
/// asking VeriCarry to load it. It never loads, unloads or arbitrates anything —
/// that is the runtime's job, and the two engines are mutually exclusive. What
/// it *does* carry is the honest `state` of each id while a switch is in
/// flight, because that is the one fact a discovery list must not guess.
///
/// Two layouts are understood, because weights arrive two ways:
///
/// - a Hugging Face cache — `models--<org>--<repo>/snapshots/<rev>`, id is
///   `org/repo`;
/// - an ordinary folder the operator picked — any depth, id is the path
///   relative to that root (`Qwen/Qwen3-8B-4bit`, `gguf/qwen3-8b-q4.gguf`).
///
/// No root is hardcoded: the cache candidates come from the runtime contract
/// (`HF_HUB_CACHE` → `HF_HOME/hub` → `~/.cache/huggingface/hub`, plus
/// `VERICARRY_MODEL_HUB` for tests) and the rest are the folders the operator
/// chose in Settings.
///
/// No filesystem paths are published: the bootstrap document deliberately
/// carries none, and a client selects a model by id, not by where it sits.
nonisolated enum ModelHubCatalog {
    /// A resolvable load target: the id a client asked for, the path the
    /// runtime needs, and the engine that can serve it. Absent means "cannot
    /// be loaded", never "load it with whatever engine is free".
    struct Plan: Sendable {
        let id: String
        let path: String
        let engine: String
    }

    private struct Found {
        let id: String
        let path: String
        let engine: String
        let bits: Int?
        let owner: String
        let modified: Date?
    }

    private struct Scan {
        var found: [Found]
        var plans: [String: Plan]
        var paths: [(id: String, path: String)]
    }

    /// Rebuilt at most this often (`tuning.modelCatalogTTLSeconds`); a directory
    /// walk per request would be a needless syscall storm on a hot endpoint.
    private static var ttl: TimeInterval { RuntimeConfig.tuning.modelCatalogTTLSeconds }
    /// Deep enough for `root/org/model`, shallow enough that a root pointed at
    /// `~` cannot turn one request into a full-disk walk.
    private static let depthLimit = 6
    private static let skipDirectoryNames: Set<String> = [
        "__pycache__", "node_modules", ".venv", "venv",
    ]
    private static let lock = NSRecursiveLock()
    nonisolated(unsafe) private static var cache: (at: Date, scan: Scan)?

    // MARK: - Roots

    /// Every directory this machine should look in, Hugging Face caches first
    /// (that is where a download lands), then the operator's own folders.
    ///
    /// `VERICARRY_MODEL_HUB` replaces the cache candidates — tests and a machine
    /// whose cache sits somewhere the contract cannot guess both use it.
    static var roots: [URL] {
        var out: [URL] = []
        var seen = Set<String>()
        func add(_ url: URL) {
            let path = url.standardizedFileURL.path
            guard seen.insert(path).inserted else { return }
            out.append(URL(fileURLWithPath: path, isDirectory: true))
        }
        if let override = ProcessInfo.processInfo.environment["VERICARRY_MODEL_HUB"],
           !override.isEmpty {
            add(URL(fileURLWithPath: override, isDirectory: true))
        } else {
            ManagedPaths.huggingFaceCacheCandidates().forEach(add)
        }
        AppConfig.localModelRoots.forEach {
            add(URL(fileURLWithPath: $0, isDirectory: true))
        }
        return out
    }

    // MARK: - Discovery

    static func entries(now: Date = Date()) -> [[String: Any]] {
        let scan = scanIfNeeded(now: now)
        // `state` is the one thing this list must not guess, and it moves
        // faster than the 15 s scan: `loaded` is the model actually serving
        // this listener; `loading` is the one a switch is bringing up (nothing
        // is serving during the gap); everything else is on disk and costs
        // exactly one cold prefill, because the engines are exclusive and the
        // old one is unloaded before the new one starts.
        let arbitration = ModelArbitration.current
        var out: [[String: Any]] = [aliasEntry(now: now)]
        out.append(contentsOf: scan.found.map { found in
            var entry: [String: Any] = [
                "id": found.id,
                "object": "model",
                "created": Int((found.modified ?? Date()).timeIntervalSince1970),
                "owned_by": found.owner,
                "engine": found.engine,
            ]
            if let bits = found.bits { entry["quantization_bits"] = bits }
            if arbitration.loaded == found.id {
                entry["state"] = "loaded"
            } else if arbitration.loading == found.id {
                entry["state"] = "loading"
            } else {
                entry["state"] = "on_disk"
                entry["switch"] = "cold_prefill"
            }
            return entry
        })
        return out
    }

    /// The alias row: it names no weight set, only the local model serving right
    /// now. Hardware serves one engine at a time, so the Agent config hardcodes
    /// this one name and never tracks model names.
    static func aliasEntry(now: Date = Date()) -> [String: Any] {
        let arbitration = ModelArbitration.current
        var alias: [String: Any] = [
            "id": ModelRouteID.localAlias,
            "object": "model",
            "created": Int(now.timeIntervalSince1970),
            "owned_by": "vericarry-local",
        ]
        if let loaded = arbitration.loaded {
            alias["state"] = "loaded"
            alias["serves"] = loaded
            if let engine = arbitration.engine { alias["engine"] = engine }
        } else if let loading = arbitration.loading {
            alias["state"] = "loading"
            alias["serves"] = loading
        } else {
            alias["state"] = "on_disk"
            alias["switch"] = "cold_prefill"
        }
        return alias
    }

    /// Alias resolution: `local` → local model serving now; other names pass through.
    static func resolveAlias(_ id: String) -> String? {
        guard ModelRouteID.normalize(id) == ModelRouteID.localAlias else { return nil }
        return ModelArbitration.current.loaded
    }

    enum LocalServe: Sendable, Equatable {
        /// Already serving, so it can be inferred on directly.
        case serving(String)
        /// On disk but not in memory: the switch is already started (one cold prefill).
        case switching(String)
        /// Alias, but no loadable model found on disk.
        case nothingOnDisk
    }

    /// When a request lands on a local model, it must serve now or already be loading.
    ///
    /// Loading spans tens of seconds to minutes, so a request must not hang on it;
    /// but "POST /v1/vericarry/models/load then poll" is no client obligation either —
    /// that gate fails whole codex turns. VeriCarry opens the switch and states the cost.
    static func localServe(_ rawID: String) -> LocalServe {
        let id = ModelRouteID.normalize(rawID)
        let arbitration = ModelArbitration.current
        if id == ModelRouteID.localAlias, let loaded = arbitration.loaded {
            return .serving(loaded)
        }
        if arbitration.loaded == id { return .serving(id) }
        guard arbitration.loading == nil else {
            return .switching(arbitration.loading ?? id)
        }
        let target = id == ModelRouteID.localAlias
            ? (AppConfig.lastLocalModelID ?? id)
            : id
        guard target != ModelRouteID.localAlias,
              let plan = plan(for: target) else {
            return .nothingOnDisk
        }
        ModelArbitration.begin(loading: target, engine: plan.engine)
        guard let load = ModelArbitration.load else {
            ModelArbitration.fail()
            return .nothingOnDisk
        }
        Task {
            do {
                _ = try await load(target)
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[ENGINE] load_failed id=\(target) reason=\"\(error)\"")
                ModelArbitration.fail()
            }
        }
        return .switching(target)
    }

    /// Test seam: forget the cached scan.
    static func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        cache = nil
    }

    private static func scanIfNeeded(now: Date) -> Scan {
        lock.lock()
        defer { lock.unlock() }
        if let cache, now.timeIntervalSince(cache.at) < ttl { return cache.scan }
        let scan = build(roots: roots)
        // Guardrail, not a gate: the routing criterion is id shape — an id with `/` is
        // a local org/name, without it a cloud model name. Models at depth 1 of an
        // operator-chosen directory get a bare id (`ggufs`, `qwen3-8b-q4`), which by
        // shape reads as a cloud route: clicking it in the panel starts the Cloud API
        // instead of the local engine. This only logs; discovery results stay untouched
        // — whether such ids need a namespace is not the scanner's call to make.
        let bare = scan.found.map(\.id).filter { !$0.contains("/") }
        if !bare.isEmpty {
            RuntimeTraceLogger.shared.trace(
                "[MODELS] local_ids_without_namespace=\(bare.count)"
                    + " ids=\(bare.joined(separator: ","))"
                    + " risk=read_as_cloud_route action=none owner_ruling=pending")
        }
        cache = (now, scan)
        return scan
    }

    /// Test seam: one uncached walk over explicit roots, id → path + engine.
    /// The product path never calls this; it reads the cached scan, so a test
    /// cannot be fooled by whatever is on this machine.
    static func discover(
        in roots: [URL]
    ) -> [(id: String, path: String, engine: String)] {
        build(roots: roots).found.map { ($0.id, $0.path, $0.engine) }
    }

    private static func build(roots: [URL]) -> Scan {
        let fm = FileManager.default
        var found: [Found] = []
        var ids = Set<String>()
        var plans: [String: Plan] = [:]
        /// A real path already walked: operators often make the model directory a
        /// symlink (weights on another volume); follow it once, or a cycle never ends.
        var visited = Set<String>()

        func record(
            id: String, path: String, engine: String, bits: Int?,
            owner: String, modified: Date?
        ) {
            guard !id.isEmpty, ids.insert(id).inserted else { return }
            found.append(
                Found(
                    id: id, path: path, engine: engine, bits: bits,
                    owner: owner, modified: modified))
            plans[id] = Plan(id: id, path: path, engine: engine)
        }

        /// A `.gguf` that can be the model itself: a projector (`mmproj`), a
        /// draft (`dflash`) and an MTP head are siblings, not candidates.
        func isMainGGUF(_ name: String) -> Bool {
            let lower = name.lowercased()
            guard lower.hasSuffix(".gguf") else { return false }
            return !lower.contains("mmproj")
                && !lower.contains("dflash")
                && !lower.contains("mtp")
        }

        func walk(_ dir: URL, _ rel: String, _ depth: Int) {
            guard visited.insert(dir.resolvingSymlinksInPath().path).inserted else {
                return
            }
            let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            let mains = names.filter(isMainGGUF).sorted()
            let children = (try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles])) ?? []
            let subdirectories = children.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?
                    .isDirectory == true
            }
            if mains.count == 1, subdirectories.isEmpty {
                // A leaf folder holding one model: the folder is the unit, and
                // the detector pairs a main GGUF with its mmproj/draft siblings.
                record(
                    id: rel.isEmpty ? dir.lastPathComponent : rel,
                    path: dir.path, engine: "llama", bits: nil,
                    owner: "local", modified: modificationTime(dir))
                return
            }
            if !mains.isEmpty {
                // Either several quants in one folder, or weights sitting next
                // to other folders. Each file is its own model; naming the
                // folder would hide all but the first, or name a stash "stash".
                for main in mains {
                    let name = (main as NSString).deletingPathExtension
                    record(
                        id: rel.isEmpty ? name : rel + "/" + name,
                        path: dir.appendingPathComponent(main).path,
                        engine: "llama", bits: nil,
                        owner: "local",
                        modified: modificationTime(dir.appendingPathComponent(main)))
                }
            }
            if let kind = classifyMLX(dir) {
                record(
                    id: rel.isEmpty ? dir.lastPathComponent : rel,
                    path: kind.path, engine: kind.engine, bits: kind.bits,
                    owner: "local", modified: modificationTime(dir))
                return
            }
            guard depth < depthLimit else { return }
            for child in children.sorted(by: {
                $0.lastPathComponent < $1.lastPathComponent
            }) {
                let name = child.lastPathComponent
                let values = try? child.resourceValues(forKeys: [.isDirectoryKey])
                guard values?.isDirectory == true else { continue }
                // Build the path from this level's directory, not the enumerator's:
                // macOS reports `/var/...` as `/private/var/...`, so one model would
                // have two spellings and id reverse lookup would never match.
                let childURL = dir.appendingPathComponent(name, isDirectory: true)
                if name.hasPrefix("models--") {
                    // A Hugging Face repo, wherever the cache root is nested.
                    guard let snapshot = newestSnapshot(of: childURL) else { continue }
                    let parts = name.dropFirst("models--".count)
                        .components(separatedBy: "--")
                    guard parts.count >= 2 else { continue }
                    if let kind = classify(snapshot) {
                        record(
                            id: parts.joined(separator: "/"),
                            path: kind.path, engine: kind.engine, bits: kind.bits,
                            owner: "huggingface-hub",
                            modified: modificationTime(snapshot))
                    }
                    continue
                }
                if skipDirectoryNames.contains(name) { continue }
                walk(childURL, rel.isEmpty ? name : rel + "/" + name, depth + 1)
            }
        }

        for root in roots {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else { continue }
            walk(root, "", 0)
        }
        return Scan(
            found: found.sorted { $0.id < $1.id },
            plans: plans,
            paths: found.map { ($0.id, $0.path) })
    }

    /// Engine and loadable path of a directory, or nil when it is not a model.
    /// Only the shapes the two engines actually accept are recognised.
    private static func classify(
        _ dir: URL
    ) -> (engine: String, path: String, bits: Int?)? {
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: dir.path)) ?? []
        let mains = names.filter {
            let lower = $0.lowercased()
            return lower.hasSuffix(".gguf") && !lower.contains("mmproj")
                && !lower.contains("dflash") && !lower.contains("mtp")
        }
        if !mains.isEmpty { return ("llama", dir.path, nil) }
        return classifyMLX(dir)
    }

    /// MLX only. `quantization` is MLX's own marker. A transformers config
    /// carries `quantization_config`, and a plain full-precision repo carries
    /// neither — those are not MLX-loadable here, and saying otherwise would
    /// turn discovery into a failed load.
    private static func classifyMLX(
        _ dir: URL
    ) -> (engine: String, path: String, bits: Int?)? {
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: dir.path)) ?? []
        let config = dir.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: config),
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let quant = json["quantization"] as? [String: Any],
              names.contains(where: {
                  let lower = $0.lowercased()
                  return lower.hasSuffix(".safetensors") || lower.hasSuffix(".bin")
                      || lower.hasSuffix(".weights")
              })
        else { return nil }
        return ("mlx", dir.path, quant["bits"] as? Int)
    }

    /// Newest revision of a Hugging Face repo directory.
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

    // MARK: - Load target

    /// The id a client read from `/v1/models` → the thing to load. The scan is
    /// the only authority: a path that was not discovered is not loadable, and
    /// nothing is assembled from the id itself.
    static func plan(for id: String) -> Plan? {
        guard !id.isEmpty, !id.hasPrefix("/") else { return nil }
        return scanIfNeeded(now: Date()).plans[id]
    }

    /// Reverse of `plan(for:)`: which id, if any, this loaded path came from.
    /// Used only to label the one entry that is actually serving, so a path
    /// outside every root correctly labels nothing.
    static func id(forPath path: String) -> String? {
        let target = URL(fileURLWithPath: path).standardizedFileURL.path
        let scan = scanIfNeeded(now: Date())
        if let exact = scan.paths.first(where: { $0.path == target }) {
            return exact.id
        }
        // A runtime may report a file inside a model directory (a GGUF, a
        // shard). The nearest discovered ancestor is the model it belongs to.
        return scan.paths.first { target.hasPrefix($0.path + "/") }?.id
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
