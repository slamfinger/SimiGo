import Foundation
import XCTest
#if canImport(COpenSSL) || canImport(CSChannel)
#if canImport(COpenSSL)
import COpenSSL
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
#endif
#if canImport(CSChannel)
import CSChannel
import WinSDK
import LOCALBCore
#endif

@testable import VeriCarrySocketTransport
import VeriCarryPlatformSockets

/// A real handshake, a real record, a real echo.
///
/// The listener is the production `SocketWireListener` with TLS; the client is
/// written against the same OpenSSL the listener uses, because the point is to
/// prove the two ends agree on the bytes, not to exercise a client library.
/// Self-signed identity is generated here with the C API: no fixtures on disk,
/// nothing to leak, and the certificate is valid for the second it is needed.
final class SocketTLSTests: XCTestCase {
    func testHandshakeAndEchoOverTLS() throws {
        let identity = try Self.makeIdentity()
        let context = try PlatformTLSContext(
            certificateDER: identity.certificate, keyDER: identity.key)

        let port = Self.freePort()
        let listener = try SocketWireListener(
            bindHost: "127.0.0.1", port: port, tls: context)
        let served = expectation(description: "echo served")
        listener.setNewConnectionHandler { connection in
            connection.receive(minimum: 5, maximum: 5) { data, _, error in
                guard let data, data.count == 5, error == nil else {
                    served.fulfill()
                    return
                }
                connection.send(data, isComplete: true) { _ in served.fulfill() }
            }
        }
        listener.start(queue: .global())
        defer { listener.cancel() }

        let reply = try Self.tlsClient(port: port, sending: Array("hello".utf8))
        XCTAssertEqual(String(decoding: reply, as: UTF8.self), "hello")
        wait(for: [served], timeout: 10)
    }

    /// The shell's health probe: a LAN-mode host speaks TLS on loopback too,
    /// so a plaintext GET cannot tell whether it is up.
    func testHealthProbeAnswersOverTLS() throws {
        let identity = try Self.makeIdentity()
        let context = try PlatformTLSContext(
            certificateDER: identity.certificate, keyDER: identity.key)

        let port = Self.freePort()
        let listener = try SocketWireListener(
            bindHost: "127.0.0.1", port: port, tls: context)
        let served = expectation(description: "health served")
        listener.setNewConnectionHandler { connection in
            connection.receive(minimum: 1, maximum: 1024) { data, _, error in
                guard let data, !data.isEmpty, error == nil else {
                    served.fulfill()
                    return
                }
                let response = Data((
                    "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n"
                        + "Connection: close\r\n\r\nok").utf8)
                connection.send(response, isComplete: true) { _ in served.fulfill() }
            }
        }
        listener.start(queue: .global())
        defer { listener.cancel() }

        XCTAssertTrue(PlatformTLSHealthProbe.healthy(port: port))
        wait(for: [served], timeout: 10)
        XCTAssertFalse(PlatformTLSHealthProbe.healthy(port: Self.freePort()))
    }

    // MARK: - Client

    private enum ClientError: Error {
        case socket, connect, context, handshake(String), write, read
    }

    private static func tlsClient(port: UInt16, sending payload: [UInt8]) throws -> [UInt8] {
        #if canImport(COpenSSL)
        // glibc types the socket type as `__socket_type`, Darwin as an Int32.
        #if canImport(Glibc)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = Int32(SOCK_STREAM)
        #endif
        let fd = socket(AF_INET, streamType, 0)
        guard fd >= 0 else { throw ClientError.socket }
        defer { close(fd) }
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

        guard let ctx = SSL_CTX_new(TLS_client_method()) else { throw ClientError.context }
        defer { SSL_CTX_free(ctx) }
        // The listener's identity is self-signed; this test pins nothing and
        // only asks that the two sides complete a handshake.
        SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, nil)
        guard let ssl = SSL_new(ctx) else { throw ClientError.context }
        defer {
            _ = SSL_shutdown(ssl)
            SSL_free(ssl)
        }
        guard SSL_set_fd(ssl, fd) == 1 else { throw ClientError.context }
        guard SSL_connect(ssl) == 1 else {
            throw ClientError.handshake("SSL_connect \(SSL_get_error(ssl, 0))")
        }
        var sent = 0
        while sent < payload.count {
            let wrote = payload.withUnsafeBytes { raw -> Int32 in
                SSL_write(ssl, raw.baseAddress!.advanced(by: sent), Int32(payload.count - sent))
            }
            guard wrote > 0 else { throw ClientError.write }
            sent += Int(wrote)
        }
        let replyCount = payload.count
        var reply = [UInt8](repeating: 0, count: replyCount)
        var got = 0
        while got < replyCount {
            let offset = got
            let read = reply.withUnsafeMutableBytes { raw -> Int32 in
                SSL_read(ssl, raw.baseAddress!.advanced(by: offset), Int32(replyCount - offset))
            }
            guard read > 0 else { throw ClientError.read }
            got += Int(read)
        }
        return reply
        #elseif canImport(CSChannel)
        let fd = WinSDK.socket(AF_INET, Int32(SOCK_STREAM), 0)
        guard fd != Socket.max else { throw ClientError.socket }
        defer { PlatformSockets.close(fd) }
        var address = sockaddr_in()
        address.sin_family = u_short(AF_INET)
        address.sin_port = port.bigEndian
        // Network order: 127.0.0.1 is 0x7f000001 as a host-order value.
        address.sin_addr.S_un.S_addr = UInt32(0x7f00_0001).bigEndian
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                WinSDK.connect(fd, $0, Int32(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw ClientError.connect }

        var error = [CChar](repeating: 0, count: 256)
        guard let session = vericarry_schannel_connect(UInt(fd), &error, error.count) else {
            throw ClientError.handshake(String(cString: error))
        }
        defer { vericarry_schannel_session_close(session) }

        let wrote = payload.withUnsafeBufferPointer { raw in
            vericarry_schannel_session_write(
                session, raw.baseAddress, raw.count, &error, error.count)
        }
        guard wrote == 0 else { throw ClientError.write }

        var reply = [UInt8](repeating: 0, count: payload.count)
        var got = 0
        while got < payload.count {
            let read = Int(reply.withUnsafeMutableBufferPointer { raw in
                vericarry_schannel_session_read(
                    session, raw.baseAddress?.advanced(by: got),
                    raw.count - got, &error, error.count)
            })
            guard read > 0 else { throw ClientError.read }
            got += read
        }
        return reply
        #endif
    }

    // MARK: - Identity

    private static func makeIdentity() throws -> (certificate: [UInt8], key: [UInt8]) {
        #if canImport(COpenSSL)
        return try makeOpenSSLIdentity()
        #elseif canImport(CSChannel)
        // Windows has no OpenSSL C API here; the same store the host uses
        // generates the P-256 identity, and its files stay in a temp root.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("socket-tls-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let handle = try LOCALBTransportIdentityStore(rootDirectory: root).loadOrCreate()
        return (handle.certificateDER, handle.privateKeyPKCS8DER)
        #endif
    }

    #if canImport(COpenSSL)
    /// A P-256 self-signed certificate, built through the C API rather than a
    /// fixture on disk. Every call here is a function, not a macro: OpenSSL
    /// macros (`EVP_EC_gen`, `X509_get_notBefore`, `OPENSSL_free`,
    /// `MBSTRING_ASC`) are not imported into Swift, so the equivalents are
    /// `EC_KEY_*`, the `X509_getm_*` accessors, `CRYPTO_free`, and the plain
    /// `MBSTRING_FLAG | 1` value.
    private static func makeOpenSSLIdentity() throws -> (certificate: [UInt8], key: [UInt8]) {
        guard let pkey = EVP_PKEY_new() else { throw ClientError.context }
        defer { EVP_PKEY_free(pkey) }
        guard let ecKey = EC_KEY_new_by_curve_name(NID_X9_62_prime256v1) else {
            throw ClientError.context
        }
        defer { EC_KEY_free(ecKey) }
        guard EC_KEY_generate_key(ecKey) == 1 else { throw ClientError.context }
        guard EVP_PKEY_set1_EC_KEY(pkey, ecKey) == 1 else { throw ClientError.context }

        guard let certificate = X509_new() else { throw ClientError.context }
        defer { X509_free(certificate) }
        X509_set_version(certificate, 2)
        ASN1_INTEGER_set(X509_get_serialNumber(certificate), 1)
        X509_gmtime_adj(X509_getm_notBefore(certificate), 0)
        X509_gmtime_adj(X509_getm_notAfter(certificate), 3600)
        guard X509_set_pubkey(certificate, pkey) == 1 else { throw ClientError.context }
        guard let name = X509_get_subject_name(certificate) else { throw ClientError.context }
        let mbstringASC: Int32 = 0x1000 | 1  // MBSTRING_FLAG | 1
        _ = "VeriCarry socket TLS test".withCString { text in
            X509_NAME_add_entry_by_txt(
                name, "CN", mbstringASC,
                UnsafeRawPointer(text).assumingMemoryBound(to: UInt8.self), -1, -1, 0)
        }
        X509_set_issuer_name(certificate, name)
        guard X509_sign(certificate, pkey, EVP_sha256()) > 0 else {
            throw ClientError.context
        }

        var certPointer: UnsafeMutablePointer<UInt8>?
        let certLength = i2d_X509(certificate, &certPointer)
        guard certLength > 0, let certPointer else { throw ClientError.context }
        defer { CRYPTO_free(certPointer, nil, 0) }
        let certificateDER = Array(
            UnsafeBufferPointer(start: certPointer, count: Int(certLength)))

        var keyPointer: UnsafeMutablePointer<UInt8>?
        let keyLength = i2d_PrivateKey(pkey, &keyPointer)
        guard keyLength > 0, let keyPointer else { throw ClientError.context }
        defer { CRYPTO_free(keyPointer, nil, 0) }
        let keyDER = Array(UnsafeBufferPointer(start: keyPointer, count: Int(keyLength)))
        return (certificateDER, keyDER)
    }
    #endif

    private static func freePort() -> UInt16 {
        let descriptor = try! PlatformSockets.listen(port: 0)
        defer { PlatformSockets.close(descriptor) }
        return PlatformSockets.port(of: descriptor) ?? 0
    }
}

#endif
