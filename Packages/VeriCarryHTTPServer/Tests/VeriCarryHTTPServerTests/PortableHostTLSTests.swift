#if canImport(COpenSSL) || canImport(CSChannel)
import Foundation
import XCTest
#if canImport(Glibc)
import Glibc
#endif
import LOCALBCore
import VeriCarryInferenceHost
import VeriCarryPlatformSockets
@testable import VeriCarryHTTPServer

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

        let port = try TLSTestClient.reservePort()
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
        let health = try TLSTestClient.httpGet(port: UInt16(port), path: "/health")
        XCTAssertTrue(health.response.hasPrefix("HTTP/1.1 200"), health.response)
        XCTAssertTrue(health.body.contains("\"status\":\"ok\""), health.body)

        // The certificate on the wire is the one the store made — not a
        // self-signed pair invented at start(). This is the property a pairing
        // credential's pin depends on.
        XCTAssertEqual(health.spkiSHA256Hex.lowercased(), identity.spkiSHA256Hex.lowercased())

        // And the protected route is still refused: secure mode without a
        // configured pairing authority fails closed, over TLS as over plaintext.
        let models = try TLSTestClient.httpGet(port: UInt16(port), path: "/v1/models")
        XCTAssertTrue(models.response.hasPrefix("HTTP/1.1 503"), models.response)
        XCTAssertTrue(
            models.body.contains("LOCALB request authorization is not configured"),
            models.body)
    }

    /// The other half of the matrix: secure mode with no identity refuses to
    /// start rather than serving the port unencrypted.
    func testSecureModeWithoutIdentityRefusesToStart() throws {
        let port = try TLSTestClient.reservePort()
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
}

#endif
