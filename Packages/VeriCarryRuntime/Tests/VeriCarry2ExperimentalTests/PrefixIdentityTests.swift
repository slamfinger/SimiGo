import XCTest
import VeriCarry2Experimental

/// The in-memory pool's identity primitives: a prefix may only be reused when
/// namespace and token chain both match. These are pure functions, no engine.
final class PrefixIdentityTests: XCTestCase {
    func testCumulativeChainIsTheRunningFold() {
        let tokens = [1, 2, 3, 4]
        let cumulative = PrefixChain.cumulative(tokens)
        var running = PrefixChain.seed
        for (index, token) in tokens.enumerated() {
            running = PrefixChain.fold(running, token)
            XCTAssertEqual(cumulative[index], running)
        }
    }

    func testContentDigestIsDomainSeparatedAndStable() {
        let tokenIDs = PrefixChain.contentDigest([1, 2, 3], domain: .tokenIDs)
        XCTAssertEqual(tokenIDs.count, 64)
        XCTAssertEqual(tokenIDs, PrefixChain.contentDigest([1, 2, 3], domain: .tokenIDs))
        XCTAssertNotEqual(
            tokenIDs, PrefixChain.contentDigest([1, 2, 4], domain: .tokenIDs))
    }

    func testNamespaceSeparatesModelAndKVLayout() {
        let base = PrefixPoolNamespace(modelID: "a", kvFingerprint: "x")
        XCTAssertNotEqual(
            base, PrefixPoolNamespace(modelID: "b", kvFingerprint: "x"))
        XCTAssertNotEqual(
            base, PrefixPoolNamespace(modelID: "a", kvFingerprint: "y"))
    }
}
