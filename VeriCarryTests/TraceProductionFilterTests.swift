import XCTest

@testable import VeriCarry

/// Production log policy: keep only prefill and performance readings (owner 2026-12-03 21:2x).
///
/// These assertions lock **classification**, not format: any new mechanism log under `[MLX]` that
/// does not start with `prefill`/`session=` cannot reach production — a prefix table
/// maintains this rule, so something must watch beside it.
final class TraceProductionFilterTests: XCTestCase {
    func testKeepsPrefillAndPerfReadings() {
        let kept = [
            "[MLX] prefill 17408/17408",
            "[MLX] prefillStep=2048 est=248 rough=248 source=bytes4 reuse=false",
            "[MLX] session=51c59c/main messages=3 exec=2ec1fa history=4 delta=1 "
                + "reuse=false ttft=19985ms cacheHitTokens=0 cacheEff=0.00 mode=cold "
                + "promptTokens=17408 promptTime=19.9s tps=45.3 stop=complete "
                + "genTokens=156 maxTokens=4096",
            "[MEM] turn:turn mode=off active=19015MB cache=0MB peak=20649MB "
                + "footprint=19666MB swapUsed=4498MB",
            "[PERF] prepare id=abc messages=3 12ms",
            "[DIGEST_BUDGET] head=900 tail=240 total=1200 line=160 "
                + "builtin=900/240/1200/160 clamped=0",
        ]
        for line in kept {
            XCTAssertTrue(RuntimeTraceLogger.keepsInProduction(line), "应保留：\(line)")
        }
    }

    func testHidesMechanismLogs() {
        let dropped = [
            "[PROTOCOL] negotiate wire=chat",
            "[DIGEST_PREFIX] r=ddff36f3 replaced=3",
            "[ELEMENT_PREFIX] span=12",
            "[LEG_PREFIX] leg=2",
            "[MLX] memPoolPurge reason=swap_pressure entries=0",
            "[MLX] rejectedToolCall reason=undeclared_tool tool=update_plan",
            "[MLX] session LRU evicted=2",
            "[BUDGET] r=ddff36f3 verdict=insufficient_samples",
            "[IS_PHASE] scope=abc resolve=12ms",
            "[LC] r=abc state=running",
            "[FAILURE_AUDIT] wire=chat execution=abc",
            "[ADMIT] bucket=cold",
        ]
        for line in dropped {
            XCTAssertFalse(RuntimeTraceLogger.keepsInProduction(line), "应隐藏：\(line)")
        }
    }
}
