import Foundation

#if canImport(VeriCarryPlatformSockets)
import VeriCarryPlatformSockets
#endif

#if canImport(COpenSSL)
import COpenSSL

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
    public func makeSession(fd: Socket) throws -> PlatformTLSSession {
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
    let fd: Socket
    private let lock = NSLock()
    private var closed = false

    init(context: OpaquePointer, fd: Socket) throws {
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

/// Loopback liveness probe for the shell: a host in LAN mode serves TLS on
/// every interface, so the tray's plaintext `/health` request no longer
/// reaches it. One handshake, one GET, a `200` status line.
public enum PlatformTLSHealthProbe {
    public static func healthy(port: UInt16) -> Bool {
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM), 0)
        #endif
        guard fd >= 0 else { return false }
        defer { PlatformSockets.close(fd) }

        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(
            fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
            socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(
            fd, SOL_SOCKET, SO_SNDTIMEO, &timeout,
            socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = 0x0100_007f  // 127.0.0.1
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return false }

        guard let context = SSL_CTX_new(TLS_client_method()) else { return false }
        defer { SSL_CTX_free(context) }
        // The host's identity is self-signed on purpose; a liveness probe is
        // not where a pin gets checked.
        SSL_CTX_set_verify(context, SSL_VERIFY_NONE, nil)
        guard let session = SSL_new(context) else { return false }
        defer {
            _ = SSL_shutdown(session)
            SSL_free(session)
        }
        guard SSL_set_fd(session, fd) == 1 else { return false }
        guard SSL_connect(session) == 1 else { return false }

        let request = "GET /health HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(port)\r\n"
            + "Connection: close\r\n\r\n"
        let payload = Array(request.utf8)
        var sent = 0
        while sent < payload.count {
            let wrote = payload.withUnsafeBytes { raw -> Int32 in
                SSL_write(
                    session, raw.baseAddress!.advanced(by: sent),
                    Int32(payload.count - sent))
            }
            guard wrote > 0 else { return false }
            sent += Int(wrote)
        }
        var buffer = [UInt8](repeating: 0, count: 64)
        let read = buffer.withUnsafeMutableBytes { raw -> Int32 in
            SSL_read(session, raw.baseAddress, Int32(raw.count))
        }
        guard read > 0 else { return false }
        let head = String(decoding: buffer.prefix(Int(read)), as: UTF8.self)
        return head.hasPrefix("HTTP/1.1 200") || head.hasPrefix("HTTP/1.0 200")
    }
}

#elseif canImport(CSChannel)
import CSChannel
import WinSDK

/// TLS for the socket listener on Windows, terminated in-process by SChannel.
///
/// Same boundary as the Linux OpenSSL path: one LOCALB-issued self-signed
/// certificate, client authentication left to the LOCALB challenge, TLS
/// terminated here rather than in a proxy. SChannel takes the server
/// credential in lsass, which needs a persisted key: the private key is
/// imported into the current user's KSP under a per-context name and deleted
/// when the context is destroyed.
public final class PlatformTLSContext {
    let context: OpaquePointer

    public init(certificateDER: [UInt8], keyDER: [UInt8]) throws {
        var error = [CChar](repeating: 0, count: 256)
        let created: OpaquePointer? = certificateDER.withUnsafeBufferPointer { cert in
            keyDER.withUnsafeBufferPointer { key in
                vericarry_schannel_context_create(
                    cert.baseAddress, cert.count,
                    key.baseAddress, key.count,
                    &error, error.count)
            }
        }
        guard let created else {
            throw SocketTransportError.listenFailed(
                "SChannel context: " + Self.message(error))
        }
        self.context = created
    }

    deinit { vericarry_schannel_context_destroy(context) }

    public func makeSession(fd: Socket) throws -> PlatformTLSSession {
        var error = [CChar](repeating: 0, count: 256)
        guard let session = vericarry_schannel_accept(
            context, UInt(fd), &error, error.count) else {
            throw SocketTransportError.listenFailed(
                "SChannel handshake: " + Self.message(error))
        }
        return PlatformTLSSession(session: session, fd: fd, owner: self)
    }

    static func message(_ error: [CChar]) -> String {
        let text = String(cString: error)
        return text.isEmpty ? "unknown error" : text
    }
}

/// A connected, handshaken SChannel session over a socket the listener accepted.
public final class PlatformTLSSession: @unchecked Sendable {
    private let session: OpaquePointer
    private let fd: Socket
    /// Keeps the server credential alive as long as the session can close over it.
    private let owner: PlatformTLSContext
    private let lock = NSLock()
    private var closed = false

    init(session: OpaquePointer, fd: Socket, owner: PlatformTLSContext) {
        self.session = session
        self.fd = fd
        self.owner = owner
    }

    deinit { close() }

    public func read(into buffer: inout [UInt8], maximum: Int) -> Int? {
        guard maximum > 0 else { return 0 }
        var chunk = [UInt8](repeating: 0, count: maximum)
        var error = [CChar](repeating: 0, count: 256)
        let count = Int(chunk.withUnsafeMutableBufferPointer { raw in
            vericarry_schannel_session_read(
                session, raw.baseAddress, raw.count, &error, error.count)
        })
        if count <= 0 { return nil }
        buffer.append(contentsOf: chunk.prefix(count))
        return count
    }

    public func write(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return true }
        var error = [CChar](repeating: 0, count: 256)
        let result = vericarry_schannel_session_write(
            session, base.assumingMemoryBound(to: UInt8.self), bytes.count,
            &error, error.count)
        return result == 0
    }

    /// The peer certificate exactly as it came off the wire (tests use it to
    /// check the SPKI pin against the stored identity).
    public func peerCertificateDER() -> [UInt8]? {
        let needed = Int(
            vericarry_schannel_session_peer_certificate_der(session, nil, 0))
        guard needed > 0 else { return nil }
        var der = [UInt8](repeating: 0, count: needed)
        let copied = Int(der.withUnsafeMutableBufferPointer { raw in
            vericarry_schannel_session_peer_certificate_der(
                session, raw.baseAddress, raw.count)
        })
        guard copied == needed else { return nil }
        return der
    }

    public func close() {
        let shouldClose = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            return true
        }
        guard shouldClose else { return }
        vericarry_schannel_session_close(session)
        PlatformSockets.shutdown(fd)
        PlatformSockets.close(fd)
    }
}

/// Loopback liveness probe for the shell: a host in LAN mode serves TLS on
/// every interface, so the tray's plaintext `/health` request no longer
/// reaches it. One handshake, one GET, a `200` status line.
public enum PlatformTLSHealthProbe {
    public static func healthy(port: UInt16) -> Bool {
        let fd = WinSDK.socket(AF_INET, Int32(SOCK_STREAM), 0)
        guard fd != Socket.max else { return false }
        defer { PlatformSockets.close(fd) }

        var timeout: DWORD = 2_000
        _ = withUnsafePointer(to: &timeout) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<DWORD>.size) { raw in
                setsockopt(
                    fd, SOL_SOCKET, SO_RCVTIMEO, raw,
                    Int32(MemoryLayout<DWORD>.size))
            }
        }
        _ = withUnsafePointer(to: &timeout) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<DWORD>.size) { raw in
                setsockopt(
                    fd, SOL_SOCKET, SO_SNDTIMEO, raw,
                    Int32(MemoryLayout<DWORD>.size))
            }
        }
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
        guard connected == 0 else { return false }

        var error = [CChar](repeating: 0, count: 256)
        guard let session = vericarry_schannel_connect(
            UInt(fd), &error, error.count) else { return false }
        defer { vericarry_schannel_session_close(session) }

        let request = "GET /health HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(port)\r\n"
            + "Connection: close\r\n\r\n"
        let payload = Array(request.utf8)
        let wrote = payload.withUnsafeBufferPointer { raw in
            vericarry_schannel_session_write(
                session, raw.baseAddress, raw.count, &error, error.count)
        }
        guard wrote == 0 else { return false }

        var buffer = [UInt8](repeating: 0, count: 64)
        let read = Int(buffer.withUnsafeMutableBufferPointer { raw in
            vericarry_schannel_session_read(
                session, raw.baseAddress, raw.count, &error, error.count)
        })
        guard read > 0 else { return false }
        let head = String(decoding: buffer.prefix(read), as: UTF8.self)
        return head.hasPrefix("HTTP/1.1 200") || head.hasPrefix("HTTP/1.0 200")
    }
}

#endif
