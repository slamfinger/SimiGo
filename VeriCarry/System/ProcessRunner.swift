import Foundation

/// What the app hands to every child process it starts.
///
/// The `run`/`runAsync`/`runAsyncWithOutput`/`cleanup` family that used to live
/// here had zero callers and zero tests (every real child process is started by
/// `EnvManager` or `Service`); removed 2026-11-14. Only the environment survives,
/// because that is what the callers actually ask for.
public struct ProcessRunner: Sendable {
    /// Mainland mirror used when the ambient environment does not name an
    /// endpoint. An explicit non-empty `HF_ENDPOINT` is preserved: it is the
    /// operator's override, not something this app should silently replace.
    nonisolated public static let defaultHFEndpoint = "https://hf-mirror.com"

    nonisolated public static func hfEndpoint(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let configured = environment["HF_ENDPOINT"] ?? ""
        return configured.isEmpty ? defaultHFEndpoint : configured
    }

    nonisolated public static func env(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory()
    ) -> [String: String] {
        var env = prependingToPath(
            ["\(homeDirectory)/.vericarry/bin"], environment: environment)
        env["HF_ENDPOINT"] = hfEndpoint(environment: env)
        return env
    }

    nonisolated public static func prependingToPath(
        _ directories: [String], environment: [String: String]
    ) -> [String: String] {
        var env = environment
        let key = pathKey(in: environment)
        var paths: [String]
        if let existingPath = env[key], !existingPath.isEmpty {
            paths = existingPath.components(separatedBy: pathSeparator)
        } else {
            paths = []
        }
        var additions: [String] = []
        for directory in directories where !directory.isEmpty
            && !contains(directory, in: paths) && !contains(directory, in: additions) {
            additions.append(directory)
        }
        paths.insert(contentsOf: additions, at: 0)
        env[key] = paths.joined(separator: pathSeparator)
        return env
    }

    private static var pathSeparator: String {
        #if os(Windows)
        ";"
        #else
        ":"
        #endif
    }

    private static func pathKey(in environment: [String: String]) -> String {
        #if os(Windows)
        environment.keys.first {
            $0.caseInsensitiveCompare("PATH") == .orderedSame
        } ?? "Path"
        #else
        "PATH"
        #endif
    }

    private static func contains(_ directory: String, in paths: [String]) -> Bool {
        #if os(Windows)
        paths.contains { $0.caseInsensitiveCompare(directory) == .orderedSame }
        #else
        paths.contains(directory)
        #endif
    }
}
