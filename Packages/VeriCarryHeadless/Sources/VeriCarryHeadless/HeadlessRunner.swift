import Foundation
#if os(Windows)
import WinSDK
#endif

/// The relay's body, kept in the library so the executable target is only the
/// entry point and the tests never link a second `main`.
public enum HeadlessRunner {
    public static func run() async {
        do {
            let configuration = try HeadlessConfiguration()
            let server = LoopbackHTTPServer(configuration: configuration, session: configuration.session)
            print("vericarry-headless listening on http://127.0.0.1:\(configuration.port)")
            try await server.run()
        } catch {
            fputs("vericarry-headless: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
