import XCTest

@testable import SimiGoPlatformSockets

final class PlatformSocketsTests: XCTestCase {
    func testEphemeralLoopbackPortCanBeReleasedAndReused() throws {
        let first = try PlatformSockets.listen(port: 0)
        let port = try XCTUnwrap(PlatformSockets.port(of: first))
        XCTAssertGreaterThan(port, 0)
        XCTAssertLessThanOrEqual(port, 65535)
        XCTAssertThrowsError(try PlatformSockets.listen(port: port))
        PlatformSockets.close(first)

        let second = try PlatformSockets.listen(port: port)
        defer { PlatformSockets.close(second) }
        XCTAssertEqual(PlatformSockets.port(of: second), port)
    }
}
