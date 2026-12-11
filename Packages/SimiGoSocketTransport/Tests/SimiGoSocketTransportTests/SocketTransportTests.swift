import XCTest
@testable import SimiGoSocketTransport

final class SocketTransportTests: XCTestCase {
    /// The point of the slice: this file must bind and refuse a non-loopback
    /// host on every lane, not only where the app builds.
    func testListenerBindsLoopback() throws {
        let listener = try SocketWireListener(bindHost: "127.0.0.1", port: 0)
        if case .ready = listener.state {} else {
            XCTFail("listener is not ready after a bind: \(listener.state)")
        }
        listener.cancel()
        if case .cancelled = listener.state {} else {
            XCTFail("cancel left the listener in \(listener.state)")
        }
    }

    func testListenerRefusesNonLoopbackHost() {
        XCTAssertThrowsError(try SocketWireListener(bindHost: "0.0.0.0", port: 0))
    }
}
