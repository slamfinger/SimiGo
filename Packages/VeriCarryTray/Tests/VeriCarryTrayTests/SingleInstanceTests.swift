import Foundation
import XCTest
@testable import VeriCarryTray

/// The tray's one-per-session gate: a login-time start and a hand launch
/// cannot stack two icons or race to spawn the host.
final class SingleInstanceTests: XCTestCase {
    func testSecondAcquireReportsAlreadyRunning() {
        #if os(Windows)
        XCTAssertEqual(SingleInstance.acquire(), .acquired)
        XCTAssertEqual(SingleInstance.acquire(), .alreadyRunning)
        #else
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-single-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = ["VERICARRY_HOME": root.path]
        XCTAssertEqual(SingleInstance.acquire(environment: environment), .acquired)
        XCTAssertEqual(SingleInstance.acquire(environment: environment), .alreadyRunning)
        #endif
    }

    #if !os(Windows)
    func testUnwritableManagedRootReportsALockFailure() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-single-\(UUID().uuidString)")
        try Data().write(to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        guard case .failed = SingleInstance.acquire(
            environment: ["VERICARRY_HOME": root.path])
        else {
            return XCTFail("a file at the managed root must fail the lock, not acquire it")
        }
    }
    #endif
}
