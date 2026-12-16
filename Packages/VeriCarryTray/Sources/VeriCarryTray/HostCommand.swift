import Foundation

/// Runs the sibling `vericarry-server` for a settings button and returns its
/// combined output. The engine install and the export import both live behind
/// the host's own CLI, so the shell never keeps a second copy of their rules.
enum HostCommand {
    struct Output {
        let status: Int32
        let text: String
    }

    enum RunError: LocalizedError {
        case launchFailed(String)

        var errorDescription: String? {
            switch self {
            case .launchFailed(let detail):
                return "无法启动 vericarry-server：\(detail)"
            }
        }
    }

    static func run(
        executable: URL,
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> Output {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            throw RunError.launchFailed(error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Output(status: process.terminationStatus, text: text)
    }
}
