import Foundation
import VeriCarryRuntimeContract

// MARK: - Backend Configuration

/// How a local engine is launched and how its binary is located.
///
/// Portable on purpose: `ProcessRuntime` needs this value, and the Windows /
/// Linux host has no `AppConfig`, no Homebrew and no `EnvManager`. The shell
/// supplies its own resolution chain; a host without a shell falls back to the
/// managed `bin` directory that the installer owns.
public struct BackendConfig: Sendable {
    public let name: String
    private let customExecutable: String?
    private let shellResolution: (@Sendable () -> (path: String, resolver: String))?

    /// `executable` together with WHICH of the four fallback levels produced it.
    /// The engine identity ledger records the level, because "some binary
    /// answered" is not the same evidence as "the operator-pinned binary
    /// answered". Semantics of `executable` are unchanged.
    public var executableResolution: (path: String, resolver: String) {
        guard kind == .gguf else { return ("", "not-gguf") }
        if let custom = customExecutable, !custom.isEmpty { return (custom, "custom") }
        if let shellResolution { return shellResolution() }
        #if os(Windows)
        let managed = ManagedPaths.bin.appendingPathComponent("llama-server.exe").path
        #else
        let managed = ManagedPaths.bin.appendingPathComponent("llama-server").path
        #endif
        if FileManager.default.fileExists(atPath: managed) { return (managed, "managed") }
        return (managed, "default")
    }

    public var executable: String { executableResolution.path }

    /// ModelInfo + ModelConfig + Port → compiled once into launchArgs.
    /// ProcessRuntime does not regenerate arguments.
    public let args: @Sendable (ModelInfo, ModelConfig, Int) -> [String]
    public let healthEndpoint: String
    public let startupTimeout: TimeInterval
    public let kind: ModelKind

    public init(
        name: String,
        customExecutable: String? = nil,
        args: @escaping @Sendable (ModelInfo, ModelConfig, Int) -> [String],
        healthEndpoint: String,
        startupTimeout: TimeInterval,
        kind: ModelKind,
        shellResolution: (@Sendable () -> (path: String, resolver: String))? = nil
    ) {
        self.name = name
        self.customExecutable = customExecutable
        self.args = args
        self.healthEndpoint = healthEndpoint
        self.startupTimeout = startupTimeout
        self.kind = kind
        self.shellResolution = shellResolution
    }
}
