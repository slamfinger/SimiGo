import Foundation
#if os(Windows)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if os(Windows)
public typealias Socket = SOCKET
#else
public typealias Socket = Int32
#endif

public struct SocketError: Error, LocalizedError {
    let message: String
    public var errorDescription: String? { message }
}

public enum PlatformSockets: Sendable {
    #if os(Windows)
    private static let invalidSocket = Socket.max
    private static let startupLock = NSLock()
    private static var started = false

    private static func initializeWindows() throws {
        startupLock.lock()
        defer { startupLock.unlock() }
        guard !started else { return }
        var data = WSADATA()
        let result = WSAStartup(0x0202, &data)
        guard result == 0 else { throw SocketError(message: "WSAStartup \(result)") }
        started = true
    }
    #endif

    public static func listen(port: UInt16) throws -> Socket {
        try listen(host: "127.0.0.1", port: port)
    }

    /// Binds `host:port`. `host` is an IPv4 literal (or `localhost`); a name
    /// that needs DNS is refused rather than resolved, because a listener's
    /// identity must not depend on what a resolver answered this second.
    ///
    /// Only the LAN path passes anything other than loopback, and only when the
    /// listener is about to terminate TLS — `SocketWireListener` keeps that
    /// rule; this function only knows how to bind what it is told.
    public static func listen(host: String, port: UInt16) throws -> Socket {
        #if os(Windows)
        try initializeWindows()
        let descriptor = WinSDK.socket(AF_INET, Int32(SOCK_STREAM), 0)
        guard descriptor != invalidSocket else { throw SocketError(message: "socket") }
        // Windows SO_REUSEADDR permits duplicate active binds, unlike POSIX.
        #else
        #if canImport(Darwin)
        let descriptor = socket(AF_INET, Int32(SOCK_STREAM), 0)
        #else
        // Glibc models the socket type as an enum, not an `Int32`.
        let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard descriptor >= 0 else { throw SocketError(message: "socket") }
        var reuse: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var address = sockaddr_in()
        #if os(Windows)
        address.sin_family = u_short(AF_INET)
        #else
        address.sin_family = sa_family_t(AF_INET)
        #endif
        // `::1` is loopback too; this listener is IPv4, so it maps to the same
        // address the plaintext path has always bound.
        let literal = ["localhost", "::1"].contains(where: {
            $0.caseInsensitiveCompare(host) == .orderedSame
        }) ? "127.0.0.1" : host
        guard let parsed = Self.ipv4Literal(literal) else {
            Self.close(descriptor)
            throw SocketError(message: "bind host is not an IPv4 literal: \(host)")
        }
        #if os(Windows)
        address.sin_addr.S_un.S_addr = parsed.bigEndian
        #else
        address.sin_addr.s_addr = in_addr_t(parsed.bigEndian)
        #endif
        address.sin_port = port.bigEndian
        #if os(Windows)
        let addressLength = Int32(MemoryLayout<sockaddr_in>.size)
        #else
        let addressLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        #endif
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, addressLength)
            }
        }
        guard bound == 0 else {
            Self.close(descriptor)
            throw SocketError(message: "bind")
        }
        #if os(Windows)
        let listening = WinSDK.listen(descriptor, 128)
        #elseif canImport(Darwin)
        let listening = Darwin.listen(descriptor, 128)
        #else
        // Qualified: inside `listen` an unqualified call resolves to this
        // static method, not the libc function.
        let listening = Glibc.listen(descriptor, 128)
        #endif
        guard listening == 0 else {
            Self.close(descriptor)
            throw SocketError(message: "listen")
        }
        #if canImport(Darwin)
        var noSIGPIPE: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout<Int32>.size))
        #endif
        return descriptor
    }

    /// Whether the accepted peer is on this machine. Used once per connection,
    /// at accept time, so the rule "loopback peer" has exactly one source.
    public static func peerIsLoopback(_ descriptor: Socket) -> Bool {
        var address = sockaddr_in()
        #if os(Windows)
        var length: Int32 = Int32(MemoryLayout<sockaddr_in>.size)
        #else
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        #endif
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getpeername(descriptor, $0, &length)
            }
        }
        guard result == 0 else { return false }
        // 127.0.0.0/8 is loopback; a connection from any other address is not,
        // including one that arrived over a tunnel by design.
        return (Self.ipv4(of: address) >> 24) == 127
    }

    /// A strict dotted-quad IPv4 literal, in host order (first octet in the
    /// high byte).
    ///
    /// Written out instead of `inet_pton` because the Windows Swift overlay has
    /// no `ws2tcpip` binding for it, and because a bind address is not a place
    /// to depend on two platforms' libc agreeing. Anything that is not four
    /// decimal octets in 0...255 with no leading zero (the same strictness
    /// `inet_pton` has) is refused; `listen` turns that into an error rather
    /// than resolving a name.
    static func ipv4Literal(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3,
                  part.count == 1 || part.first != "0",
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let octet = UInt32(part), octet <= 255 else { return nil }
            value = (value << 8) | octet
        }
        return value
    }

    /// The IPv4 address in a `sockaddr_in`, host order. The union member that
    /// holds it is named differently on Windows (`S_un.S_addr`) than on POSIX.
    static func ipv4(of address: sockaddr_in) -> UInt32 {
        #if os(Windows)
        return UInt32(bigEndian: address.sin_addr.S_un.S_addr)
        #else
        return UInt32(bigEndian: address.sin_addr.s_addr)
        #endif
    }

    public static func port(of descriptor: Socket) -> UInt16? {
        var address = sockaddr_in()
        #if os(Windows)
        var length: Int32 = Int32(MemoryLayout<sockaddr_in>.size)
        #else
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        #endif
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        guard result == 0 else { return nil }
        return UInt16(bigEndian: address.sin_port)
    }

    public static func accept(_ descriptor: Socket) -> Socket? {
        #if os(Windows)
        // Qualified: `accept` also names a method on WinSDK's socket wrapper.
        let client = WinSDK.accept(descriptor, nil, nil)
        if client == invalidSocket {
            return WSAGetLastError() == WSAEINTR ? Self.accept(descriptor) : nil
        }
        #else
        #if canImport(Darwin)
        let client = Darwin.accept(descriptor, nil, nil)
        #else
        let client = Glibc.accept(descriptor, nil, nil)
        #endif
        if client < 0 {
            return errno == EINTR ? Self.accept(descriptor) : nil
        }
        #endif
        return client
    }

    public enum AcceptResult: Sendable {
        case connection(Socket)
        case timedOut
        case failed
    }

    /// Waits up to `waitingMilliseconds` for a client.
    ///
    /// A blocking `accept` cannot be woken on Windows: `shutdown` fails on a
    /// listening socket, so a cancelled server leaves the call parked and the
    /// cooperative thread it sits on is gone for good. `select` with a deadline
    /// returns control to the caller's loop, which can then see its task
    /// cancelled and stop.
    public static func accept(_ descriptor: Socket, waitingMilliseconds: Int32) -> AcceptResult {
        var set = fd_set()
        #if os(Windows)
        set.fd_count = 1
        set.fd_array.0 = descriptor
        var timeout = timeval(tv_sec: 0, tv_usec: waitingMilliseconds * 1000)
        let ready = WinSDK.select(0, &set, nil, nil, &timeout)
        if ready == 0 { return .timedOut }
        if ready == SOCKET_ERROR { return .failed }
        #else
        // FD_ZERO/FD_SET are macros; the set is a words array on both platforms
        // and descriptors are numbered from zero, so setting the bit directly
        // is what the macros would do.
        withUnsafeMutableBytes(of: &set) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.storeBytes(
                of: UInt32(1) << UInt32(Int(descriptor) % 32),
                toByteOffset: (Int(descriptor) / 32) * 4, as: UInt32.self)
        }
        var timeout = timeval(tv_sec: 0, tv_usec: suseconds_t(waitingMilliseconds) * 1000)
        #if canImport(Darwin)
        let ready = Darwin.select(descriptor + 1, &set, nil, nil, &timeout)
        #else
        let ready = Glibc.select(descriptor + 1, &set, nil, nil, &timeout)
        #endif
        if ready == 0 { return .timedOut }
        if ready < 0 { return .failed }
        #endif
        return Self.accept(descriptor).map(AcceptResult.connection) ?? .failed
    }

    public static func receive(
        _ descriptor: Socket, maximum: Int, into buffer: inout [UInt8]
    ) -> Int? {
        let count = buffer.withUnsafeMutableBytes { raw -> Int in
            #if os(Windows)
            let result = WinSDK.recv(descriptor, raw.baseAddress, Int32(raw.count), 0)
            if result == SOCKET_ERROR {
                return WSAGetLastError() == WSAEINTR ? -2 : -1
            }
            #else
            let result = read(descriptor, raw.baseAddress, raw.count)
            if result < 0 { return errno == EINTR ? -2 : -1 }
            #endif
            return Int(result)
        }
        if count == -2 { return receive(descriptor, maximum: maximum, into: &buffer) }
        return count < 0 ? nil : count
    }

    public static func send(_ descriptor: Socket, bytes: UnsafeRawPointer, count: Int) -> Int {
        #if os(Windows)
        let result = WinSDK.send(descriptor, bytes, Int32(count), 0)
        if result == SOCKET_ERROR {
            return WSAGetLastError() == WSAEINTR ? -2 : -1
        }
        return Int(result)
        #else
        #if canImport(Darwin)
        let result = Darwin.send(descriptor, bytes, count, 0)
        #elseif os(Linux)
        let result = Glibc.send(descriptor, bytes, count, Int32(MSG_NOSIGNAL))
        #else
        let result = Glibc.send(descriptor, bytes, count, 0)
        #endif
        return result < 0 ? (errno == EINTR ? -2 : -1) : Int(result)
        #endif
    }

    public static func shutdown(_ descriptor: Socket) {
        #if os(Windows)
        _ = WinSDK.shutdown(descriptor, SD_BOTH)
        #else
        #if canImport(Darwin)
        _ = Darwin.shutdown(descriptor, Int32(SHUT_RDWR))
        #else
        _ = Glibc.shutdown(descriptor, Int32(SHUT_RDWR))
        #endif
        #endif
    }

    public static func close(_ descriptor: Socket) {
        #if os(Windows)
        _ = closesocket(descriptor)
        #else
        #if canImport(Darwin)
        Darwin.close(descriptor)
        #else
        Glibc.close(descriptor)
        #endif
        #endif
    }
}
