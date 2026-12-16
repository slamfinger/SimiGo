import XCTest
import VeriCarryRuntimeContract

@testable import VeriCarry

/// The context-window ruler: a fact when a provider reported one, the declared
/// cloud reference otherwise, and nothing at all for a model this host serves.
final class ModelContextWindowTests: XCTestCase {
    /// A bare id from an operator-picked folder. The `/` test alone would read
    /// it as cloud, report 200K and make local occupancy look like zero.
    func testModelWithWeightsOnDiskHasNoDeclaredWindow() {
        XCTAssertNil(ModelContextWindow.tokens(for: "Qwen3-8B-4bit", isOnDisk: true))
    }

    /// An unknown bare name nobody serves keeps the cloud reference: that is
    /// where the number came from, and #438 refuses names no provider lists.
    func testUnknownBareNameStillReadsAsCloud() {
        XCTAssertEqual(
            ModelContextWindow.tokens(for: "gpt-6-luna", isOnDisk: false),
            ModelContextWindow.cloudDeclared)
    }

    func testReportedWindowWinsOverTheDeclaredReference() {
        ModelContextWindow.record(modelID: "test-reported-64k", contextWindow: 65_536)
        XCTAssertEqual(
            ModelContextWindow.tokens(for: "test-reported-64k", isOnDisk: false),
            65_536)
    }
}
