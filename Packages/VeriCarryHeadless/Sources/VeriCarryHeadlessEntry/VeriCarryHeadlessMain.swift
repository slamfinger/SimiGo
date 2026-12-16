import Foundation
import VeriCarryHeadless
#if os(Windows)
import WinSDK
#endif

@main
struct VeriCarryHeadlessMain {
    static func main() async {
        await HeadlessRunner.run()
    }
}
