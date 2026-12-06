import XCTest
@testable import SimiGo

/// S3 acceptance (external review round 7 P1 concern): ConditionalRestoreConfiguration
/// defaults equal v1.5 production values, A/B switch paths match old semantics path by path,
/// snapshot frozen at construction (RuntimeTuning changes do not affect an existing snapshot).
final class ExecutionPolicyGateTests: XCTestCase {
    private func config(
        legacy: Bool = false, conditional: Bool = true, limit: Int = 8192
    ) -> ExecutionPolicy.ConditionalRestoreConfiguration {
        .init(legacyRollforwardEnabled: legacy,
              conditionalRestoreEnabled: conditional,
              restoreDeltaLimitTokens: limit)
    }

    private func toolMessage(_ chars: Int) -> [SimiGo.JSONValue] {
        [.object(["role": .string("tool"),
                  "content": .string(String(repeating: "x", count: chars))])]
    }

    func testDefaultConfigurationMatchesV15ProductionValues() {
        let c = ExecutionPolicy.ConditionalRestoreConfiguration()
        XCTAssertFalse(c.legacyRollforwardEnabled)
        XCTAssertTrue(c.conditionalRestoreEnabled)
        XCTAssertEqual(c.restoreDeltaLimitTokens, 8192)
    }

    func testGatePathEquivalenceWithLegacyFlags() {
        // legacy rf on → unconditional allow (skipDisabled does not even appear)
        XCTAssertEqual(ExecutionPolicy.conditionalRestoreGate(
            configuration: config(legacy: true, conditional: false),
            incoming: [], ledgerCount: 0), .allowed)
        // both off → skipDisabled (pure extend)
        XCTAssertEqual(ExecutionPolicy.conditionalRestoreGate(
            configuration: config(legacy: false, conditional: false),
            incoming: [], ledgerCount: 0), .skipDisabled)
        // conditional on + small delta (400 chars ≈107 tok) → allow
        XCTAssertEqual(ExecutionPolicy.conditionalRestoreGate(
            configuration: config(),
            incoming: toolMessage(400), ledgerCount: 0), .allowed)
        // conditional on + large delta (40k chars ≈10k tok > 8192) → deny and return the estimate
        if case .skipDeltaTooLarge(let estimate) = ExecutionPolicy.conditionalRestoreGate(
            configuration: config(), incoming: toolMessage(40_000), ledgerCount: 0) {
            XCTAssertGreaterThan(estimate, 8192)
        } else {
            XCTFail("expected skipDeltaTooLarge")
        }
    }

    func testSnapshotIsolationFromRuntimeTuningMutation() {
        // Snapshot frozen once: changing RuntimeTuning later leaves the frozen config unchanged.
        // restored value = pre-entry original, not hard-coded 8192 (review round 7 P2: global state
        // restore must reach the real pre-test value, else default changes pollute it)
        let original = RuntimeTuning.conditionalRestoreMaxDeltaTokens
        RuntimeTuning.conditionalRestoreMaxDeltaTokens = 1
        defer { RuntimeTuning.conditionalRestoreMaxDeltaTokens = original }
        let frozen = ExecutionPolicy.ConditionalRestoreConfiguration.current()
        XCTAssertEqual(frozen.restoreDeltaLimitTokens, 1)
        RuntimeTuning.conditionalRestoreMaxDeltaTokens = original
        // frozen still holds limit=1: small delta estimate >1 → deny (live value would be allowed)
        if case .skipDeltaTooLarge = ExecutionPolicy.conditionalRestoreGate(
            configuration: frozen,
            incoming: toolMessage(400), ledgerCount: 0) {
        } else {
            XCTFail("frozen 快照应保持 limit=1，不受活值恢复影响")
        }
        // Live path: same input through current() (restored to 8192) → allowed
        XCTAssertEqual(ExecutionPolicy.conditionalRestoreGate(
            configuration: .current(),
            incoming: toolMessage(400), ledgerCount: 0), .allowed)
    }
}
