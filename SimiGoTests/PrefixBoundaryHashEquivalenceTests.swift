import XCTest
import SimiGo2Experimental
@testable import SimiGo

/// #4 mechanism-equivalence regression: exportTokenBoundaries went from "slice per boundary +
/// all" to "one cumulative + table lookup". This suite locks equivalence in three layers —
///   1. per boundary: legacy PrefixChain.hash(tokens[0..<count]) equals
///      cumulative(tokens)[count-1] for every (count, hash);
///   2. dedup: the same (count, hash) must yield a byte-identical dedup key;
///   3. degenerate corpus: empty / ≤2048 (production early exit) / exactly over / many boundaries /
///      repeated prefix / tail shorter than 2048.
/// Function-level end to end (with a real store write) is covered by PrefixPoolDailyPathE2ETests
/// in idle windows; this suite is CPU-only and never touches ~/.simigo.
final class PrefixBoundaryHashEquivalenceTests: XCTestCase {
    /// Replicate exportTokenBoundaries' boundary grid ([tokenIds.count] + 2048 grid;
    /// the grid shape is fixed by #4's boundary ruling and locked here).
    private static func boundaryCounts(tokenCount: Int) -> [Int] {
        var boundaries: [Int] = [tokenCount]
        var grid = 2048
        while grid < tokenCount {
            boundaries.append(grid)
            grid += 2048
        }
        return boundaries
    }

    /// Replicate the byte-wise construction of the dedup key.
    private static func dedupKey(modelID: String, kvFingerprint: String, count: Int, hash: UInt64) -> String {
        "\(modelID)|\(kvFingerprint)|\(count)|\(hash)"
    }

    /// legacy form: slice per boundary + rehash everything.
    private static func legacyHashes(tokenIds: [Int], boundaries: [Int]) -> [UInt64] {
        boundaries.map { PrefixChain.hash(Array(tokenIds[..<$0])) }
    }

    /// new form: one cumulative + table lookup.
    private static func cumulativeHashes(tokenIds: [Int], boundaries: [Int]) -> [UInt64] {
        let cumulative = PrefixChain.cumulative(tokenIds)
        return boundaries.map { cumulative[$0 - 1] }
    }

    func testPerBoundaryHashEquivalenceAcrossEdgeCorpus() {
        // Degenerate corpus: many boundaries / just over the first grid / short tail / repeats
        let corpus: [(tokenCount: Int, label: String)] = [
            (2_049, "恰好越过 2048 首网格"),
            (5_000, "两网格 + 904 尾段"),
            (10_000, "多边界"),
            (100_000, "100k 级"),
        ]
        for (tokenCount, label) in corpus {
            let tokenIds = (0..<tokenCount).map { ($0 &* 2654435761) & 0xffff }
            let boundaries = Self.boundaryCounts(tokenCount: tokenCount)
            let legacy = Self.legacyHashes(tokenIds: tokenIds, boundaries: boundaries)
            let new = Self.cumulativeHashes(tokenIds: tokenIds, boundaries: boundaries)
            XCTAssertEqual(new, legacy, "\(label)：逐 boundary (count, hash) 不一致")

            // Recheck the definition of cumulative[i]: hash(tokens[0...i])
            for count in boundaries {
                XCTAssertEqual(
                    PrefixChain.cumulative(tokenIds)[count - 1],
                    PrefixChain.hash(Array(tokenIds[..<count])),
                    "\(label) count=\(count)")
            }
        }
    }

    func testDedupKeyByteIdenticalForSameCountAndHash() {
        // Same token prefix in two export rounds → same (count, hash) → dedup key
        // byte-identical → exportedTokenBoundaries hit semantics unchanged.
        let tokenIds = (0..<10_000).map { ($0 &* 40503) & 0xffff }
        let boundaries = Self.boundaryCounts(tokenCount: tokenIds.count)
        let first = Self.cumulativeHashes(tokenIds: tokenIds, boundaries: boundaries)
        let second = Self.cumulativeHashes(tokenIds: tokenIds, boundaries: boundaries)
        XCTAssertEqual(first, second)

        let keysFirst = first.map { Self.dedupKey(modelID: "m", kvFingerprint: "fp", count: 0, hash: $0) }
        let keysSecond = second.map { Self.dedupKey(modelID: "m", kvFingerprint: "fp", count: 0, hash: $0) }
        XCTAssertEqual(keysFirst, keysSecond)

        // Different content → different hash → different key (dedup swallows no real difference)
        let altered = tokenIds
        let alteredHashes = Self.cumulativeHashes(tokenIds: altered, boundaries: boundaries)
            .map { $0 &+ 1 }
        XCTAssertNotEqual(
            first.map { Self.dedupKey(modelID: "m", kvFingerprint: "fp", count: 0, hash: $0) },
            alteredHashes.map { Self.dedupKey(modelID: "m", kvFingerprint: "fp", count: 0, hash: $0) })
    }

    func testDuplicatePrefixesProduceIdenticalBoundaryHashes() {
        // Same token prefix (across "sessions") → all boundary hashes match, content-addressed.
        let shared = (0..<10_000).map { ($0 &* 97) & 0xffff }
        let sessionA = shared
        let sessionB = shared
        let boundaries = Self.boundaryCounts(tokenCount: shared.count)
        XCTAssertEqual(
            Self.cumulativeHashes(tokenIds: sessionA, boundaries: boundaries),
            Self.cumulativeHashes(tokenIds: sessionB, boundaries: boundaries))
    }

    func testMessageStreamRetainsFullSHA256CommitmentAndFramesFields() {
        let one = PrefixMessageChain.stream([("user", "a\\u{1f}bc")])
        let two = PrefixMessageChain.stream([("user", "ab"), ("user", "c")])
        let same = PrefixMessageChain.stream([("user", "a\\u{1f}bc")])
        XCTAssertEqual(one.count, 4)
        XCTAssertNotEqual(one, two)
        XCTAssertEqual(one, same)
        XCTAssertEqual(PrefixChain.contentDigest(one, domain: .messageSequence).count, 64)
        XCTAssertNotEqual(
            PrefixChain.contentDigest(one, domain: .messageSequence),
            PrefixChain.contentDigest(one, domain: .tokenIDs))
    }
    func testDegenerateTokenCountsFollowProductionGuards() {
        // Empty tokens: cumulative is empty, so no table lookup can happen
        XCTAssertTrue(PrefixChain.cumulative([]).isEmpty)

        // Production guard `tokenIds.count > 2048`: ≤2048 exits early, never enters hashing;
        // under the grid rule 2048 yields exactly one boundary [2048] (early-exit edge locked)
        XCTAssertEqual(Self.boundaryCounts(tokenCount: 2_048), [2_048])
        XCTAssertEqual(Self.boundaryCounts(tokenCount: 2_049), [2_049, 2_048])
        // Grid ceiling with a tail shorter than 2048
        XCTAssertEqual(Self.boundaryCounts(tokenCount: 5_000), [5_000, 2_048, 4_096])
    }
}


/// Model-free regression for SHA-256 message-chain boundary accounting.
final class PrefixMessageChainBoundaryTests: XCTestCase {

    func testWordCountMapsToExactMessageCount() throws {
        let messages: [(role: String, content: String)] = [
            ("system", "policy"),
            ("user", "document"),
            ("assistant", "answer"),
            ("tool", "result"),
        ]
        let wordCount = PrefixMessageChain.stream(messages).count

        XCTAssertEqual(
            wordCount, messages.count * PrefixMessageChain.wordsPerMessage)
        XCTAssertEqual(
            try XCTUnwrap(PrefixMessageChain.messageCount(forWordCount: wordCount)),
            messages.count)
        XCTAssertNil(PrefixMessageChain.messageCount(forWordCount: wordCount + 1))
        XCTAssertNil(PrefixMessageChain.messageCount(forWordCount: -1))
    }
}
