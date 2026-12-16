import XCTest

@testable import VeriCarryPlatformSockets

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

extension PlatformSocketsTests {
    /// The bind host is parsed here, not by a resolver, so the four octets are
    /// this file's contract: anything the parser accepts is what gets bound.
    func testIPv4LiteralIsStrictDottedQuad() {
        XCTAssertEqual(PlatformSockets.ipv4Literal("127.0.0.1"), 0x7F00_0001)
        XCTAssertEqual(PlatformSockets.ipv4Literal("0.0.0.0"), 0)
        XCTAssertEqual(PlatformSockets.ipv4Literal("255.255.255.255"), 0xFFFF_FFFF)
        XCTAssertEqual(PlatformSockets.ipv4Literal("192.168.1.10"), 0xC0A8_010A)

        for rejected in [
            "", "localhost", "example.com", "1.2.3", "1.2.3.4.5",
            "256.0.0.1", "1.2.3.-1", "0x7f.0.0.1", " 127.0.0.1",
            "127.0.0.1 ", "01.2.3.4", "1..3.4", "::1", "1.2.3.4/8",
        ] {
            XCTAssertNil(PlatformSockets.ipv4Literal(rejected), "accepted \(rejected)")
        }
    }

    /// Binding a name is refused rather than resolved: a listener's identity
    /// must not depend on what DNS answered this second.
    func testListenRefusesANameAndAcceptsALiteral() throws {
        XCTAssertThrowsError(try PlatformSockets.listen(host: "example.com", port: 0))
        let socket = try PlatformSockets.listen(host: "127.0.0.1", port: 0)
        defer { PlatformSockets.close(socket) }
        let port = try XCTUnwrap(PlatformSockets.port(of: socket))
        XCTAssertGreaterThan(port, 0)
    }
}
