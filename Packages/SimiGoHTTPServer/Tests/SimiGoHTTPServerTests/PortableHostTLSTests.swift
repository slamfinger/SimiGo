#if canImport(COpenSSL)
import Foundation
import XCTest
import COpenSSL
#if canImport(Glibc)
import Glibc
#endif
import LOCALBCore
import SimiGoInferenceHost
import SimiGoPlatformSockets
@testable import SimiGoHTTPServer

/// Secure mode as a non-Apple host runs it: the real `HTTPServer`, the real
/// socket listener, TLS terminated by the platform's OpenSSL, and a request
/// answered over it.
///
/// The socket-layer test (`SocketTLSTests`) proves the transport agrees on
/// bytes. This one proves the *product* path agrees: the identity that LOCALB
/// stores is the certificate the listener presents, the pin LOCALB pairs with
/// is the SPKI of what came back on the wire, and `/v1/models` is served
/// through the same handler the plaintext lane already covers.
final class PortableHostTLSTests: XCTestCase {
    func testSecureListenerAnswersOverTLSAndPresentsTheStoredIdentity() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tls-identity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let identity = try LOCALBTransportIdentityStore(rootDirectory: root).loadOrCreate()
        XCTAssertFalse(identity.certificateDER.isEmpty)
        XCTAssertFalse(identity.privateKeyPKCS8DER.isEmpty)

        let port = try Self.reservePort()
        let server = HTTPServer(
            port: port,
            modelId: "tls-test-model",
            bonjourEnabled: false,
            generateHandler: { _, _, _, _, _, _, _, onChunk, _, _ in
                onChunk("tls reply text")
                return GenerationResult(
                    text: "tls reply text", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage on this host")
            },
            deleteBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage on this host")
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true })
        server.listenerBackend = .socket
        server.configureLOCALBSecurityMode(.secure)
        server.configureLOCALBTransport(identity: identity)
        try server.start()
        defer { server.stop() }

        // `/health` is the one route the API/MCP identity boundary leaves open,
        // so a 200 here means the request really travelled: TLS accepted, HTTP
        // parsed, route dispatched, handler answered.
        let health = try Self.httpGet(port: UInt16(port), path: "/health")
        XCTAssertTrue(health.response.hasPrefix("HTTP/1.1 200"), health.response)
        XCTAssertTrue(health.body.contains("\"status\":\"ok\""), health.body)

        // The certificate on the wire is the one the store made — not a
        // self-signed pair invented at start(). This is the property a pairing
        // credential's pin depends on.
        XCTAssertEqual(health.spkiSHA256Hex.lowercased(), identity.spkiSHA256Hex.lowercased())

        // And the protected route is still refused: secure mode without a
        // configured pairing authority fails closed, over TLS as over plaintext.
        let models = try Self.httpGet(port: UInt16(port), path: "/v1/models")
        XCTAssertTrue(models.response.hasPrefix("HTTP/1.1 503"), models.response)
        XCTAssertTrue(
            models.body.contains("LOCALB request authorization is not configured"),
            models.body)
    }

    /// The other half of the matrix: secure mode with no identity refuses to
    /// start rather than serving the port unencrypted.
    func testSecureModeWithoutIdentityRefusesToStart() throws {
        let port = try Self.reservePort()
        let server = HTTPServer(
            port: port,
            modelId: "tls-test-model",
            bonjourEnabled: false,
            generateHandler: { _, _, _, _, _, _, _, onChunk, _, _ in
                onChunk("unused")
                return GenerationResult(text: "unused", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage on this host")
            },
            deleteBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage on this host")
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true })
        server.listenerBackend = .socket
        server.configureLOCALBSecurityMode(.secure)
        defer { server.stop() }

        XCTAssertThrowsError(try server.start())
    }

    // MARK: - Client

    private struct Exchange {
        let response: String
        let body: String
        /// SPKI digest of the peer certificate, lowercased hex.
        let spkiSHA256Hex: String
    }

    private enum ClientError: Error {
        case socket, connect, context, handshake(Int32), write
    }

    /// One HTTP/1.1 GET over a real TLS handshake, with `Connection: close` so
    /// the read ends at the peer's close rather than at a timeout.
    private static func httpGet(port: UInt16, path: String) throws -> Exchange {
        // glibc types the socket type as `__socket_type`, Darwin as an Int32.
        #if canImport(Glibc)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = Int32(SOCK_STREAM)
        #endif
        let fd = socket(AF_INET, streamType, 0)
        guard fd >= 0 else { throw ClientError.socket }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(
            fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
            socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = 0x0100_007f
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw ClientError.connect }

        guard let context = SSL_CTX_new(TLS_client_method()) else {
            throw ClientError.context
        }
        defer { SSL_CTX_free(context) }
        // The listener's identity is self-signed on purpose; the assertion that
        // matters is below, where the SPKI is compared with the stored pin.
        SSL_CTX_set_verify(context, SSL_VERIFY_NONE, nil)
        guard let session = SSL_new(context) else { throw ClientError.context }
        defer {
            _ = SSL_shutdown(session)
            SSL_free(session)
        }
        guard SSL_set_fd(session, fd) == 1 else { throw ClientError.context }
        let handshake = SSL_connect(session)
        guard handshake == 1 else {
            throw ClientError.handshake(SSL_get_error(session, handshake))
        }
        let spki = try spkiSHA256Hex(of: session)

        let request = "GET \(path) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(port)\r\n"
            + "Connection: close\r\n\r\n"
        let payload = Array(request.utf8)
        var sent = 0
        while sent < payload.count {
            let offset = sent
            let wrote = payload.withUnsafeBytes { raw -> Int32 in
                SSL_write(session, raw.baseAddress!.advanced(by: offset),
                          Int32(payload.count - offset))
            }
            guard wrote > 0 else { throw ClientError.write }
            sent += Int(wrote)
        }

        var received: [UInt8] = []
        let chunkSize = 16 * 1024
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let read = chunk.withUnsafeMutableBytes { raw -> Int32 in
                SSL_read(session, raw.baseAddress, Int32(chunkSize))
            }
            if read <= 0 { break }
            received.append(contentsOf: chunk.prefix(Int(read)))
            // The socket listener keeps the connection for the next request, so
            // "read until close" would sit in the receive timeout. Stop as soon
            // as a `Content-Length` body is complete; the timeout is the backstop.
            if Self.hasCompleteResponse(received) { break }
        }
        let text = String(decoding: received, as: UTF8.self)
        let body = text.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n")
        return Exchange(response: text, body: body, spkiSHA256Hex: spki)
    }

    /// Whether `received` already holds a whole `Content-Length` response.
    private static func hasCompleteResponse(_ received: [UInt8]) -> Bool {
        let text = String(decoding: received, as: UTF8.self)
        guard let headerEnd = text.range(of: "\r\n\r\n") else { return false }
        let headers = text[text.startIndex..<headerEnd.lowerBound]
        for line in headers.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].lowercased() == "content-length",
                  let length = Int(parts[1].trimmingCharacters(in: .whitespaces)) else {
                continue
            }
            let bodyStart = text.distance(from: text.startIndex, to: headerEnd.upperBound)
            return text.count >= bodyStart + length
        }
        return false
    }

    private static func spkiSHA256Hex(of session: OpaquePointer) throws -> String {
        guard let certificate = SSL_get1_peer_certificate(session) else {
            throw ClientError.context
        }
        defer { X509_free(certificate) }
        guard let publicKey = X509_get_pubkey(certificate) else {
            throw ClientError.context
        }
        defer { EVP_PKEY_free(publicKey) }
        var pointer: UnsafeMutablePointer<UInt8>?
        let length = i2d_PUBKEY(publicKey, &pointer)
        guard length > 0, let pointer else { throw ClientError.context }
        defer { CRYPTO_free(pointer, nil, 0) }
        var digest = [UInt8](repeating: 0, count: 32)
        _ = digest.withUnsafeMutableBytes { out in
            SHA256(pointer, Int(length), out.baseAddress)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func reservePort() throws -> Int {
        let reservation = try PlatformSockets.listen(port: 0)
        defer { PlatformSockets.close(reservation) }
        guard let port = PlatformSockets.port(of: reservation) else {
            throw XCTSkip("could not reserve a local port")
        }
        return Int(port)
    }
}

#endif
