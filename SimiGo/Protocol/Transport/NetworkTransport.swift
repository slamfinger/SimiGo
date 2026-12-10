import Foundation
import Network
import Security
import LOCALBCore
import SimiGoRuntimeContract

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

extension NWConnection: WireConnection {
    var isLoopbackPeer: Bool {
        NetworkTransport.isLoopback(endpoint)
    }

    func setWireStateUpdateHandler(
        _ handler: (@Sendable (WireConnectionState) -> Void)?
    ) {
        stateUpdateHandler = handler.map { handler in
            { state in
                switch state {
                case .setup:
                    handler(.setup)
                case .waiting(let error):
                    handler(.waiting(error))
                case .preparing:
                    handler(.preparing)
                case .ready:
                    handler(.ready)
                case .failed(let error):
                    handler(.failed(error))
                case .cancelled:
                    handler(.cancelled)
                @unknown default:
                    handler(.preparing)
                }
            }
        }
    }

    func send(
        _ data: Data,
        isComplete: Bool,
        completion: @escaping @Sendable (Error?) -> Void
    ) {
        send(
            content: data,
            contentContext: .defaultMessage,
            isComplete: isComplete,
            completion: .contentProcessed(completion)
        )
    }

    func receive(
        minimum: Int,
        maximum: Int,
        completion: @escaping @Sendable (Data?, Bool, Error?) -> Void
    ) {
        receive(
            minimumIncompleteLength: minimum,
            maximumLength: maximum
        ) { data, _, isComplete, error in
            completion(data, isComplete, error)
        }
    }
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

enum NetworkTransport {
    enum Failure: Error {
        case identityUnusable
        case invalidPort(UInt16)
    }

    enum SecurityMode {
        case plaintext
        case tls(identity: SecIdentity, spkiSHA256Hex: String)
    }

    struct Configuration {
        let bindHost: String
        let port: UInt16
        let securityMode: SecurityMode
        let bonjourServiceName: String?
        let bonjourServiceType: String?
        let bonjourEnabled: Bool
    }

    static func makeListener(
        _ configuration: Configuration
    ) throws -> any WireListener {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true

        let parameters: NWParameters
        switch configuration.securityMode {
        case .plaintext:
            parameters = NWParameters(tls: nil, tcp: tcp)
        case .tls(let identity, _):
            guard let secIdentity = sec_identity_create(identity) else {
                throw Failure.identityUnusable
            }
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(
                tls.securityProtocolOptions,
                secIdentity
            )
            parameters = NWParameters(tls: tls, tcp: tcp)
        }
        parameters.allowLocalEndpointReuse = true
        let isLoopback = InferenceNodeDefaults.isLoopbackBindHost(configuration.bindHost)
        if isLoopback {
            parameters.requiredInterfaceType = .loopback
        }

        guard let endpointPort = NWEndpoint.Port(rawValue: configuration.port) else {
            throw Failure.invalidPort(configuration.port)
        }
        let listener = try NWListener(using: parameters, on: endpointPort)
        if !isLoopback, configuration.bonjourEnabled,
           let name = configuration.bonjourServiceName,
           let type = configuration.bonjourServiceType {
            listener.service = NWListener.Service(
                name: name,
                type: type,
                domain: nil,
                txtRecord: nil
            )
        }
        return NetworkWireListener(listener)
    }

    static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        switch endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let address):
                return address == .loopback
            case .ipv6(let address):
                return address.isLoopback
            case .name(let name, _):
                return name.caseInsensitiveCompare("localhost") == .orderedSame
            @unknown default:
                return false
            }
        case .unix:
            return true
        default:
            return false
        }
    }
}

private final class NetworkWireListener: WireListener, @unchecked Sendable {
    private let listener: NWListener

    init(_ listener: NWListener) {
        self.listener = listener
    }

    var state: WireListenerState {
        Self.mapped(listener.state)
    }

    func setStateUpdateHandler(_ handler: (@Sendable (WireListenerState) -> Void)?) {
        listener.stateUpdateHandler = handler.map { handler in
            { state in
                handler(Self.mapped(state))
            }
        }
    }

    private static func mapped(_ state: NWListener.State) -> WireListenerState {
        switch state {
        case .setup:
            return .setup
        case .waiting(let error):
            return .waiting(error)
        case .ready:
            return .ready
        case .failed(let error):
            return .failed(error)
        case .cancelled:
            return .cancelled
        @unknown default:
            return .setup
        }
    }

    func setNewConnectionHandler(
        _ handler: (@Sendable (any WireConnection) -> Void)?
    ) {
        listener.newConnectionHandler = handler.map { handler in
            { handler($0) }
        }
    }

    func start(queue: DispatchQueue) {
        listener.start(queue: queue)
    }

    func cancel() {
        listener.cancel()
    }
}
