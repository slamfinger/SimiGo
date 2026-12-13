import Foundation
import SimiGoHTTPServer
#if os(Windows)
import WinSDK
#endif

@main
struct SimiGoServerMain {
    static func main() async {
        do {
            // Explicit, not on launch: a host that silently downloads tens of
            // megabytes the first time it is pointed at a model is a surprise.
            if CommandLine.arguments.contains("--install-engine") {
                let binary = try EngineInstaller.install()
                print("simigo-server: engine installed at \(binary.path)")
                return
            }
            try await PortableHost.run()
        } catch {
            fputs("simigo-server: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
