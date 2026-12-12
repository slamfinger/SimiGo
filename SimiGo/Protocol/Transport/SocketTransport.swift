import Foundation
// Foundation does not re-export Dispatch on Linux.
import Dispatch
#if canImport(SimiGoPlatformSockets)
import SimiGoPlatformSockets
#endif

public final class SocketWireListener: WireListener, @unchecked Sendable {
    private let descriptor: Socket
    private let acceptQueue = DispatchQueue(label: "com.simigo.socket.listener.accept")
    private let lock = NSLock()
    private var currentState: WireListenerState = .setup
    private var stateHandler: (@Sendable (WireListenerState) -> Void)?
    private var connectionHandler: (@Sendable (any WireConnection) -> Void)?
    private var running = false
    private var closed = false

    public init(bindHost: String, port: UInt16) throws {
        guard ["127.0.0.1", "localhost", "::1"].contains(where: {
            $0.caseInsensitiveCompare(bindHost) == .orderedSame
        }) else {
            throw SocketTransportError.listenFailed("Socket listener only permits loopback hosts")
        }
        do {
            descriptor = try PlatformSockets.listen(port: port)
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
                    if let handler { handler(SocketWireConnection(client)) }
                    else { PlatformSockets.close(client) }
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

final class SocketWireConnection: WireConnection, @unchecked Sendable {
    private let descriptor: Socket
    private let sendQueue = DispatchQueue(label: "com.simigo.socket.connection.send")
    private let receiveQueue = DispatchQueue(label: "com.simigo.socket.connection.receive")
    private let lock = NSLock()
    private var closed = false

    init(_ descriptor: Socket) { self.descriptor = descriptor }

    var isLoopbackPeer: Bool { true }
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
            PlatformSockets.shutdown(descriptor)
            PlatformSockets.close(descriptor)
        }
    }

    func send(_ data: Data, isComplete: Bool, completion: @escaping @Sendable (Error?) -> Void) {
        sendQueue.async { [self] in
            guard !isClosed else { completion(SocketTransportError.closed); return }
            let result: Result<Void, Error> = data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return .success(()) }
                var offset = 0
                while offset < raw.count {
                    let sent = PlatformSockets.send(descriptor, bytes: base.advanced(by: offset), count: raw.count - offset)
                    if sent <= 0 { return .failure(SocketTransportError.closed) }
                    offset += sent
                }
                return .success(())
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
                var buffer = [UInt8](repeating: 0, count: min(32 * 1024, limit - bytes.count))
                guard let count = PlatformSockets.receive(descriptor, maximum: buffer.count, into: &buffer) else {
                    completion(bytes.isEmpty ? nil : Data(bytes), false, SocketTransportError.closed)
                    return
                }
                if count == 0 {
                    completion(bytes.isEmpty ? nil : Data(bytes), true, nil)
                    return
                }
                bytes.append(contentsOf: buffer.prefix(count))
            }
            completion(Data(bytes), false, nil)
        }
    }

    private var isClosed: Bool { lock.withLock { closed } }
}
