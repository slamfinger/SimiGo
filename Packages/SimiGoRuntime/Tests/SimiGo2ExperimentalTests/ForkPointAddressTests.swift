import XCTest
@testable import SimiGo2Experimental
import SimiGoRuntimeContract

/// L49 (contract ③) isolation: fork-point content addressing — no model, no IO, pure functions.
///
/// These are structural properties (predicate level), not threshold gates:
/// 1. address carries no identity: the same covered prefix, whatever session/branch it came
///    from (this primitive takes no identity at all), yields the same address — the premise for
///    H2 "after content addressing the same prefix hits twice identically".
/// 2. content discrimination: different content (count, text, role, order) ⇒ a different address.
/// 3. same origin as the pool: fed into `SettlementKVBinding.Representation` it yields
///    the pool's poolKey components (same prefix ⇒ same poolKey, comparable across branches).
final class ForkPointAddressTests: XCTestCase {

    private let messages: [(role: String, content: String)] = [
        ("system", "你是 SimiGo。"),
        ("user", "读 IS 领单"),
        ("assistant", "已认领 L49，契约③ 分叉点内容寻址。"),
        ("user", "隔离测试跑起来"),
    ]

    func testSameContentYieldsIdenticalAddressAcrossSessionsAndBranches() {
        // The fork address derives from content only: two lookups of the same content (two
        // two different session/branch fork sites) are equal component by component.
        let a = ForkPointAddress.digest(messages: messages)
        let b = ForkPointAddress.digest(messages: messages)
        XCTAssertEqual(a.boundaryHash, b.boundaryHash)
        XCTAssertEqual(a.contentDigest, b.contentDigest)
        XCTAssertEqual(a.contentDigest.count, 64)
        // SHA-256 hex lowercase (same measure as the sidecar/pool contentDigest).
        XCTAssertEqual(a.contentDigest, a.contentDigest.lowercased())
    }

    func testDifferentContentYieldsDifferentAddresses() {
        let baseline = ForkPointAddress.digest(messages: messages)
        struct Variant {
            let name: String
            let messages: [(role: String, content: String)]
        }
        let variants: [Variant] = [
            Variant(name: "多一条消息", messages: messages + [("user", "继续")]),
            Variant(name: "同长不同内容", messages: messages.map {
                ($0.role, $0.content + "！")
            }),
            Variant(name: "角色不同", messages: [("system", "你是 SimiGo。"),
                                                  ("user", "读 IS 领单"),
                                                  ("user", "已认领 L49，契约③ 分叉点内容寻址。"),
                                                  ("user", "隔离测试跑起来")]),
            Variant(name: "顺序不同", messages: [(messages[3].role, messages[3].content),
                                                  (messages[2].role, messages[2].content),
                                                  (messages[1].role, messages[1].content),
                                                  (messages[0].role, messages[0].content)]),
        ]
        for variant in variants {
            let address = ForkPointAddress.digest(messages: variant.messages)
            XCTAssertNotEqual(address.boundaryHash, baseline.boundaryHash,
                              "\(variant.name) 的链哈希不应与基线相同")
            XCTAssertNotEqual(address.contentDigest, baseline.contentDigest,
                              "\(variant.name) 的内容承诺不应与基线相同")
        }
        // Variants also differ pairwise (a 64-hex content commitment has no collisions).
        let digests = variants.map { ForkPointAddress.digest(messages: $0.messages).contentDigest }
        XCTAssertEqual(Set(digests).count, digests.count)
    }

    func testAddressFeedsSettlementKVBindingPoolKey() {
        // Same origin as the pool: same content ⇒ same poolKey; a change ⇒ a new one.
        func poolKey(of messages: [(role: String, content: String)]) -> String {
            let address = ForkPointAddress.digest(messages: messages)
            return SettlementKVBinding.Representation(
                modelID: "ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit",
                kvFingerprint: "base|think:1|physical:abc",
                tokenCount: 4096,
                boundaryHash: address.boundaryHash,
                contentDigest: address.contentDigest).poolKey
        }
        let same = poolKey(of: messages)
        XCTAssertEqual(same, poolKey(of: messages))
        XCTAssertNotEqual(same, poolKey(of: messages + [("user", "换话题")]))
        // The poolKey's content-commitment segment is exactly ForkPointAddress's contentDigest.
        XCTAssertTrue(same.hasSuffix(ForkPointAddress.digest(messages: messages).contentDigest))
    }

    func testEmptyPrefixHasStableAddress() {
        // An empty covered prefix (fork at no messages) is stable too: no crash, no randomness.
        let a = ForkPointAddress.digest(messages: [])
        let b = ForkPointAddress.digest(messages: [])
        XCTAssertEqual(a.boundaryHash, b.boundaryHash)
        XCTAssertEqual(a.contentDigest, b.contentDigest)
        XCTAssertNotEqual(a.contentDigest,
                          ForkPointAddress.digest(messages: [("user", "x")]).contentDigest)
    }
}
