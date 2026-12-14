import Foundation

#if canImport(COpenSSL)
import COpenSSL
#if canImport(SimiGoPlatformSockets)
import SimiGoPlatformSockets
#endif

/// TLS for the socket listener, terminated by the platform's own OpenSSL.
///
/// Why the OS library and not a vendored one: this file exists so that the LAN
/// listener can offer the same boundary macOS offers — self-signed identity,
/// certificate pinning, client authentication left to LOCALB's challenge — and
/// the code doing the cryptography should be the one the OS patches. Vendoring
/// BoringSSL would add a build system and a CVE stream of our own for the same
/// bytes on the wire.
///
/// Scope: TLS 1.2+, one certificate, no client certificates at this layer (the
/// LOCALB challenge is the identity), no renegotiation, no session resumption
/// knobs. Anything a caller might want to tune is deliberately absent until
/// something needs it.
public final class PlatformTLSContext {
    let context: OpaquePointer

    /// TLS 1.2 is `0x0303`, and `SSL_CTRL_SET_MIN_PROTO_VERSION` is `123`.
    /// Both are macros in C, and macros are not imported into Swift — these two
    /// numbers are the whole of what that costs.
    private static let tls12Version: Int = 0x0303
    private static let setMinProtoVersionControl: Int32 = 123
    /// `SSL_CTRL_OPTIONS` is 32, and `SSL_OP_NO_RENEGOTIATION` is
    /// `0x4000_0000` (OpenSSL 1.1.1+). `SSL_CTX_set_options` is a macro over
    /// exactly this `SSL_CTX_ctrl` call, so it is written out here.
    private static let optionsControl: Int32 = 32
    private static let noRenegotiationOption: Int = 0x4000_0000

    public init(certificateDER: [UInt8], keyDER: [UInt8]) throws {
        ERR_clear_error()
        guard let context = SSL_CTX_new(TLS_server_method()) else {
            throw SocketTransportError.listenFailed("SSL_CTX_new failed")
        }
        self.context = context
        _ = SSL_CTX_ctrl(
            context, Self.setMinProtoVersionControl, Self.tls12Version, nil)
        // The peer is identified by the LOCALB challenge, not by a client
        // certificate, so the handshake does not ask for one.
        SSL_CTX_set_verify(context, SSL_VERIFY_NONE, nil)
        // No renegotiation: a second handshake on an established connection is
        // not something this listener has a use for.
        _ = SSL_CTX_ctrl(
            context, Self.optionsControl, Self.noRenegotiationOption, nil)

        guard let certificate = Self.certificate(from: certificateDER) else {
            SSL_CTX_free(context)
            throw SocketTransportError.listenFailed("certificate is not a DER X.509 certificate")
        }
        defer { X509_free(certificate) }
        guard SSL_CTX_use_certificate(context, certificate) == 1 else {
            SSL_CTX_free(context)
            throw SocketTransportError.listenFailed("SSL_CTX_use_certificate failed")
        }
        guard let key = Self.privateKey(from: keyDER) else {
            SSL_CTX_free(context)
            throw SocketTransportError.listenFailed("key is not a DER private key")
        }
        defer { EVP_PKEY_free(key) }
        guard SSL_CTX_use_PrivateKey(context, key) == 1 else {
            SSL_CTX_free(context)
            throw SocketTransportError.listenFailed("SSL_CTX_use_PrivateKey failed")
        }
        guard SSL_CTX_check_private_key(context) == 1 else {
            SSL_CTX_free(context)
            throw SocketTransportError.listenFailed("certificate and key do not belong together")
        }
    }

    deinit { SSL_CTX_free(context) }

    /// One handshake on one accepted socket, run by the caller on its own queue.
    public func makeSession(fd: Int32) throws -> PlatformTLSSession {
        try PlatformTLSSession(context: context, fd: fd)
    }

    private static func certificate(from der: [UInt8]) -> OpaquePointer? {
        let bytes = der
        return bytes.withUnsafeBufferPointer { buffer -> OpaquePointer? in
            var cursor: UnsafePointer<UInt8>? = buffer.baseAddress
            return d2i_X509(nil, &cursor, buffer.count)
        }
    }

    private static func privateKey(from der: [UInt8]) -> OpaquePointer? {
        let bytes = der
        return bytes.withUnsafeBufferPointer { buffer -> OpaquePointer? in
            var cursor: UnsafePointer<UInt8>? = buffer.baseAddress
            return d2i_AutoPrivateKey(nil, &cursor, buffer.count)
        }
    }
}

/// A connected, handshaken TLS session over a socket the listener accepted.
public final class PlatformTLSSession: @unchecked Sendable {
    let session: OpaquePointer
    let fd: Int32
    private let lock = NSLock()
    private var closed = false

    init(context: OpaquePointer, fd: Int32) throws {
        ERR_clear_error()
        guard let session = SSL_new(context) else {
            throw SocketTransportError.listenFailed("SSL_new failed")
        }
        self.session = session
        self.fd = fd
        guard SSL_set_fd(session, fd) == 1 else {
            SSL_free(session)
            throw SocketTransportError.listenFailed("SSL_set_fd failed")
        }
        // A peer that never finishes its handshake must not hold this thread
        // for the life of the process; the read timeout covers the handshake
        // and is cleared once the session is up.
        Self.setReceiveTimeout(fd, seconds: 15)
        let result = SSL_accept(session)
        Self.setReceiveTimeout(fd, seconds: 0)
        guard result == 1 else {
            let code = SSL_get_error(session, result)
            SSL_free(session)
            throw SocketTransportError.listenFailed("TLS handshake failed (\(code))")
        }
    }

    deinit { SSL_free(session) }

    /// `nil` is "this session is done": either the peer closed it or the
    /// transport failed. `0` is never returned separately — a TLS close is a
    /// close, and the wire layer above treats both the same way.
    public func read(into buffer: inout [UInt8], maximum: Int) -> Int? {
        guard maximum > 0 else { return 0 }
        var chunk = [UInt8](repeating: 0, count: maximum)
        let count = chunk.withUnsafeMutableBytes { raw -> Int32 in
            ERR_clear_error()
            return SSL_read(session, raw.baseAddress, Int32(maximum))
        }
        if count <= 0 { return nil }
        buffer.append(contentsOf: chunk.prefix(Int(count)))
        return Int(count)
    }

    /// Writes everything or reports failure: a partial TLS record is not a
    /// state the wire layer above knows how to resume.
    public func write(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let base = bytes.baseAddress else { return true }
        var offset = 0
        while offset < bytes.count {
            ERR_clear_error()
            let sent = SSL_write(
                session, base.advanced(by: offset), Int32(bytes.count - offset))
            if sent <= 0 { return false }
            offset += Int(sent)
        }
        return true
    }

    public func close() {
        let shouldClose = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            return true
        }
        guard shouldClose else { return }
        // One `SSL_shutdown` sends close_notify without waiting for the peer's;
        // waiting would pin this thread to a peer that may never answer.
        _ = SSL_shutdown(session)
        PlatformSockets.shutdown(fd)
        PlatformSockets.close(fd)
    }

    private static func setReceiveTimeout(_ fd: Int32, seconds: Int) {
        #if canImport(Glibc)
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        _ = setsockopt(
            fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
            socklen_t(MemoryLayout<timeval>.size))
        #endif
    }
}

#endif
