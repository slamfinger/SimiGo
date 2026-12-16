#if VERICARRY_CORE_PACKAGE
import Foundation
import VeriCarryPlatformSockets
import VeriCarryRuntimeContract
import VeriCarryInferenceHost

/// llama.cpp as a child process for the off-Apple host: loopback only, one
/// model, one slot.
///
/// The app's launch flags (`Service.llama`) carry speculative decoding, mmproj
/// and per-model templates; a headless host needs the subset below.
/// shortcut: no health restart here — the app shell owns supervision. The
/// orphan sweep runs once in the host, before this engine is started.
final class PortableLocalEngine: @unchecked Sendable {
    /// The Agent-facing id. The wire layer resolves `local` to the serving
    /// model already, so the alias survives a restart with a different file.
    static let alias = "local"

    let client: GGUFEngineClient
    /// The executable the sweep matches orphaned engines by.
    let binary: String

    private let runtime: ProcessRuntime
    private let info: ModelInfo
    private let port: Int

    init(binary: String, modelPath: String, contextSize: Int, gpuLayers: Int) throws {
        guard let port = Self.freeLoopbackPort() else {
            throw ServiceError.backendNotAvailable("no free loopback port for the local engine")
        }
        self.binary = binary
        self.port = port
        self.info = ModelInfo(path: modelPath, kind: .gguf)
        let args = [
            "--model", modelPath,
            "--host", "127.0.0.1",
            "--port", "\(port)",
            "--alias", Self.alias,
            "--parallel", "1",
            "--ctx-size", "\(max(1024, contextSize))",
            "-ngl", "\(gpuLayers)",
            "--jinja",
        ]
        let backend = BackendConfig(
            name: "llama.cpp",
            customExecutable: binary,
            args: { _, _, _ in args },
            healthEndpoint: "/health",
            startupTimeout: 180,
            kind: .gguf)
        self.runtime = ProcessRuntime(config: backend, launchArgs: args)
        self.client = GGUFEngineClient(
            endpoint: .init(
                baseURL: URL(string: "http://127.0.0.1:\(port)")!,
                model: Self.alias))
    }

    func start() async throws {
        try await runtime.start(info, port: port)
    }

    func stop() async {
        await runtime.stop()
    }

    private static func freeLoopbackPort() -> Int? {
        guard let descriptor = try? PlatformSockets.listen(port: 0) else { return nil }
        defer { PlatformSockets.close(descriptor) }
        return PlatformSockets.port(of: descriptor).map(Int.init)
    }
}
#endif
