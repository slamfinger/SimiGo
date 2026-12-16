import Foundation
import VeriCarryHTTPServer

/// The settings windows' "download model" action. It runs the host's own
/// `vericarry-server --install-model <url>` so the `.gguf` name rule, the partial
/// file and the GGUF magic check stay in one place (`ModelInstaller`).
enum ModelBootstrap {
    enum BootstrapError: LocalizedError {
        case launchFailed(String)
        case installFailed(status: Int32, detail: String)
        case fileMissing(String)

        var errorDescription: String? {
            switch self {
            case .launchFailed(let detail):
                return "无法启动 vericarry-server：\(detail)"
            case .installFailed(let status, let detail):
                return detail.isEmpty
                    ? "模型下载失败（退出码 \(status)）"
                    : "模型下载失败（退出码 \(status)）：\(detail)"
            case .fileMissing(let path):
                return "下载结束但找不到模型：\(path)"
            }
        }
    }

    /// Blocking (downloads the weights): call from a background thread.
    /// Returns the model path to put in `LLaMAModelPath`.
    static func download(
        url: String,
        serverExecutable: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        let destination = try ModelInstaller.destination(
            urlString: url, environment: environment)
        let output: HostCommand.Output
        do {
            output = try HostCommand.run(
                executable: serverExecutable,
                arguments: ["--install-model", url],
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
            throw BootstrapError.installFailed(status: output.status, detail: output.text)
        }
        guard FileManager.default.fileExists(atPath: destination.path) else {
            throw BootstrapError.fileMissing(destination.path)
        }
        return destination.path
    }
}
