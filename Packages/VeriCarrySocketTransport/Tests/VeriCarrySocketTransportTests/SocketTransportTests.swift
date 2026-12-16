import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import VeriCarryPlatformSockets
@testable import VeriCarrySocketTransport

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

    /// Binding is not serving: the accept loop and a connection's receive and
    /// send must carry bytes on every lane, not only where the app builds.
    func testListenerServesOneRequest() async throws {
        let reservation = try PlatformSockets.listen(port: 0)
        let port = try XCTUnwrap(PlatformSockets.port(of: reservation))
        PlatformSockets.close(reservation)

        let queue = DispatchQueue(label: "test.socket.listener")
        let listener = try SocketWireListener(bindHost: "127.0.0.1", port: port)
        listener.setNewConnectionHandler { connection in
            // Answer once the request head has arrived: closing with the
            // client's bytes still unread resets the connection before it
            // can read the reply.
            @Sendable func reply(after head: Data) {
                connection.receive(minimum: 1, maximum: 64 * 1024) { data, isComplete, error in
                    let received = head + (data ?? Data())
                    if error != nil || isComplete
                        || received.range(of: Data("\r\n\r\n".utf8)) != nil {
                        connection.send(Self.reply, isComplete: true) { _ in
                            connection.cancel()
                        }
                    } else {
                        reply(after: received)
                    }
                }
            }
            connection.start(queue: queue)
            reply(after: Data())
        }
        listener.start(queue: queue)
        defer { listener.cancel() }

        let (body, response) = try await URLSession.shared.data(
            from: URL(string: "http://127.0.0.1:\(port)/")!
        )
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "socket")
    }

    private static let reply = Data(
        "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nsocket".utf8)
}
