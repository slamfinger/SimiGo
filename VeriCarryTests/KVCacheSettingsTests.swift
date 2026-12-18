import XCTest
@testable import VeriCarry

final class KVCacheSettingsTests: XCTestCase {
    func testNilSettingsMapToNilConfiguration() throws {
        XCTAssertNil(try NativeMLX.makeKVCacheConfig(nil))
    }

    func testAffinePresetsMapToOfficialStrategies() throws {
        let fourBit = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "affine4"))
        XCTAssertEqual(fourBit?.strategy, .affine(.fourBit))

        let eightBit = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "affine8"))
        XCTAssertEqual(eightBit?.strategy, .affine(.eightBit))
    }

    func testTurboPresetsMapToOfficialStrategies() throws {
        let quality = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "turboQuality"))
        XCTAssertEqual(quality?.strategy, .turboQuant(.qualityFirst))

        let balanced = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "turboBalanced"))
        XCTAssertEqual(balanced?.strategy, .turboQuant(.balanced))

        let memory = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "turboMemory"))
        XCTAssertEqual(memory?.strategy, .turboQuant(.memoryFirst))
    }

    func testFullPrecisionIsTheDefaultStrategy() throws {
        let none = try NativeMLX.makeKVCacheConfig(KVCacheSettings())
        XCTAssertEqual(none?.strategy, .fullPrecision)

        let explicit = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "fullPrecision"))
        XCTAssertEqual(explicit?.strategy, .fullPrecision)
    }

    func testCapacityMappingUsesOfficialDefaults() throws {
        let config = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "affine4", maxTokens: 8192))
        XCTAssertEqual(config?.capacity?.maxTokens, 8192)
        XCTAssertEqual(config?.capacity?.preservedPrefixTokens, 4)

        let custom = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(maxTokens: 4096, preservedPrefixTokens: 8))
        XCTAssertEqual(custom?.capacity?.maxTokens, 4096)
        XCTAssertEqual(custom?.capacity?.preservedPrefixTokens, 8)
    }

    func testUnknownStrategyFailsFast() {
        XCTAssertThrowsError(try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "aggressive")))
    }

    func testPreservedPrefixRequiresCapacity() {
        XCTAssertThrowsError(try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(preservedPrefixTokens: 8)))
    }

    func testModelConfigDecodesOptionalKVCache() throws {
        // ModelConfig's synthesized decode requires all non-optional keys; verify by round-trip:
        let withoutKV = try JSONDecoder().decode(
            ModelConfig.self, from: try JSONEncoder().encode(ModelConfig()))
        XCTAssertNil(withoutKV.kvCache)

        var withKV = ModelConfig()
        withKV.kvCache = KVCacheSettings(strategy: "affine4", maxTokens: 8192)
        let decoded = try JSONDecoder().decode(
            ModelConfig.self, from: try JSONEncoder().encode(withKV))
        XCTAssertEqual(
            decoded.kvCache, KVCacheSettings(strategy: "affine4", maxTokens: 8192))
    }

    func testToolSchemaFingerprintIgnoresObjectKeyOrder() throws {
        let first = try JSONDecoder().decode(
            JSONValue.self,
            from: Data(#"{"type":"function","function":{"name":"lookup","parameters":{"type":"object"}}}"#.utf8))
        let reordered = try JSONDecoder().decode(
            JSONValue.self,
            from: Data(#"{"function":{"parameters":{"type":"object"},"name":"lookup"},"type":"function"}"#.utf8))
        XCTAssertEqual(
            NativeMLX.toolSchemaFingerprint([first]),
            NativeMLX.toolSchemaFingerprint([reordered]))
    }

    func testInterruptedGenerationDoesNotRetainAStaleToolSchemaProof() {
        let previous = "schema-a"
        let attempted = "schema-b"
        let afterInterruptedAttempt = NativeMLX.toolSchemaFPAfterGenAttempt(
            currentFingerprint: attempted, completed: false)
        XCTAssertNil(afterInterruptedAttempt)
        XCTAssertNotEqual(afterInterruptedAttempt, previous)
    }

    func testCompletedGenerationCommitsTheCurrentToolSchemaProof() {
        XCTAssertEqual(
            NativeMLX.toolSchemaFPAfterGenAttempt(
                currentFingerprint: "schema-b", completed: true),
            "schema-b")
    }

    func testToolSchemaFingerprintChangesWhenDeclarationChanges() throws {
        let original = try JSONDecoder().decode(
            JSONValue.self,
            from: Data(#"{"name":"lookup","parameters":{"type":"object"}}"#.utf8))
        let changed = try JSONDecoder().decode(
            JSONValue.self,
            from: Data(#"{"name":"lookup","parameters":{"type":"string"}}"#.utf8))
        XCTAssertNotEqual(
            NativeMLX.toolSchemaFingerprint([original]),
            NativeMLX.toolSchemaFingerprint([changed]))
    }

    func testPrefillStepFollowsTheTurnsWorkNotSessionDepth() {
        // The ladder is frozen; what changed is its input. Warm deltas on a deep
        // session stay at 2048; only a one-shot chunk downshifts.
        XCTAssertEqual(RuntimeTuning.prefillStepSize(prefillTokens: 1_404), 2048)
        XCTAssertEqual(RuntimeTuning.prefillStepSize(prefillTokens: 34_360), 2048)
        XCTAssertEqual(RuntimeTuning.prefillStepSize(prefillTokens: 66_200), 1024)
        XCTAssertEqual(RuntimeTuning.prefillStepSize(prefillTokens: 121_000), 512)
    }

    func testPrefillWorkIsTokenizedOnlyWhenBytesCouldCrossATier() {
        // 64k CJK tokens is ~192k bytes, so bytes/4 alone would say 48k and keep
        // 2048 where the ladder wants 1024.
        XCTAssertTrue(NativeMLX.shouldTokenizePrefillWork(
            roughPrefillTokens: 48_000,
            maximumPrefillTokens: 192_000))
        XCTAssertFalse(NativeMLX.shouldTokenizePrefillWork(
            roughPrefillTokens: 10_000,
            maximumPrefillTokens: 40_000))
    }

}
