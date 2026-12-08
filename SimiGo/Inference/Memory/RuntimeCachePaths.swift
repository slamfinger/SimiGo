import Foundation

/// Roots of the KV carriers on disk.
///
/// `SIMIGO_CACHE_ROOT` keeps the Information Space on `SIMIGO_HOME` while the carriers
/// (prefix pool, branch checkpoints) point at a distinct root; with neither variable set,
/// both resolve to `<home>/.simigo/...` as before.
enum RuntimeCachePaths {
    nonisolated static var prefixPoolRoot: URL { root(appending: "prefix-pool") }
    nonisolated static var branchCheckpointsRoot: URL { root(appending: "branch-checkpoints") }

    nonisolated private static func root(appending: String) -> URL {
        let env = ProcessInfo.processInfo.environment
        let base: URL
        if let cache = env["SIMIGO_CACHE_ROOT"], !cache.isEmpty {
            base = URL(fileURLWithPath: (cache as NSString).standardizingPath, isDirectory: true)
        } else if let home = env["SIMIGO_HOME"], !home.isEmpty {
            base = URL(fileURLWithPath: (home as NSString).standardizingPath, isDirectory: true)
        } else {
            base = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".simigo", isDirectory: true)
        }
        return base.appendingPathComponent(appending, isDirectory: true)
    }
}
