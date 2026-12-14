import XCTest
@testable import SimiGoSocketTransport

/// The off-Apple TLS refusal is a message an operator reads, so its text has to
/// name the missing piece instead of "not supported".
final class SocketTransportErrorTests: XCTestCase {
    func testTLSUnsupportedSaysWhatIsMissingOnWindows() throws {
        let message = try XCTUnwrap(SocketTransportError.tlsUnsupported.errorDescription)
        #if os(Windows)
        XCTAssertTrue(message.contains("SChannel"), message)
        XCTAssertTrue(message.contains("SSPI"), message)
        #else
        XCTAssertFalse(message.isEmpty)
        #endif
    }
}
