import XCTest
@testable import VeriCarrySocketTransport

/// The fallback TLS refusal (a build that links neither OpenSSL nor SChannel)
/// is a message an operator reads, so its text has to point somewhere instead
/// of saying only "not supported".
final class SocketTransportErrorTests: XCTestCase {
    func testTLSUnsupportedPointsAtThePortabilityMap() throws {
        let message = try XCTUnwrap(SocketTransportError.tlsUnsupported.errorDescription)
        XCTAssertTrue(message.contains("PORTABILITY.md"), message)
    }
}
