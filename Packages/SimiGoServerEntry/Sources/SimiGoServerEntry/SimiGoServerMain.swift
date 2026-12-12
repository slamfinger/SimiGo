import Foundation
import SimiGoHTTPServer
#if os(Windows)
import WinSDK
#endif

@main
struct SimiGoServerMain {
    static func main() async {
        do {
            try await PortableHost.run()
        } catch {
            fputs("simigo-server: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}