import Foundation

enum WireConnectionState: Sendable {
    case setup
    case waiting(Error)
    case preparing
    case ready
    case failed(Error)
    case cancelled
}

protocol WireConnection: AnyObject, Sendable {
    var isLoopbackPeer: Bool { get }
    func setWireStateUpdateHandler(_ handler: (@Sendable (WireConnectionState) -> Void)?)
    func start(queue: DispatchQueue)
    func cancel()
    func send(
        _ data: Data,
        isComplete: Bool,
        completion: @escaping @Sendable (Error?) -> Void
    )
    func receive(
        minimum: Int,
        maximum: Int,
        completion: @escaping @Sendable (Data?, Bool, Error?) -> Void
    )
}

enum WireListenerState: Sendable {
    case setup
    case waiting(Error)
    case ready
    case failed(Error)
    case cancelled
}

protocol WireListener: AnyObject, Sendable {
    var state: WireListenerState { get }
    func setStateUpdateHandler(_ handler: (@Sendable (WireListenerState) -> Void)?)
    func setNewConnectionHandler(_ handler: (@Sendable (any WireConnection) -> Void)?)
    func start(queue: DispatchQueue)
    func cancel()
}

enum SocketTransportError: LocalizedError {
    case listenFailed(String)
    case closed
    case tlsUnsupported

    var errorDescription: String? {
        switch self {
        case .listenFailed(let reason): return reason
        case .closed: return "Socket transport is closed"
        case .tlsUnsupported: return "Socket transport does not support TLS"
        }
    }
}
