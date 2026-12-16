import Foundation
import VeriCarryHTTPServer
#if os(Windows)
import WinSDK
#endif

@main
struct VeriCarryServerMain {
    enum CLIError: LocalizedError {
        case missingValue(String)
        case notADirectory(String)
        case emptySecret

        var errorDescription: String? {
            switch self {
            case .missingValue(let flag):
                return "\(flag) needs a value"
            case .notADirectory(let path):
                return "--collect needs an existing directory: \(path)"
            case .emptySecret:
                return "no secret on stdin"
            }
        }
    }

    static func main() async {
        do {
            // Explicit, not on launch: a host that silently downloads tens of
            // megabytes the first time it is pointed at a model is a surprise.
            if CommandLine.arguments.contains("--install-engine") {
                let binary = try EngineInstaller.install()
                print("vericarry-server: engine installed at \(binary.path)")
                return
            }
            if let index = CommandLine.arguments.firstIndex(of: "--install-model") {
                guard index + 1 < CommandLine.arguments.count else {
                    throw CLIError.missingValue("--install-model")
                }
                let model = try ModelInstaller.install(
                    urlString: CommandLine.arguments[index + 1])
                print("vericarry-server: model installed at \(model.path)")
                return
            }
            // One-time adoption of the pre-rename local profile, before any
            // command touches the managed root or the credential store.
            LegacyProfileAdoptionRunner.runIfNeeded()
            if try runCollectionCommand() { return }
            if try await runCredentialCommand() { return }
            try await PortableHost.run()
        } catch {
            fputs("vericarry-server: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    /// One-shot import of exported sessions (ChatGPT / AI Studio / DeepSeek /
    /// Markdown / Codex / flat exports) into the information space.
    ///
    /// The macOS app reaches the same importer through its folder picker; a
    /// portable host has no picker, so the directory is an argument. A partial
    /// import still prints its report, then exits non-zero when any file
    /// failed, so a script cannot mistake "scanned 3, failed 2" for success.
    private static func runCollectionCommand() throws -> Bool {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--collect") else { return false }
        guard index + 1 < arguments.count else {
            throw CLIError.missingValue("--collect")
        }
        let path = arguments[index + 1]
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory
        guard isDirectory == true else {
            throw CLIError.notADirectory(path)
        }
        let result = try PortableCollection.importDirectory(url)
        print("vericarry-server: \(result.summary)")
        for failure in result.failures {
            fputs("vericarry-server: \(failure)\n", stderr)
        }
        if !result.failures.isEmpty { exit(1) }
        return true
    }

    /// Credential upkeep, because off Apple there is no settings window and a
    /// provider key has to get into the store somehow.
    ///
    /// The value is read from stdin, never from an argument: a process's argv is
    /// visible to every other process of the same user (`ps`), and on Windows it
    /// is in the command line of the process object.
    private static func runCredentialCommand() async throws -> Bool {
        let arguments = CommandLine.arguments

        if let index = arguments.firstIndex(of: "--set-credential") {
            guard index + 1 < arguments.count else {
                throw CLIError.missingValue("--set-credential")
            }
            let credentialID = arguments[index + 1]
            #if canImport(Darwin) || canImport(Glibc)
            if isatty(STDIN_FILENO) == 1 {
                // A pasted key is echoed by the terminal, which puts it in a
                // screen recording or the scrollback. Say so instead of
                // pretending the stdin path is private.
                fputs("vericarry-server: note: stdin is a terminal — pipe the key "
                    + "(printf %s \"$KEY\" | vericarry-server --set-credential <name>) "
                    + "so it is not echoed\n", stderr)
            }
            #endif
            let input = FileHandle.standardInput.readDataToEndOfFile()
            guard let text = String(data: input, encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw CLIError.emptySecret }
            try HostCredentialAdmin.save(text, credentialID: credentialID)
            print("vericarry-server: credential \(credentialID) stored")
            return true
        }

        if let index = arguments.firstIndex(of: "--delete-credential") {
            guard index + 1 < arguments.count else {
                throw CLIError.missingValue("--delete-credential")
            }
            try HostCredentialAdmin.delete(credentialID: arguments[index + 1])
            print("vericarry-server: credential \(arguments[index + 1]) removed")
            return true
        }

        if arguments.contains("--list-credentials") {
            // Names only. A diagnostic that could print a stored key would be a
            // worse leak than the one it is meant to help diagnose.
            for name in try HostCredentialAdmin.names() {
                print(name)
            }
            return true
        }

        return false
    }
}
