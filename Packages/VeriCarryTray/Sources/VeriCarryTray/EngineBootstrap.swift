import Foundation
import VeriCarryRuntimeContract

/// The settings windows' "install engine" action. It runs the host's own
/// `vericarry-server --install-engine` so the pin and the digest check stay in
/// one place (EngineInstaller) instead of being copied into the shell.
enum EngineBootstrap {
    enum BootstrapError: LocalizedError {
        case launchFailed(String)
        case installFailed(status: Int32, detail: String)
        case binaryMissing(String)

        var errorDescription: String? {
            switch self {
            case .launchFailed(let detail):
                return "无法启动 vericarry-server：\(detail)"
            case .installFailed(let status, let detail):
                return detail.isEmpty
                    ? "引擎安装失败（退出码 \(status)）"
                    : "引擎安装失败（退出码 \(status)）：\(detail)"
            case .binaryMissing(let path):
                return "安装结束但找不到引擎：\(path)"
            }
        }
    }

    /// Where `PortableHost` looks when `LlamaServerBin` is empty.
    static func defaultBinary(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let root = ManagedPaths.managedRoot(env: environment)
        #if os(Windows)
        let name = "llama-server.exe"
        #else
        let name = "llama-server"
        #endif
        return root
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent(name).path
    }

    /// Blocking (downloads when the binary is absent): call from a background
    /// thread. Returns the installed binary path.
    static func install(
        serverExecutable: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        let output: HostCommand.Output
        do {
            output = try HostCommand.run(
                executable: serverExecutable,
                arguments: ["--install-engine"],
                environment: environment)
        } catch let error as HostCommand.RunError {
            switch error {
            case .launchFailed(let detail):
                throw BootstrapError.launchFailed(detail)
            }
        } catch {
            throw BootstrapError.launchFailed(error.localizedDescription)
        }
        guard output.status == 0 else {
            throw BootstrapError.installFailed(
                status: output.status, detail: output.text)
        }
        let binary = defaultBinary(environment: environment)
        guard FileManager.default.isExecutableFile(atPath: binary) else {
            throw BootstrapError.binaryMissing(binary)
        }
        return binary
    }
}
