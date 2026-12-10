import Foundation
import SimiGoHeadless
#if os(Windows)
import WinSDK
#endif

@main
struct SimiGoHeadlessMain {
    static func main() async {
        await HeadlessRunner.run()
    }
}
