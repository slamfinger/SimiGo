import Foundation
// Foundation does not re-export Dispatch on Linux.
import Dispatch
#if canImport(VeriCarryPlatformSockets)
import VeriCarryPlatformSockets
#endif

public final class SocketWireListener: WireListener, @unchecked Sendable {
    private let descriptor: Socket
    /// Set only when this listener terminates TLS. `nil` keeps the plaintext
    /// behaviour unchanged, loopback only.
    private let tlsContext: OpaquePointerBox?
    private let handshakeQueue = DispatchQueue(
        label: "com.vericarry.socket.listener.handshake", attributes: .concurrent)
    private let acceptQueue = DispatchQueue(label: "com.vericarry.socket.listener.accept")
    private let lock = NSLock()
    private var currentState: WireListenerState = .setup
    private var stateHandler: (@Sendable (WireListenerState) -> Void)?
    private var connectionHandler: (@Sendable (any WireConnection) -> Void)?
    private var running = false
    private var closed = false

    public convenience init(bindHost: String, port: UInt16) throws {
        guard ["127.0.0.1", "localhost", "::1"].contains(where: {
            $0.caseInsensitiveCompare(bindHost) == .orderedSame
        }) else {
            throw SocketTransportError.listenFailed("Socket listener only permits loopback hosts")
        }
        try self.init(bindHost: bindHost, port: port, tlsContext: nil)
    }

    #if canImport(COpenSSL) || canImport(CSChannel)
    /// A TLS listener. Any bind host is allowed because the transport below is
    /// encrypted; the identity and the client authentication are the caller's
    /// (`HTTPServer` builds the context from the LOCALB transport identity and
    /// leaves the challenge to LOCALB).
    public convenience init(
        bindHost: String, port: UInt16, tls: PlatformTLSContext
    ) throws {
        try self.init(bindHost: bindHost, port: port, tlsContext: OpaquePointerBox(tls))
    }
    #endif

    private init(bindHost: String, port: UInt16, tlsContext: OpaquePointerBox?) throws {
        self.tlsContext = tlsContext
        do {
            descriptor = try PlatformSockets.listen(host: bindHost, port: port)
        } catch {
            throw SocketTransportError.listenFailed(error.localizedDescription)
        }
        currentState = .ready
    }

    public var state: WireListenerState { lock.withLock { currentState } }

    public func setStateUpdateHandler(_ handler: (@Sendable (WireListenerState) -> Void)?) {
        let snapshot = lock.withLock { stateHandler = handler; return currentState }
        handler?(snapshot)
    }

    public func setNewConnectionHandler(_ handler: (@Sendable (any WireConnection) -> Void)?) {
        lock.withLock { connectionHandler = handler }
    }

    public func start(queue: DispatchQueue) {
        let shouldStart = lock.withLock { () -> Bool in
            guard !running, !closed else { return false }
            running = true
            return true
        }
        guard shouldStart else { return }
        acceptQueue.async { [self] in
            while !isClosed {
                switch PlatformSockets.accept(descriptor, waitingMilliseconds: 200) {
                case .connection(let client):
                    let handler = lock.withLock { connectionHandler }
                    guard let handler else {
                        PlatformSockets.close(client)
                        continue
                    }
                    #if canImport(COpenSSL) || canImport(CSChannel)
                    if tlsContext != nil {
                        // The handshake runs here, not in the accept loop: one
                        // stalled client must not stop the listener from
                        // accepting the next one.
                        handshakeQueue.async { [self] in
                            guard let context = tlsContext?.value as? PlatformTLSContext else {
                                PlatformSockets.close(client)
                                return
                            }
                            let loopback = PlatformSockets.peerIsLoopback(client)
                            do {
                                let session = try context.makeSession(fd: client)
                                handler(SocketWireConnection(
                                    session: session, isLoopbackPeer: loopback))
                            } catch {
                                PlatformSockets.close(client)
                            }
                        }
                        continue
                    }
                    #endif
                    handler(SocketWireConnection(client))
                case .timedOut:
                    continue
                case .failed:
                    if !isClosed {
                        updateState(.failed(SocketTransportError.closed))
                        return
                    }
                }
                if isClosed { break }
            }
        }
    }

    public func cancel() {
        let changed = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            currentState = .cancelled
            return true
        }
        guard changed else { return }
        PlatformSockets.shutdown(descriptor)
        PlatformSockets.close(descriptor)
        let handler = lock.withLock { stateHandler }
        handler?(.cancelled)
    }

    private var isClosed: Bool { lock.withLock { closed } }

    private func updateState(_ state: WireListenerState) {
        let handler = lock.withLock { () -> (@Sendable (WireListenerState) -> Void)? in
            currentState = state
            return stateHandler
        }
        handler?(state)
    }
}

/// Carries the TLS context across files without making the plaintext path
/// depend on the TLS module: only code guarded by `COpenSSL` or `CSChannel`
/// unwraps it.
final class OpaquePointerBox: @unchecked Sendable {
    let value: AnyObject
    init(_ value: AnyObject) { self.value = value }
}

final class SocketWireConnection: WireConnection, @unchecked Sendable {
    private enum Stream {
        case plain(Socket)
        #if canImport(COpenSSL) || canImport(CSChannel)
        case tls(PlatformTLSSession)
        #endif
    }

    private let stream: Stream
    private let sendQueue = DispatchQueue(label: "com.vericarry.socket.connection.send")
    private let receiveQueue = DispatchQueue(label: "com.vericarry.socket.connection.receive")
    private let lock = NSLock()
    private var closed = false
    private let loopbackPeer: Bool

    init(_ descriptor: Socket) {
        stream = .plain(descriptor)
        loopbackPeer = true
    }

    #if canImport(COpenSSL) || canImport(CSChannel)
    /// A connection whose bytes arrive after a completed TLS handshake. The
    /// loopback judgement comes from the peer address the listener saw, not
    /// from the listener's bind host.
    init(session: PlatformTLSSession, isLoopbackPeer: Bool) {
        stream = .tls(session)
        loopbackPeer = isLoopbackPeer
    }
    #endif

    var isLoopbackPeer: Bool { loopbackPeer }
    func setWireStateUpdateHandler(_ handler: (@Sendable (WireConnectionState) -> Void)?) {
        handler?(.ready)
    }
    func start(queue: DispatchQueue) {}

    func cancel() {
        let shouldClose = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            return true
        }
        if shouldClose {
            switch stream {
            case .plain(let descriptor):
                PlatformSockets.shutdown(descriptor)
                PlatformSockets.close(descriptor)
            #if canImport(COpenSSL) || canImport(CSChannel)
            case .tls(let session):
                session.close()
            #endif
            }
        }
    }

    func send(_ data: Data, isComplete: Bool, completion: @escaping @Sendable (Error?) -> Void) {
        sendQueue.async { [self] in
            guard !isClosed else { completion(SocketTransportError.closed); return }
            let result: Result<Void, Error> = data.withUnsafeBytes { raw in
                switch stream {
                case .plain(let descriptor):
                    guard let base = raw.baseAddress else { return .success(()) }
                    var offset = 0
                    while offset < raw.count {
                        let sent = PlatformSockets.send(
                            descriptor,
                            bytes: base.advanced(by: offset), count: raw.count - offset)
                        if sent <= 0 { return .failure(SocketTransportError.closed) }
                        offset += sent
                    }
                    return .success(())
                #if canImport(COpenSSL) || canImport(CSChannel)
                case .tls(let session):
                    // `SSL_write` reports a whole record written or not; the
                    // loop inside the session covers short writes.
                    return session.write(raw)
                        ? .success(())
                        : .failure(SocketTransportError.closed)
                #endif
                }
            }
            switch result {
            case .success:
                completion(nil)
            case .failure(let error):
                completion(error)
            }
        }
    }

    func receive(minimum: Int, maximum: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
        receiveQueue.async { [self] in
            guard !isClosed else { completion(nil, true, SocketTransportError.closed); return }
            let limit = max(minimum, maximum)
            var bytes: [UInt8] = []
            bytes.reserveCapacity(limit)
            while bytes.count < minimum {
                if isClosed { completion(bytes.isEmpty ? nil : Data(bytes), true, nil); return }
                switch stream {
                case .plain(let descriptor):
                    var buffer = [UInt8](
                        repeating: 0, count: min(32 * 1024, limit - bytes.count))
                    guard let count = PlatformSockets.receive(
                        descriptor, maximum: buffer.count, into: &buffer) else {
                        completion(bytes.isEmpty ? nil : Data(bytes), false,
                                   SocketTransportError.closed)
                        return
                    }
                    if count == 0 {
                        completion(bytes.isEmpty ? nil : Data(bytes), true, nil)
                        return
                    }
                    bytes.append(contentsOf: buffer.prefix(count))
                #if canImport(COpenSSL) || canImport(CSChannel)
                case .tls(let session):
                    let before = bytes.count
                    guard session.read(
                        into: &bytes,
                        maximum: min(32 * 1024, max(1, limit - bytes.count))) != nil,
                          bytes.count > before else {
                        completion(bytes.isEmpty ? nil : Data(bytes), true, nil)
                        return
                    }
                #endif
                }
            }
            completion(Data(bytes), false, nil)
        }
    }

    private var isClosed: Bool { lock.withLock { closed } }
}
