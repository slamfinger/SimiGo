import Foundation
#if os(Windows)
import WinSDK
#endif

@main
struct SimiGoHeadlessMain {
    static func main() async {
        do {
            let configuration = try HeadlessConfiguration()
            let server = LoopbackHTTPServer(configuration: configuration, session: configuration.session)
            print("simigo-headless listening on http://127.0.0.1:\(configuration.port)")
            try await server.run()
        } catch {
            fputs("simigo-headless: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
