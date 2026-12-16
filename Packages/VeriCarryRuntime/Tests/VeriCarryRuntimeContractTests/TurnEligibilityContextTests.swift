import XCTest
@testable import VeriCarryRuntimeContract

/// Pin the decision "bookkeeping requests do not assemble context".
///
/// It also pins the on-wire value: the client sends `internal`; renaming would invalidate every
/// marker already sent — a different change, not to be done in passing.
final class TurnEligibilityContextTests: XCTestCase {
    func testInternalBookkeepingSkipsContextAssembly() {
        XCTAssertTrue(ESISDatabase.ChatTurnEligibility.internalOperation.skipsContextAssembly)
    }

    func testOrdinaryConversationAssemblesContext() {
        XCTAssertFalse(ESISDatabase.ChatTurnEligibility.ordinary.skipsContextAssembly)
    }

    func testWireValueOfInternalStandingIsUnchanged() {
        XCTAssertEqual(ESISDatabase.ChatTurnEligibility.internalOperation.rawValue, "internal")
    }
}
