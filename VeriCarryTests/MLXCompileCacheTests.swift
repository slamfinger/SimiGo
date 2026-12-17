import Foundation
import XCTest

@testable import VeriCarry

final class MLXCompileCacheTests: XCTestCase {
    /// Every thread that runs a compiled MLX function owns a thread-local
    /// compile cache; unload must clear all the ones the engine captured, not
    /// only the thread that happens to run the suspend path.
    func testClearAllCoversEveryThreadThatCapturedItsCache() {
        MLXCompileCache.captureCurrentThread()
        let group = DispatchGroup()
        for _ in 0..<3 {
            DispatchQueue.global().async(group: group) {
                MLXCompileCache.captureCurrentThread()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertGreaterThanOrEqual(MLXCompileCache.clearAll(), 2)
        // Clearing twice is harmless: the handles stay cached per thread.
        XCTAssertGreaterThanOrEqual(MLXCompileCache.clearAll(), 2)
    }
}
