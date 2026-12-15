import Foundation
import LOCALBCore
import SimiGoRuntimeContract
#if SIMIGO_CORE_PACKAGE
import SimiGoInferenceHost
import SimiGoSocketTransport
#endif
#if canImport(Dispatch)
import Dispatch
#endif

enum ListenerBackend {
    #if canImport(Network)
    case network
    #endif
    case socket
}

/// SimiGo local / LAN-shared OpenAI-compatible HTTP server
///
/// Design boundaries:
/// - Owns HTTP/TCP, OpenAI JSON, SSE, connection lifetime, Responses, cancellation.
/// - Does not own generation queue / KV cache / prefix cache / tool execution.
/// - NativeMLX.generate(...) is the only inference entry point.
/// - NativeMLX.SessionGenerationGate enforces one Session's concurrency.
///
/// Session / KV layering principles:
///
/// 1. HTTPServer only decides which logical Session a request belongs to.
/// 2. HTTPServer must not infer a Session from messages.
/// 3. HTTPServer must not collapse SessionIds across requests for KV reuse.
/// 4. NativeMLX / KV Runtime decides Physical KV reuse from the real token prefix,
///    tool fingerprint, and runtime lineage.
///
/// OpenAI Chat / Completions:
///
///     explicit session
///             ↓
///     preserve client identity
///             ↓
///     no explicit session
///             ↓
///     request-scoped session
///
/// Forbidden:
///
///     messages
///        ↓
///     deriveStableSessionId()
///        ↓
///     forced Session merging
///
/// Responses:
///
/// previous_response_id
///         ↓
/// StoredResponse
///         ↓
/// parent.agentId / parent.sessionId / parent.logicalBranchId
///         ↓
/// canonicalMessages
///         ↓
/// NativeMLX.generate(...)
///         ↓
/// StoredResponse(newResponseId)
///
/// StoredResponse holds only protocol-level logical history, never Physical KV.
/// NativeMLX alone decides Physical KV reuse from the real token prefix,
/// tool fingerprint, and runtime lineage.
public final class HTTPServer: @unchecked Sendable {

    // MARK: - Public Types

    /// Resource limits for incomplete HTTP connections. Deadlines are absolute
    /// per protocol phase and are not extended by trickle progress.
    public struct RequestLimits: Sendable {
        public let maxConnections: Int
        public let headerTimeout: Duration
        public let bodyTimeout: Duration

        public init(
            maxConnections: Int = 64,
            headerTimeout: Duration = .seconds(10),
            bodyTimeout: Duration = .seconds(60)
        ) {
            precondition(maxConnections > 0, "maxConnections must be positive")
            precondition(headerTimeout > .zero, "headerTimeout must be positive")
            precondition(bodyTimeout > .zero, "bodyTimeout must be positive")
            self.maxConnections = maxConnections
            self.headerTimeout = headerTimeout
            self.bodyTimeout = bodyTimeout
        }

        /// Deadlines follow `config.json` (`tuning.request*TimeoutSeconds`,
        /// `tuning.maxConnections`), falling back to the code defaults.
        public static var production: RequestLimits {
            RequestLimits(
                maxConnections: RuntimeConfig.tuning.maxConnections,
                headerTimeout: .seconds(RuntimeConfig.tuning.requestHeaderTimeoutSeconds),
                bodyTimeout: .seconds(RuntimeConfig.tuning.requestBodyTimeoutSeconds))
        }
    }

    public typealias GenerateHandler = @Sendable (
        _ requestId: String,
        _ agentId: String?,
        _ sessionId: String,
        _ logicalBranchId: String,
        _ messages: [JSONValue],
        _ tools: [JSONValue]?,
        _ config: ModelConfig,
        _ onChunk: @escaping @Sendable (String) -> Void,
        _ onToolCall: @escaping @Sendable (ParsedToolCall) -> Void,
        _ onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> GenerationResult

    public typealias CheckHealthHandler = @Sendable () async -> Bool

    public typealias CancelGenerationHandler = @Sendable (_ requestId: String) -> Void

    public typealias ForkBranchHandler = @Sendable (
        _ agentId: String?,
        _ sessionId: String,
        _ sourceBranch: String,
        _ targetBranch: String
    ) async throws -> SessionCacheMetadata

    /// Branch deletion outcome/error types live at module scope next to the
    /// runtime's own branch lifecycle implementation (NativeMLX.swift); the
    /// handler below only carries the contract.
    public typealias DeleteBranchHandler = @Sendable (
        _ agentId: String?,
        _ sessionId: String,
        _ logicalBranchId: String,
        _ expectedGeneration: UInt64?
    ) async throws -> BranchDeletionOutcome

    public typealias ListBranchesHandler = @Sendable (
        _ agentId: String?,
        _ sessionId: String
    ) -> [String]

    /// Pre-generation budget gate. Called AFTER the information turn is prepared
    /// (IS injection applied) and BEFORE any SSE head or model work. Returns the
    /// rendered-prompt verdict; the runtime owns the counting.
    public typealias RequestBudgetHandler = @Sendable (
        _ requestId: String,
        _ agentId: String?,
        _ sessionId: String,
        _ logicalBranchId: String,
        _ messages: [JSONValue],
        _ tools: [JSONValue]?,
        _ config: ModelConfig,
        _ budgetHeaderMs: Int?
    ) async -> RequestBudgetVerdict

    // MARK: - Limits

    private static let maxHeaderBytes = 64 * 1024
    private static let maxHeaderLineBytes = 8 * 1024
    private static let maxHeaderCount = 128
    private static let maxBodyBytes = 16 * 1024 * 1024
    private static let receiveChunkSize = 32 * 1024

    // MARK: - HTTP Errors

    enum HTTPServerError: Error {
        case badRequest(String)
        case requestReadTimedOut
        case payloadTooLarge
        case unsupportedTransferEncoding(String)
        case expectationFailed
        case clientDisconnected
        case localbTransportNotTrusted
        case clientTransportNotTrusted
        case clientAuthenticationRequired
        case clientCredentialRejected
        case localbAuthorizationUnavailable
        case localbRequestRejected(reason: String)
        case localbRouteDenied(reason: String)

        var statusCode: Int {
            switch self {
            case .badRequest, .clientDisconnected:
                return 400
            case .requestReadTimedOut:
                return 408
            case .payloadTooLarge:
                return 413
            case .unsupportedTransferEncoding:
                return 501
            case .expectationFailed:
                return 417
            case .localbTransportNotTrusted, .clientTransportNotTrusted:
                return 403
            case .clientAuthenticationRequired, .clientCredentialRejected:
                return 401
            case .localbAuthorizationUnavailable:
                return 503
            case .localbRequestRejected:
                return 401
            case .localbRouteDenied:
                return 403
            }
        }

        var message: String {
            switch self {
            case .badRequest(let message):
                return message
            case .requestReadTimedOut:
                return "Request read deadline exceeded"
            case .payloadTooLarge:
                return "Request body too large"
            case .unsupportedTransferEncoding(let value):
                return "Unsupported Transfer-Encoding: \(value)"
            case .expectationFailed:
                return "Unsupported Expect header"
            case .clientDisconnected:
                return "Client disconnected before the request was complete"
            case .localbTransportNotTrusted:
                return "Protected requests require a LOCALB TLS connection"
            case .clientTransportNotTrusted:
                return "LAN Client requests require a TLS connection"
            case .clientAuthenticationRequired:
                return "A registered SimiGo Client Bearer credential is required"
            case .clientCredentialRejected:
                return "The SimiGo Client credential is unknown or revoked"
            case .localbAuthorizationUnavailable:
                return "LOCALB request authorization is not configured"
            case .localbRequestRejected(let reason):
                return reason
            case .localbRouteDenied(let reason):
                return reason
            }
        }
    }

    // MARK: - Connection Context

    /// Whether an accepted peer is this machine, in the only sense the wire
    /// layer is allowed to care about. This is the transport's whole answer to
    /// peer trust: a Linux/Windows carrier classifies its own socket here and
    /// every layer above reads `ConnectionContext.isLoopbackPeer`.

    nonisolated final class ConnectionContext: @unchecked Sendable {
        let connection: any WireConnection
        let key: ObjectIdentifier
        let requestId: String
        let sendQueue: DispatchQueue

        /// The accepting peer is loopback (or a unix socket). Fixed at accept
        /// time from the transport endpoint; never from a request header.
        let isLoopbackPeer: Bool

        /// Terminal/keepalive write for the wire layer. `Wire/` used to call
        /// `connection.send` itself, which kept two wire files tied to Network;
        /// every transport-neutral caller goes through here instead.
        func sendWireChunk(
            _ data: Data,
            isComplete: Bool,
            completion: @escaping @Sendable (Error?) -> Void
        ) {
            connection.send(data, isComplete: isComplete, completion: completion)
        }

        /// Transport-neutral cancel for the same paths.
        func cancelWireConnection() {
            connection.cancel()
        }

        /// Server-side transport security attributes (LOCALB B1).
        /// Populated EXCLUSIVIVELY by accept() from the accepting listener's
        /// own trusted configuration state — never from request headers,
        /// JSON, or any client-supplied value. Plaintext connections can
        /// never masquerade as TLS and never qualify for LOCALB pairing
        /// binding.
        struct TransportSecurity: Sendable {
            let isTLS: Bool
            /// SPKI fingerprint of the TLS listener identity (nil on plaintext).
            let listenerSPKIHashHex: String?
            /// True only on the explicitly-enabled plaintext-compatibility
            /// listener (B1 condition 4); such connections are marked
            /// "unprotected-by-LOCALB" and never gain pairing eligibility.
            let isExplicitPlaintextCompatibility: Bool

            static let plainHTTP = TransportSecurity(
                isTLS: false,
                listenerSPKIHashHex: nil,
                isExplicitPlaintextCompatibility: false
            )

            static func tls(spkiSHA256Hex: String) -> TransportSecurity {
                TransportSecurity(
                    isTLS: true,
                    listenerSPKIHashHex: spkiSHA256Hex,
                    isExplicitPlaintextCompatibility: false
                )
            }

            static func plaintextCompatibility() -> TransportSecurity {
                TransportSecurity(
                    isTLS: false,
                    listenerSPKIHashHex: nil,
                    isExplicitPlaintextCompatibility: true
                )
            }

            /// Value of the X-SimiGo-Protection response header.
            var protectionHeader: String {
                isTLS ? "localb-tls" : "unprotected-by-LOCALB"
            }

            /// Whether this connection may participate in LOCALB TLS pairing
            /// binding. Plaintext NEVER qualifies, under any configuration.
            var eligibleForLOCALBPairingBinding: Bool { isTLS }
        }

        let transportSecurity: TransportSecurity

        private let stateLock = NSLock()
        private var _clientIdentityID: String?

        private var _requestLine: String?

        /// Resolved once at HTTP ingress from the actual peer endpoint and
        /// Authorization header, never from MCP params, JSON, or forwarded headers.
        var clientIdentityID: String? {
            stateLock.withLock { _clientIdentityID }
        }

        func bindClientIdentity(_ clientID: String) {
            stateLock.withLock { _clientIdentityID = clientID }
        }

        /// "METHOD /path" of the request in flight, bound once at dispatch so a
        /// rejection can name the route it refused. Without a route, a [REJECT]
        /// line is indistinguishable from the client's own error string.
        var requestLine: String? {
            stateLock.withLock { _requestLine }
        }

        func bindRequestLine(_ line: String) {
            stateLock.withLock { _requestLine = line }
        }

        private var _requestTask: Task<Void, Never>?
        private var _clientRequestId: String?
        private var _agentId: String?
        private var _sessionId: String?
        private var _logicalBranchId: String?

        private var _generationStarted = false
        private var _cancellationSignalled = false
        private var _settlementClaimed = false
        private var _closed = false
        private var _cancelledByRuntime = false

        /// Client disconnect after generation start may detach the request if an
        /// orphan slot is granted. A naturally completed generation may still
        /// claim its final settlement; outbound sends remain blocked by `_closed`.
        private var _detachedByClient = false

        /// Orphan-turn yield: a task taken by detach is kept separately so this turn
        /// can stop at a token boundary while another generation waits on the engine.
        /// Taken exactly once so cancellation is not repeated.
        private var _detachedRequestTask: Task<Void, Never>?

        /// Yield and settlement claim are mutually exclusive: once an orphan task is
        /// taken for cancellation, this turn cannot claim settlement. One lock decides
        /// both; first-come wins, otherwise a returning turn cancels and settles.
        private var _detachedTaskTaken = false

        /// Slice 8: this request's continuation admission result. Set by the
        /// pre-generation gate, read by the post-generation settlement of the
        /// SAME request — never looked up again from mutable ES state.
        private var _continuationBinding: ContinuationRequestBinding?

        /// Peer-close watcher during generation: accept() injects a callback that arms
        /// a 1-byte receive. A graceful client close changes no
        /// state; it surfaces only as EOF on the receive side. Outbound send errors
        /// cover streaming, but a non-streaming path sends zero bytes for the whole
        /// generation, so a closed client would let inference spin to natural
        /// completion. EOF or error on the watcher → terminate → cancelGeneration.
        private var _peerCloseWatcherArmed = false
        var onPeerClosed: (@Sendable () -> Void)?

        /// Time the last real outbound data (headers / chunk / event) was sent.
        /// SSE heartbeat uses it to decide whether the stream is in a silent window.
        private let outboundActivity = Locked(Date())

        init(
            connection: any WireConnection,
            transportSecurity: TransportSecurity = .plainHTTP
        ) {
            self.connection = connection
            self.key = ObjectIdentifier(connection)
            self.isLoopbackPeer = connection.isLoopbackPeer
            self.transportSecurity = transportSecurity
            // Short 8-hex ID: cancellation-map key / X-Request-Id / trace display.
            // Local single-user scale: collisions negligible; traces skip UUIDs.
            self.requestId =
                "req-\(UUID().uuidString.prefix(8).lowercased())"
            self.sendQueue = DispatchQueue(
                label: "com.simigo.httpserver.send.\(UUID().uuidString)",
                qos: .userInitiated
            )
        }

        var closed: Bool {
            stateLock.withLock {
                _closed
            }
        }

        var agentId: String? {
            stateLock.withLock {
                _agentId
            }
        }

        var sessionId: String? {
            stateLock.withLock {
                _sessionId
            }
        }

        var logicalBranchId: String? {
            stateLock.withLock {
                _logicalBranchId
            }
        }

        var clientRequestId: String? {
            stateLock.withLock {
                _clientRequestId
            }
        }

        func setIdentity(
            agentId: String?,
            sessionId: String?,
            logicalBranchId: String? = nil,
            clientRequestId: String? = nil
        ) {
            stateLock.withLock {
                _agentId = agentId
                _sessionId = sessionId
                _logicalBranchId = logicalBranchId
                _clientRequestId = clientRequestId
            }
        }

        var continuationBinding: ContinuationRequestBinding? {
            stateLock.withLock {
                _continuationBinding
            }
        }

        func setContinuationBinding(_ binding: ContinuationRequestBinding?) {
            stateLock.withLock {
                _continuationBinding = binding
            }
        }

        @discardableResult
        func markGenerationStarted() -> Bool {
            // started stays false once closed; callers abort on it;
            // armWatcher is independent: repeated start (tolerant path) arms one watcher.
            let outcome: (started: Bool, armWatcher: Bool) =
                stateLock.withLock {
                    guard !_closed else {
                        return (false, false)
                    }

                    _generationStarted = true

                    if _peerCloseWatcherArmed {
                        return (true, false)
                    }

                    _peerCloseWatcherArmed = true
                    return (true, true)
                }

            // receive registration must not hold stateLock: callbacks may re-enter.
            if outcome.armWatcher {
                armPeerCloseWatch()
            }

            return outcome.started
        }

        /// A queued request must still observe peer disconnect. Generation has not
        /// started (`_generationStarted=false`), so a disconnect cancels the request and
        /// dequeues it rather than detach, letting an unconsumed turn hold the engine.
        func armPeerCloseWatchWhileWaiting() {
            let armed: Bool = stateLock.withLock {
                guard !_closed, !_peerCloseWatcherArmed else {
                    return false
                }

                _peerCloseWatcherArmed = true
                return true
            }

            if armed {
                armPeerCloseWatch()
            }
        }

        func markGenerationFinished() {
            stateLock.withLock {
                _generationStarted = false
                _peerCloseWatcherArmed = false
            }
        }

        /// Holds a 1-byte receive until this connection's generation ends. Non-empty
        /// inbound data (early client pipelining) is not a disconnect; only EOF or
        /// error fires the callback. Self-cancel ECANCELED is filtered by active.
        private func armPeerCloseWatch() {
            connection.receive(
                minimum: 1,
                maximum: 1
            ) { [weak self] data, isComplete, error in

                guard let self else {
                    return
                }

                let clientGone =
                    error != nil
                    || (isComplete && (data?.isEmpty ?? true))

                let active: Bool = stateLock.withLock {
                    // Listener liveness decides. Before generation starts, queued EOF
                    // must cancel the request and dequeue; cleanup clears the flag.
                    guard
                        !self._closed,
                        self._peerCloseWatcherArmed
                    else {
                        return false
                    }

                    if clientGone {
                        self._peerCloseWatcherArmed = false
                    }

                    return true
                }

                guard active else {
                    return
                }

                if clientGone {
                    onPeerClosed?()
                } else {
                    armPeerCloseWatch()
                }
            }
        }

        func registerLifecycle() async {
            await RuntimeLifecycleCoordinator.shared.register(
                requestID: requestId,
                agentID: agentId,
                sessionID: sessionId
            )
        }

        func transitionToQueued() async throws {
            try await RuntimeLifecycleCoordinator.shared.transition(requestID: requestId, to: .queued)
        }

        /// Unified termination: defer cannot await, so a Task feeds the idempotent
        /// coordinator. Failures must classify a reason; else connection state.
        func finishLifecycle(success: Bool, failureReason: String? = nil) {
            Task {
                let reason = success
                    ? "completed"
                    : (failureReason ?? cancellationFailureReason())
                await RuntimeLifecycleCoordinator.shared.finish(
                    requestID: requestId,
                    success: success,
                    reason: reason
                )
            }
        }

        /// Failure classification precedence: runtime shutdown > client disconnect
        /// (detached is separate) > closed without detach > engine-internal cancel.
        func cancellationFailureReason() -> String {
            stateLock.withLock {
                if _cancelledByRuntime { return "cancelled_by_runtime" }
                if _detachedByClient { return "detached_by_client" }
                if _closed { return "cancelled_by_client" }
                return "cancelled_internally"
            }
        }

        var detachedByClient: Bool {
            stateLock.withLock {
                _detachedByClient
            }
        }

        /// Atomically claim the completed-generation finalization window. This
        /// admits an otherwise-valid detached completion, but refuses ordinary
        /// cancellation, Runtime shutdown, and a turn an orphan-yield pass has
        /// already taken. Once claimed, a later client close cannot cancel the
        /// already-completed generation while ES/IS is written. The detached
        /// task handle is retained for Runtime shutdown, which remains the one
        /// authority allowed to override the claim.
        func claimCompletedTurnSettlement() -> Bool {
            stateLock.withLock {
                guard _generationStarted,
                      !_cancellationSignalled,
                      !_cancelledByRuntime,
                      !_settlementClaimed,
                      !_detachedTaskTaken,
                      (!_closed || _detachedByClient) else {
                    return false
                }
                _settlementClaimed = true
                return true
            }
        }

        /// Why `claimCompletedTurnSettlement` would refuse, in the same lock.
        /// A silent `return` on that guard is indistinguishable from a turn
        /// that never generated: both end as `state=failed committed=0` with no
        /// settle trace.
        func settlementClaimRefusal() -> String {
            stateLock.withLock {
                if _cancelledByRuntime { return "cancelled_by_runtime" }
                if _cancellationSignalled { return "cancellation_signalled" }
                if _settlementClaimed { return "already_claimed" }
                if _detachedTaskTaken { return "detached_task_taken" }
                if !_generationStarted { return "generation_not_started" }
                if _closed { return "closed_without_detach" }
                return "claimed"
            }
        }

        /// Whether another request is in the generation window, including queued for
        /// the engine. Orphan yield reads this alone: its answer has no consumer.
        var generationStarted: Bool {
            stateLock.withLock {
                _generationStarted && !_closed
            }
        }

        /// Takes the detach-retained request task once; later calls return nil.
        func takeDetachedRequestTask() -> Task<Void, Never>? {
            stateLock.withLock {
                guard _detachedByClient, !_settlementClaimed,
                      let task = _detachedRequestTask else {
                    return nil
                }

                _detachedRequestTask = nil
                _detachedTaskTaken = true
                return task
            }
        }

        /// Marks runtime shutdown or config reload: Runtime, not the client, cancels.
        func markCancelledByRuntime() {
            stateLock.withLock {
                _cancelledByRuntime = true
            }
        }

        @discardableResult
        func setRequestTask(_ task: Task<Void, Never>) -> Bool {
            stateLock.withLock {
                guard !_closed else {
                    return false
                }

                _requestTask = task
                return true
            }
        }

        /// A client disconnect may let the current generation finish (detached).
        /// `detach` holds only if generation started, no cancel claims it, connection
        /// is open, and the caller takes an orphan slot. Slot admission is checked in
        /// one lock so two disconnects cannot both see an open slot and leave orphans.
        func closeAndTakeRequestTask(
            cancelGeneration: Bool,
            detach: Bool = false,
            claimDetachSlot: () -> Bool = { false }
        ) -> (
            shouldCancelGeneration: Bool,
            requestTask: Task<Void, Never>?,
            detached: Bool
        ) {
            stateLock.withLock {
                let detachable =
                    detach &&
                    _generationStarted &&
                    !_cancellationSignalled &&
                    !_settlementClaimed &&
                    !_closed
                let detached = detachable && claimDetachSlot()

                let shouldCancel =
                    cancelGeneration &&
                    _generationStarted &&
                    !_cancellationSignalled &&
                    !_closed &&
                    !detached &&
                    (!_settlementClaimed || _cancelledByRuntime)

                if shouldCancel {
                    _cancellationSignalled = true
                }

                if detached {
                    _detachedByClient = true
                    _detachedRequestTask = _requestTask
                }

                _closed = true
                _peerCloseWatcherArmed = false

                // A claimed finalization has already crossed the generation
                // boundary: an ordinary late close must not cancel the ES/IS
                // writes. Runtime shutdown is the one authority that overrides
                // the claim, and a detached request has no `_requestTask` left,
                // so it must receive the retained detached handle instead.
                let task: Task<Void, Never>?
                if _cancelledByRuntime {
                    task = _requestTask ?? _detachedRequestTask
                } else if _settlementClaimed {
                    task = nil
                } else {
                    task = _requestTask
                }
                _requestTask = nil
                if _cancelledByRuntime {
                    _detachedRequestTask = nil
                }

                return (
                    shouldCancel,
                    task,
                    detached
                )
            }
        }

        @discardableResult
        func markClosed() -> Bool {
            stateLock.withLock {
                let wasOpen = !_closed

                _closed = true
                _peerCloseWatcherArmed = false
                _requestTask = nil

                return wasOpen
            }
        }

        func canSend() -> Bool {
            stateLock.withLock {
                !_closed
            }
        }

        func touchOutboundActivity() {
            outboundActivity.set(Date())
        }

        var secondsSinceOutboundActivity: TimeInterval {
            Date().timeIntervalSince(outboundActivity.value)
        }
    }

    // MARK: - HTTP Request

    /// Internal (not file-private) so handler extensions in this module can
    /// share the single parsed-request type without re-parsing targets.
    struct HTTPRequest {
        let method: String

        /// Route path derived exactly once at parse time from the validated
        /// request target (query removed). Routing and dispatch consume this
        /// single derivation; nothing re-splits the target later.
        let path: String

        /// Exact origin-form request target as received, including the query
        /// string. This verbatim view is what a LOCALB request proof signs;
        /// `path` is only a derived route view of it.
        let requestTarget: String

        /// Authority from the single accepted Host header (empty only for
        /// HTTP/1.0 requests without Host).
        let authority: String

        let headers: [String: String]
        let body: Data
    }

    // MARK: - Server State

    private enum ListenerConfigurationError: LocalizedError {
        case invalidPort(Int)
        var errorDescription: String? {
            switch self {
            case .invalidPort(let value):
                return "Invalid listener port \(value); expected 1...65535"
            }
        }
    }

    private static func endpointPort(for value: Int) -> UInt16? {
        guard (1...65535).contains(value), let rawValue = UInt16(exactly: value) else {
            return nil
        }
        return rawValue
    }

    private var listenerConfigurationFailure: ListenerConfigurationError?
    private func configureCompatibilityPort(_ value: Int?) {
        guard let value else {
            localbPlaintextCompatibilityPort = nil
            return
        }
        guard let endpoint = Self.endpointPort(for: value) else {
            listenerConfigurationFailure = .invalidPort(value)
            localbPlaintextCompatibilityPort = nil
            return
        }
        localbPlaintextCompatibilityPort = endpoint
    }

    private let port: Int
    private let bindHost: String
    private let bonjourEnabled: Bool
    private let requestLimits: RequestLimits

    /// The request-answering backend. Listener and connections belong to the server, so
    /// replacing the backend swaps only this value: no listener cancel, no connection
    /// table change, and in-flight cloud streams survive local model loading.
    public struct Backend: @unchecked Sendable {
        var modelId: String
        var generateHandler: GenerateHandler
        var forkBranchHandler: ForkBranchHandler
        var deleteBranchHandler: DeleteBranchHandler
        var listBranchesHandler: ListBranchesHandler
        var checkHealthHandler: CheckHealthHandler
        var additionalModelEntriesProvider: @Sendable () -> [[String: Any]]
        var cancelGenerationHandler: CancelGenerationHandler?
        var capabilitiesProvider: (() -> ModelCapabilityContract?)?
        var baseConfigProvider: () -> ModelConfig
        /// Post-generation settlement authority for the opt-in continuation
        /// contract. Absent (nil) means any request that explicitly asks to
        /// settle is refused fail-closed BEFORE generation.
        var continuationAdmission: ContinuationAdmissionHandler?
        var continuationSettlement: ContinuationSettlementHandler?
        /// Zero-call settlement consumption authority for the typed
        /// `settlement_consumption` opt-in.
        var settlementConsumption: SettlementConsumptionHandler?
        var managedContinuation: ManagedContinuationHandler?
        /// Producer identity for information-turn settlements. Absent only when
        /// the runtime has no resolved model snapshot (headless/library callers).
        var informationTurnProducer: InformationTurnProducerProvider?
        /// Backend-declared digest-compaction default. `nil` = the backend
        /// cannot answer; the explicit `SIMIGO_DIGEST_COMPACTION_KEEP` env value
        /// always wins.
        var digestCompactionDefaultKeep: Int?
        /// Pre-generation budget gate. Absent (nil) means this backend cannot
        /// evaluate a prefill estimate; the turn runs ungoverned.
        var requestBudget: RequestBudgetHandler?
        /// Route 04 bounded request admission.
        var requestAdmission: RequestAdmissionScheduler
        /// Resolves a model to a provider whose upstream speaks a protocol SimiGo
        /// can forward verbatim. Nil means this backend has no such upstream (a
        /// local engine), so the request keeps the translating path.
        var passthroughProfileProvider: (@Sendable (String) -> PassthroughRoute?)?
        /// Asked only for a model id this host has never seen: a configured
        /// provider may list it. True means a route was installed, so the normal
        /// dispatch can find it; false means nobody serves that name.
        var unknownModelProbe: (@Sendable (String) async -> Bool)?

        /// Availability is read off the wiring, not declared separately: a nil
        /// handler IS the absence of that authority on this backend.
        var authorityStatus: RuntimeAuthorityStatus {
            RuntimeAuthorityStatus(
                continuationAdmission: continuationAdmission == nil ? .unsupported : .supported,
                continuationSettlement: continuationSettlement == nil
                    ? .unsupported : .supported,
                kvRepresentation: .unsupported,
                settlementConsumption: settlementConsumption == nil
                    ? .unsupported : .supported,
                managedContinuation: managedContinuation == nil
                    ? .unsupported : .supported)
        }
    }

    /// NSLock-backed box: `Backend` carries non-Sendable closures, so it cannot
    /// be handed in and out of `Mutex.withLock` (which requires a `sending`
    /// result). A plain field under a lock keeps the read path cheap.
    private final class BackendBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Backend
        init(_ value: Backend) { self.value = value }
        func get() -> Backend {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        func set(_ value: Backend) {
            lock.lock()
            self.value = value
            lock.unlock()
        }
    }

    private let backendBox: BackendBox

    var modelId: String { backendBox.get().modelId }
    var generateHandler: GenerateHandler { backendBox.get().generateHandler }
    var forkBranchHandler: ForkBranchHandler { backendBox.get().forkBranchHandler }
    var deleteBranchHandler: DeleteBranchHandler { backendBox.get().deleteBranchHandler }
    var listBranchesHandler: ListBranchesHandler { backendBox.get().listBranchesHandler }
    var checkHealthHandler: CheckHealthHandler { backendBox.get().checkHealthHandler }
    var additionalModelEntriesProvider: @Sendable () -> [[String: Any]] {
        backendBox.get().additionalModelEntriesProvider
    }
    var passthroughProfileProvider: (@Sendable (String) -> PassthroughRoute?)? {
        backendBox.get().passthroughProfileProvider
    }

    var unknownModelProbe: (@Sendable (String) async -> Bool)? {
        backendBox.get().unknownModelProbe
    }
    private var cancelGenerationHandler: CancelGenerationHandler? {
        backendBox.get().cancelGenerationHandler
    }
    var capabilitiesProvider: (() -> ModelCapabilityContract?)? {
        backendBox.get().capabilitiesProvider
    }
    var baseConfigProvider: () -> ModelConfig { backendBox.get().baseConfigProvider }
    var continuationAdmission: ContinuationAdmissionHandler? {
        backendBox.get().continuationAdmission
    }
    var continuationSettlement: ContinuationSettlementHandler? {
        backendBox.get().continuationSettlement
    }
    var settlementConsumption: SettlementConsumptionHandler? {
        backendBox.get().settlementConsumption
    }
    var managedContinuation: ManagedContinuationHandler? {
        backendBox.get().managedContinuation
    }
    var informationTurnProducer: InformationTurnProducerProvider? {
        backendBox.get().informationTurnProducer
    }
    var digestCompactionDefaultKeep: Int? { backendBox.get().digestCompactionDefaultKeep }
    var requestBudget: RequestBudgetHandler? { backendBox.get().requestBudget }
    var requestAdmission: RequestAdmissionScheduler { backendBox.get().requestAdmission }
    /// Which reuse gate the serving backend has. Only `.supported` (native MLX)
    /// compares the entire array, so only it must be sent the same bytes twice.
    var authorityStatus: RuntimeAuthorityStatus { backendBox.get().authorityStatus }

    /// Replaces backend wholesale. Listener and accepted connections are unaffected;
    /// in-flight requests finish in their connections; new requests use new backend.
    /// Installing a backend changes who answers; it must not change which
    /// upstreams this host can reach. A local engine declares no passthrough,
    /// and inheriting the host's keeps a cloud model routable while that engine
    /// is loaded. Without this, a cloud request falls into the translating path
    /// and is refused there as if the client had used the wrong wire
    /// (2026-12-05 21:52: local MLX loaded, cloud responses dead).
    func install(_ backend: Backend) {
        var next = backend
        let host = backendBox.get()
        if next.passthroughProfileProvider == nil {
            next.passthroughProfileProvider = host.passthroughProfileProvider
        }
        if next.unknownModelProbe == nil {
            next.unknownModelProbe = host.unknownModelProbe
        }
        backendBox.set(next)
    }

    var backendSnapshot: Backend { backendBox.get() }

    private let queue = DispatchQueue(
        label: "com.simigo.httpserver.connections",
        qos: .userInitiated
    )

    private var listener: (any WireListener)?
    /// Network.framework wherever the module exists; the socket listener is
    /// what a Windows or Linux build gets. That listener is loopback-only and
    /// refuses TLS, so the default alone never exposes a LAN listener.
    var listenerBackend: ListenerBackend = defaultListenerBackend
    private static let defaultListenerBackend: ListenerBackend = {
        #if canImport(Network)
        return .network
        #else
        return .socket
        #endif
    }()

    private var connections: [ObjectIdentifier: ConnectionContext] = [:]
    private let connectionLock = NSLock()
    private var refusedOverCapCount = 0

    /// Lock-protected, authoritative view of connection admission.
    ///
    /// Tests observe capacity through this snapshot instead of inferring
    /// admission from client TLS state: Network.framework may keep an
    /// over-cap peer in `.waiting`/`.preparing` without surfacing the
    /// reset, which says nothing about whether the server admitted it.
    struct ConnectionSnapshot: Sendable, Equatable {
        /// Sockets currently holding an admission slot.
        let active: Int
        /// Cumulative sockets refused because `active` was already at
        /// `requestLimits.maxConnections`.
        let refusedOverCap: Int
    }

    func connectionSnapshot() -> ConnectionSnapshot {
        connectionLock.withLock {
            ConnectionSnapshot(
                active: connections.count,
                refusedOverCap: refusedOverCapCount
            )
        }
    }

    let responsesStore = ResponsesStateStore()

    // MARK: - LOCALB transport security mode

    /// B1 security-mode matrix (authoritative behavior of start()):
    ///
    /// | mode                        | identity | behavior                              |
    /// |-----------------------------|----------|---------------------------------------|
    /// | secure (default)            | valid    | TLS listener on the main port         |
    /// | secure (default)            | missing  | throws unless explicit loopback port |
    /// | secure + compat port config | missing  | loopback-only API/MCP; no LAN listener|
    /// | secure + compat port config | valid    | TLS main + loopback plaintext compat  |
    /// | legacyPlaintextCompat       | any      | explicit loopback plaintext main port|
    ///
    /// The compatibility endpoint always binds `.loopback` and never replaces
    /// or downgrades the LAN-facing TLS listener.
    public enum LOCALBSecurityMode: Sendable {
        case secure
        case legacyPlaintextCompat
    }

    private var localbSecurityMode: LOCALBSecurityMode = .secure
    private var localbTransportIdentity: LOCALBTransportIdentityHandle?
    private var localbPlaintextCompatibilityPort: UInt16?
    private var plaintextCompatListener: (any WireListener)?
    /// Original typed LOCALBStatus behind a fail-closed transport decision
    /// (identity corrupt / index corrupt / mismatch / …), recorded by the
    /// transport policy so start() propagates the ORIGINAL failure instead
    /// of flattening every cause into transportIdentityMissing. A recorded
    /// failure takes PRIORITY over any configured identity: a re-applied
    /// policy decision on a reused server instance must never be bypassed by a
    /// stale cached identity. If a separate loopback compatibility port is
    /// explicitly configured, only the LAN listener is withheld while that
    /// local endpoint remains available.
    private var localbTransportDecisionFailure: LOCALBStatus?

    /// Called by LOCALBTransportPolicy.apply for .failClosed decisions.
    /// Recording a failure ALSO clears any configured identity — the latest
    /// decision owns the server state.
    public func recordLOCALBTransportFailure(
        _ status: LOCALBStatus,
        plaintextCompatibilityPort: Int? = nil
    ) {
        localbTransportDecisionFailure = status
        localbTransportIdentity = nil
        // A failed LAN identity must not erase the separately configured
        // loopback-only compatibility endpoint.
        listenerConfigurationFailure = nil
        configureCompatibilityPort(plaintextCompatibilityPort)
    }

    /// Explicit operator opt-in for the legacy plaintext listener. Without
    /// this call the server is in .secure mode: a missing or unusable LOCALB
    /// transport identity makes start() fail closed — plaintext is NEVER a
    /// silent fallback.
    public func configureLOCALBSecurityMode(_ mode: LOCALBSecurityMode) {
        localbSecurityMode = mode
    }

    /// Explicit operator action: enable the LOCALB TLS listener with a fully
    /// verified transport identity (see LOCALBTransportIdentityStore —
    /// certificate/private-key/SecIdentity chain already validated). Call
    /// before start(). Optionally keep a legacy plaintext listener on a
    /// SEPARATE port (explicit compatibility).
    public func configureLOCALBTransport(
        identity: LOCALBTransportIdentityHandle,
        plaintextCompatibilityPort: Int? = nil
    ) {
        // Configuring a NEW verified identity clears any stale fail-closed
        // decision from a previous policy round on this instance — success
        // and failure states never coexist.
        localbTransportDecisionFailure = nil
        listenerConfigurationFailure = nil
        localbTransportIdentity = identity
        configureCompatibilityPort(plaintextCompatibilityPort)
    }

    /// LOCALB B3 request-content authorization state. The coordinator is
    /// backed by the LOCALB registry; the trusted-checkpoint provider is
    /// supplied by the host (management plane). When nil, every protected
    /// route fails closed with 503.
    var localbRequestAuthorization:
        (coordinator: LOCALBPairingCoordinator,
         trustedCheckpoint: () throws -> LOCALBRegistryCheckpoint)?

    /// Explicit operator action: enable LOCALB V2 request-content
    /// authorization for protected routes. Permissions are ALWAYS derived
    /// server-side from the canonical method and route path through
    /// localbRoutePolicy(forMethod:routePath:) — the same table is used
    /// for challenge issuance and for request authorization.
    public func configureLOCALBRequestAuth(
        coordinator: LOCALBPairingCoordinator,
        trustedCheckpoint: @escaping () throws -> LOCALBRegistryCheckpoint
    ) {
        localbRequestAuthorization = (coordinator, trustedCheckpoint)
    }

    // MARK: - Init

    public init(
        port: Int,
        modelId: String,
        bindHost: String = "127.0.0.1",
        bonjourEnabled: Bool = true,
        digestCompactionDefaultKeep: Int? = nil,
        generateHandler: @escaping GenerateHandler,
        forkBranchHandler: @escaping ForkBranchHandler,
        deleteBranchHandler: @escaping DeleteBranchHandler,
        listBranchesHandler: @escaping ListBranchesHandler,
        checkHealthHandler: @escaping CheckHealthHandler,
        additionalModelEntriesProvider: @escaping @Sendable () -> [[String: Any]] = { [] },
        cancelGenerationHandler: CancelGenerationHandler? = nil,
        capabilitiesProvider: (() -> ModelCapabilityContract?)? = nil,
        baseConfigProvider: @escaping () -> ModelConfig = { ModelConfig() },
        continuationAdmission: ContinuationAdmissionHandler? = nil,
        continuationSettlement: ContinuationSettlementHandler? = nil,
        settlementConsumption: SettlementConsumptionHandler? = nil,
        managedContinuation: ManagedContinuationHandler? = nil,
        informationTurnProducer: InformationTurnProducerProvider? = nil,
        requestBudget: RequestBudgetHandler? = nil,
        requestAdmission: RequestAdmissionScheduler? = nil,
        passthroughProfileProvider: (@Sendable (String) -> PassthroughRoute?)? = nil,
        unknownModelProbe: (@Sendable (String) async -> Bool)? = nil,
        requestLimits: RequestLimits = .production
    ) {
        self.port = port
        let normalizedHost =
            bindHost.trimmingCharacters(
                in: .whitespacesAndNewlines
            )

        self.bindHost =
            normalizedHost.isEmpty
            ? "127.0.0.1"
            : normalizedHost

        self.bonjourEnabled = bonjourEnabled
        self.requestLimits = requestLimits

        let admission = requestAdmission
            ?? RequestAdmissionScheduler(limit: RuntimeTuning.requestConcurrencyLevel)
        // Publish FIFO enqueue/cancel/grant/release transitions at their source.
        // Updating only after acquire() resumes misses requests still waiting.
        admission.setSnapshotObserver { snapshot in
            RuntimeStateReporter.shared.setAdmission(
                active: snapshot.active, waiting: snapshot.waiting)
        }
        self.backendBox = BackendBox(
            Backend(
                modelId: modelId,
                generateHandler: generateHandler,
                forkBranchHandler: forkBranchHandler,
                deleteBranchHandler: deleteBranchHandler,
                listBranchesHandler: listBranchesHandler,
                checkHealthHandler: checkHealthHandler,
                additionalModelEntriesProvider: additionalModelEntriesProvider,
                cancelGenerationHandler: cancelGenerationHandler,
                capabilitiesProvider: capabilitiesProvider,
                baseConfigProvider: baseConfigProvider,
                continuationAdmission: continuationAdmission,
                continuationSettlement: continuationSettlement,
                settlementConsumption: settlementConsumption,
                managedContinuation: managedContinuation,
                informationTurnProducer: informationTurnProducer,
                digestCompactionDefaultKeep: digestCompactionDefaultKeep,
                requestBudget: requestBudget,
                requestAdmission: admission,
                passthroughProfileProvider: passthroughProfileProvider,
                unknownModelProbe: unknownModelProbe))
    }

    /// Best-effort terminal fact for a failed HTTP generation attempt.
    /// The raw engine error, prompt text and filesystem paths are deliberately
    /// excluded: the append-only audit carries only controlled classifications,
    /// request correlation, call count and settlement count.
    @discardableResult
    static func recordHTTPFailureAudit(
        executionID: String,
        requestID: String,
        wire: String,
        terminal: String,
        modelCalls: Int,
        settlementsWritten: Int,
        evidence: [String: String] = [:],
        databaseURL: URL = ManagedPaths.databaseURL
    ) -> FailureAudit.WriteResult? {
        do {
            let db = try ESISDatabase(url: databaseURL, createIfNeeded: true)
            defer { db.close() }
            try db.runMigrations()

            var safeEvidence = evidence
            safeEvidence["request_id"] = requestID
            safeEvidence["wire"] = wire
            safeEvidence["terminal"] = terminal
            let event = FailureAudit.Event(
                executionID: executionID,
                attempt: 1,
                phase: .g,
                cause: nil,
                origin: .request,
                evidence: safeEvidence,
                modelCalls: max(0, modelCalls),
                settlementsWritten: max(0, settlementsWritten),
                detail: "wire=\(wire) terminal=\(terminal)")
            let result = db.recordFailureAudit(event)
            RuntimeTraceLogger.shared.trace(
                "[FAILURE_AUDIT] wire=\(wire) execution=\(RuntimeTraceLogger.short(executionID)) "
                    + "persisted=\(result.auditPersisted ? 1 : 0) "
                    + "failure_class=\(result.failureClass ?? "none")")
            return result
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[FAILURE_AUDIT] wire=\(wire) execution=\(RuntimeTraceLogger.short(executionID)) "
                    + "persisted=0 failure_class=database_unavailable")
            return nil
        }
    }

    // MARK: - Lifecycle

    private func startPlaintextCompatListener(
        on port: UInt16
    ) throws {
        guard plaintextCompatListener == nil else { return }
        let compatListener: any WireListener
        switch listenerBackend {
        #if canImport(Network)
        case .network:
            compatListener = try NetworkTransport.makeListener(
                .init(
                    bindHost: "127.0.0.1",
                    port: port,
                    securityMode: .plaintext,
                    bonjourServiceName: nil,
                    bonjourServiceType: nil,
                    bonjourEnabled: false
                )
            )
        #endif
        case .socket:
            compatListener = try SocketWireListener(bindHost: "127.0.0.1", port: port)
        }
        compatListener.setNewConnectionHandler { [weak self] connection in
            self?.accept(connection, transportSecurity: .plaintextCompatibility())
        }
        compatListener.setStateUpdateHandler { state in
            switch state {
            case .ready:
                print(
                    "✅ [HTTPServer] loopback compatibility listener ready " +
                    "127.0.0.1:\(port)"
                )
            case .failed(let error):
                print(
                    "❌ [HTTPServer] loopback compatibility listener failed " +
                    "127.0.0.1:\(port): \(error.localizedDescription)"
                )
            case .cancelled:
                print(
                    "🛑 [HTTPServer] loopback compatibility listener stopped " +
                    "127.0.0.1:\(port)"
                )
            default:
                break
            }
        }
        plaintextCompatListener = compatListener
        compatListener.start(queue: queue)
    }

    /// Wait for the listener state; creation alone does not prove a successful bind.
    @MainActor
    private func waitUntilReady(
        _ candidate: any WireListener,
        endpoint: String,
        timeout: Duration
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while true {
            // Read the listener state before judging the deadline: this wait
            // runs on the main actor, so a synchronous main-thread stall
            // (TCC/keychain dialogs during launch) can outlast the whole
            // timeout even though the listener became ready meanwhile. A
            // ready listener must win over an expired deadline.
            switch candidate.state {
            case .ready:
                return
            case .failed(let error):
                throw NSError(
                    domain: "SimiGo.HTTPServer.ListenerStartup",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "\(endpoint) listener failed: \(error.localizedDescription)"]
                )
            case .cancelled:
                throw NSError(
                    domain: "SimiGo.HTTPServer.ListenerStartup",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "\(endpoint) listener was cancelled before becoming ready"]
                )
            default:
                guard clock.now < deadline else {
                    throw NSError(
                        domain: "SimiGo.HTTPServer.ListenerStartup",
                        code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "\(endpoint) listener did not become ready before the startup deadline"]
                    )
                }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
        }
    }

    /// Wait for the configured inference endpoint before returning startup
    /// success. In the one-port LAN configuration, the primary TLS listener
    /// serves both loopback and remote clients. An explicitly configured
    /// compatibility listener remains a local-only fallback.
    @MainActor
    func startAndWaitUntilReady(timeout: Duration = .seconds(10)) async throws {
        do {
            try start()

            let isLoopbackBind = InferenceNodeDefaults.isLoopbackBindHost(bindHost)

            // A loopback bind uses its primary listener. For LAN binds, use
            // an explicitly configured loopback compatibility listener only
            // when one exists; otherwise the single TLS listener is also the
            // local inference endpoint.
            let requiredLocalListener: (any WireListener)?
            if isLoopbackBind {
                requiredLocalListener = listener ?? plaintextCompatListener
            } else {
                // With the one-port configuration there is no compatibility
                // listener: the primary TLS listener also serves loopback.
                // An explicitly configured compatibility endpoint remains a
                // supported fallback for callers that opt into it themselves.
                requiredLocalListener = plaintextCompatListener ?? listener
            }
            guard let requiredLocalListener else {
                throw NSError(
                    domain: "SimiGo.HTTPServer.ListenerStartup",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "no inference listener was created"]
                )
            }
            let requiredLocalEndpoint: String
            if requiredLocalListener === listener {
                requiredLocalEndpoint = isLoopbackBind
                    ? "primary loopback inference"
                    : "single-port LAN TLS inference"
            } else {
                requiredLocalEndpoint = "loopback compatibility inference"
            }
            try await waitUntilReady(
                requiredLocalListener,
                endpoint: requiredLocalEndpoint,
                timeout: timeout
            )

            // A LAN bind has a second, TLS-only listener. Wait for it too in
            // the healthy case, but retain loopback inference if LAN TLS is
            // unavailable or fails asynchronously.
            if !isLoopbackBind,
               let lanListener = listener,
               lanListener !== requiredLocalListener {
                do {
                    try await waitUntilReady(
                        lanListener, endpoint: "LAN TLS", timeout: timeout)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    print(
                        "⚠️ [HTTPServer] local inference remains ready; LAN TLS is unavailable: \(error.localizedDescription)"
                    )
                }
            }
        } catch {
            // A failed local endpoint must never leave a partially started
            // server that the Runtime can mistakenly publish as ready.
            stop()
            throw error
        }
    }
    public func start() throws {
        if listener != nil {
            // The main endpoint is already running. A previous attempt may
            // have retained only the loopback endpoint after a LAN identity
            // failure; do not claim the missing TLS endpoint is started.
            return
        }
        if let listenerConfigurationFailure { throw listenerConfigurationFailure }
        guard let endpointPort = Self.endpointPort(for: port) else {
            throw ListenerConfigurationError.invalidPort(port)
        }
        #if !canImport(COpenSSL)
        // Without a TLS implementation the socket backend cannot serve a LAN
        // port, and it must not fall back to plaintext there.
        if case .socket = listenerBackend, case .secure = localbSecurityMode {
            throw SocketTransportError.tlsUnsupported
        }
        #endif

        let isLoopback = InferenceNodeDefaults.isLoopbackBindHost(bindHost)

        if case .secure = localbSecurityMode,
           let compatPort = localbPlaintextCompatibilityPort {
            // This local endpoint is required for on-device inference in LAN mode.
            // Let synchronous construction/bind errors fail Runtime startup.
            try startPlaintextCompatListener(on: compatPort)
        }

        let acceptSecurity: ConnectionContext.TransportSecurity
        let newListener: any WireListener
        #if canImport(Network)
        let securityMode: NetworkTransport.SecurityMode
        let bonjourServiceType: String
        switch localbSecurityMode {
        case .secure:
            // LAN TLS remains fail-closed. When its identity is missing or
            // invalid, preserve only the explicitly configured loopback API;
            // never substitute plaintext on the LAN-facing port.
            //
            // A LAN bind without a usable TLS identity refuses to start instead
            // of silently degrading to loopback-only, because the shipped
            // configuration never sets a compatibility port; degraded mode would
            // otherwise be the norm, not the exception. The fallback branches
            // below keep the explicit `plaintextCompatibilityPort` opt-in for
            // callers that configure one.
            if let failure = localbTransportDecisionFailure {
                if plaintextCompatListener != nil {
                    print(
                        "⚠️ [HTTPServer] LAN TLS unavailable (\(failure)); " +
                        "loopback API/MCP remains on 127.0.0.1:\(localbPlaintextCompatibilityPort ?? 0)"
                    )
                    return
                }
                throw failure
            }
            guard let identity = localbTransportIdentity else {
                if plaintextCompatListener != nil {
                    print(
                        "⚠️ [HTTPServer] LAN TLS identity missing; " +
                        "loopback API/MCP remains on 127.0.0.1:\(localbPlaintextCompatibilityPort ?? 0)"
                    )
                    return
                }
                throw LOCALBStatus.transportIdentityMissing
            }
            securityMode = .tls(
                identity: identity.secIdentity,
                spkiSHA256Hex: identity.spkiSHA256Hex
            )
            bonjourServiceType = "_simigo._tcp"
            acceptSecurity = .tls(spkiSHA256Hex: identity.spkiSHA256Hex)
        case .legacyPlaintextCompat:
            // Listener-boundary invariant: legacy plaintext is loopback-only.
            guard isLoopback else {
                throw LOCALBStatus.plaintextNotAllowedOnLAN
            }
            securityMode = .plaintext
            bonjourServiceType = "_http._tcp"
            acceptSecurity = .plainHTTP
        }

        do {
            switch listenerBackend {
            case .network:
                newListener = try NetworkTransport.makeListener(
                    .init(
                        bindHost: bindHost,
                        port: endpointPort,
                        securityMode: securityMode,
                        bonjourServiceName: "SimiGo",
                        bonjourServiceType: bonjourServiceType,
                        bonjourEnabled: bonjourEnabled
                    )
                )
            case .socket:
                newListener = try SocketWireListener(bindHost: bindHost, port: endpointPort)
            }
        } catch NetworkTransport.Failure.identityUnusable {
            if plaintextCompatListener != nil {
                print(
                    "⚠️ [HTTPServer] LAN TLS identity unusable; " +
                    "loopback API/MCP remains on 127.0.0.1:\(localbPlaintextCompatibilityPort ?? 0)"
                )
                return
            }
            throw LOCALBStatus.transportIdentityMismatch
        } catch {
            // Do not discard a working local service because the LAN listener
            // failed to bind. With no local listener, propagate the failure.
            if plaintextCompatListener != nil {
                print(
                    "❌ [HTTPServer] LAN listener creation failed; " +
                    "loopback API/MCP remains available: \(error.localizedDescription)"
                )
                return
            }
            throw error
        }
        #else
        #if canImport(COpenSSL)
        // Off Apple the socket listener is the only backend. TLS is terminated
        // by the platform's OpenSSL, with the same boundary the Network
        // listener offers: the LOCALB self-signed identity, its SPKI pin, and
        // client authentication left to the LOCALB challenge.
        if case .secure = localbSecurityMode {
            if let failure = localbTransportDecisionFailure {
                if plaintextCompatListener != nil {
                    print(
                        "⚠️ [HTTPServer] LAN TLS unavailable (\(failure)); " +
                        "loopback API/MCP remains on 127.0.0.1:\(localbPlaintextCompatibilityPort ?? 0)"
                    )
                    return
                }
                throw failure
            }
            guard let identity = localbTransportIdentity else {
                if plaintextCompatListener != nil {
                    print(
                        "⚠️ [HTTPServer] LAN TLS identity missing; " +
                        "loopback API/MCP remains on 127.0.0.1:\(localbPlaintextCompatibilityPort ?? 0)"
                    )
                    return
                }
                throw LOCALBStatus.transportIdentityMissing
            }
            let context: PlatformTLSContext
            do {
                context = try PlatformTLSContext(
                    certificateDER: identity.certificateDER,
                    keyDER: identity.privateKeyPKCS8DER)
            } catch {
                // A stored identity that cannot build a context is the same
                // class of failure as an unusable SecIdentity: keep the local
                // endpoint if one was asked for, otherwise refuse to start.
                if plaintextCompatListener != nil {
                    print(
                        "⚠️ [HTTPServer] LAN TLS identity unusable; " +
                        "loopback API/MCP remains on 127.0.0.1:\(localbPlaintextCompatibilityPort ?? 0)"
                    )
                    return
                }
                throw error
            }
            acceptSecurity = .tls(spkiSHA256Hex: identity.spkiSHA256Hex)
            newListener = try SocketWireListener(
                bindHost: bindHost, port: endpointPort, tls: context)
        } else {
            // The listener-boundary invariant the legacy plaintext branch
            // enforces above: plaintext is loopback only.
            guard isLoopback else {
                throw LOCALBStatus.plaintextNotAllowedOnLAN
            }
            acceptSecurity = .plainHTTP
            newListener = try SocketWireListener(bindHost: bindHost, port: endpointPort)
        }
        #else
        // ponytail: no Network.framework and no OpenSSL, so the socket listener
        // is plaintext loopback only. A LAN bind fails closed here instead of
        // serving plaintext on a LAN-facing port; the secure mode already threw
        // at the top of start().
        guard isLoopback else {
            throw LOCALBStatus.plaintextNotAllowedOnLAN
        }
        acceptSecurity = .plainHTTP
        newListener = try SocketWireListener(bindHost: bindHost, port: endpointPort)
        #endif
        #endif

        newListener.setNewConnectionHandler { [weak self] connection in
            self?.accept(connection, transportSecurity: acceptSecurity)
        }

        newListener.setStateUpdateHandler { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                print(
                    "✅ [HTTPServer] 监听 " +
                    "\(self.bindHost):\(self.port) " +
                    "model=\(self.modelId)"
                )
            case .failed(let error):
                print(
                    "❌ [HTTPServer] main listener failed " +
                    "\(self.bindHost):\(self.port): " +
                    "\(error.localizedDescription)"
                )
            case .cancelled:
                print("🛑 [HTTPServer] listener stopped")
            default:
                break
            }
        }

        listener = newListener
        newListener.start(queue: queue)
    }

    public func stop() {
        // cancel() is asynchronous: until the listener reports .cancelled the
        // kernel still owns the port, and a start() on the same port fails with
        // EADDRINUSE. Main-actor serialisation used to hide this on the restart
        // path; once the request path runs off-main, back-to-back stop/start
        // rebinds before the port is released. Bounded: cancel is local, and a
        // listener that never reports must not hold shutdown forever.
        if let old = listener {
            old.cancel()
            Self.waitUntilCancelled(old)
        }
        listener = nil
        if let old = plaintextCompatListener {
            old.cancel()
            Self.waitUntilCancelled(old)
        }
        plaintextCompatListener = nil

        // Queued turns must not wait for a slot that stop() will never release.
        requestAdmission.beginShutdown()

        let contexts: [ConnectionContext] = connectionLock.withLock {
            let live = Array(connections.values)
            let orphans = Array(detachedOrphans.values)
            connections.removeAll()
            // A detached request left `connections` when its client closed;
            // shutdown must reclaim it from the orphan registry too, or the
            // generation keeps running past Runtime stop.
            let liveKeys = Set(live.map(\.key))
            return live + orphans.filter { !liveKeys.contains($0.key) }
        }

        for context in contexts {
            context.markCancelledByRuntime()
            terminate(
                context,
                cancelGeneration: true
            )
        }

        responsesStore.clear()
    }

    /// Blocks until the listener reports `.cancelled`, or the deadline passes.
    /// Called only from `stop()`; a cancel that is already complete returns at once.
    private static func waitUntilCancelled(
        _ listener: any WireListener, timeout: TimeInterval = 1.0
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if case .cancelled = listener.state { return }
            Thread.sleep(forTimeInterval: 0.002)
        }
    }

    // MARK: - Connection Lifecycle

    private func accept(
        _ connection: any WireConnection,
        transportSecurity: ConnectionContext.TransportSecurity = .plainHTTP
    ) {
        // Bound sockets before allocating a ConnectionContext, receive task,
        // or per-connection queue. The dictionary includes peers that have
        // not sent a complete request header.
        let context: ConnectionContext? = connectionLock.withLock {
            guard connections.count < requestLimits.maxConnections else {
                refusedOverCapCount += 1
                return nil
            }
            let context = ConnectionContext(
                connection: connection,
                transportSecurity: transportSecurity
            )
            connections[context.key] = context
            return context
        }
        guard let context else {
            // An accepted connection is still in setup until it is started.
            // Starting then immediately cancelling makes the over-cap refusal
            // observable to a TLS peer; cancelling an unstarted accepted
            // connection can leave the remote handshake waiting indefinitely.
            let wireConnection: any WireConnection = connection
            wireConnection.start(queue: queue)
            wireConnection.cancel()
            return
        }

        context.connection.setWireStateUpdateHandler {
            [weak self, weak context] state in

            guard let self, let context else {
                return
            }

            switch state {
            case .failed, .cancelled:
                self.terminateForClientGone(context)

            default:
                break
            }
        }

        // Peer-close listener callback in generation; the EOF path and state-failure
        // path share terminate. r= prints a 6-character short ID that joins [LC] lines.
        // The callback enters from receive completion (@Sendable, connection queue);
        // terminate is MainActor-isolated, so a Task hop runs it with no lock held.
        context.onPeerClosed = { [weak self, weak context] in
            guard let context else {
                return
            }

            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] peerClosed r=\(String(context.requestId.dropFirst(4).prefix(6)))"
            )

            Task { @MainActor [weak self, weak context] in
                guard let self, let context else {
                    return
                }

                self.terminateForClientGone(context)
            }
        }

        // Each connection owns a serial queue. A blocking callback on one connection
        // (for example os_state dispatch_sync waiting on a main-actor event) must not
        // freeze all connection I/O and listener callbacks, which would make the
        // service globally unresponsive. With per-connection isolation, a block stalls
        // only that connection; other connections and the listener keep running.
        context.connection.start(queue: DispatchQueue(
            label: "com.simigo.httpserver.conn.\(context.key)"))

        let task = Task {
            [weak self, weak context] in

            guard let self, let context else {
                return
            }

            do {
                guard !context.closed else {
                    return
                }

                let request =
                    try await self.readRequest(
                        from: connection
                    )

                guard !context.closed else {
                    return
                }

                try await self.route(
                    request,
                    context: context
                )

            } catch HTTPServerError.requestReadTimedOut {
                // The receive deadline cancels the underlying connection;
                // terminate removes the context and releases its admission slot.
                self.terminateForClientGone(context)

            } catch HTTPServerError.clientDisconnected {
                // A peer can close while the header/body read is suspended.
                // This is not a malformed live request: no 400 response can be
                // delivered, and the connection/admission slot must be released
                // through the same idempotent disconnect lifecycle.
                self.terminateForClientGone(context)

            } catch is CancellationError {
                // terminate() owns cancellation.

            } catch {
                guard !context.closed else {
                    return
                }

                let serverError =
                    error as? HTTPServerError

                let status =
                    serverError?.statusCode ?? 400

                let message =
                    serverError?.message ??
                    error.localizedDescription

                self.sendError(
                    message,
                    status: status,
                    on: connection,
                    context: context
                )
            }
        }

        if !context.setRequestTask(task) {
            task.cancel()
        }
    }

    func finish(_ context: ConnectionContext) {
        context.markClosed()

        connectionLock.withLock {
            guard connections[context.key] === context else {
                return
            }

            connections.removeValue(
                forKey: context.key
            )
        }
    }

    // terminate uses module-default MainActor isolation; do not annotate it explicitly:
    // explicit isolation makes connection-queue call sites hard warnings. Entries from
    // connection-queue callbacks must hop to the main actor (see onPeerClosed).
    //
    // detach is client-disconnect-only. A running local prefill is hardware work;
    // a remote watchdog is not its semantic end. If the detached generation
    // reaches its completed-turn boundary without cancellation/yield, it may claim
    // and persist the answer, but the closed connection remains fail-closed for
    // outbound events. Manual cancel, Runtime shutdown and a contended orphan yield
    // do not acquire this settlement claim.
    func terminate(
        _ context: ConnectionContext,
        cancelGeneration: Bool,
        detach: Bool = false
    ) {
        let result =
            context.closeAndTakeRequestTask(
                cancelGeneration: cancelGeneration,
                detach: detach,
                claimDetachSlot: { [weak self] in
                    self?.beginDetachedRequest(context) ?? false
                }
            )

        connectionLock.withLock {
            if connections[context.key] === context {
                connections.removeValue(
                    forKey: context.key
                )
            }
        }

        if result.detached {
            // Orphans are registered here: detach removes the connection from
            // `connections`, so retry requests cannot find the orphan through it;
            // must yield inside prefill loop (see yieldDetachedOrphans).
            connectionLock.withLock {
                detachedOrphans[context.key] = context
            }

            // A contender that queued before this detach already ran its single
            // yield check (`yieldDetachedOrphans`) and found no orphan yet, so
            // without a re-check here it waits out the whole prefill nobody will
            // read: 86 s on 2026-12-08 19:00 (a topic-backfill request whose
            // caller left 0.2 s after the live turn enqueued). The policy is
            // already "a contended orphan yields"; this only applies it at the
            // moment the orphan exists instead of at its first generated chunk.
            if !requestAdmission.waitingRequestIDs().isEmpty {
                stopDetachedOrphanIfContended(context)
            }

            // The slot returns on task end; at once if the task ended or is absent before dequeue.
            if let task = result.requestTask {
                Task { [weak self] in
                    _ = await task.value
                    self?.endDetachedRequest(context.key)
                }
            } else {
                endDetachedRequest(context.key)
            }

            RuntimeTraceLogger.shared.trace(
                "[DETACH] r=\(context.requestId) slots=\(Self.maxDetachedRequests)"
            )
        } else {
            result.requestTask?.cancel()

            if result.shouldCancelGeneration {
                cancelGenerationHandler?(
                    context.requestId
                )
            }
        }

        context.connection.cancel()
    }

    /// Client gone (disconnect / send failure / heartbeat failure): detach and run on.
    /// Manual cancel and runtime shutdown use `terminate(cancelGeneration:)` instead.
    func terminateForClientGone(_ context: ConnectionContext) {
        terminate(
            context,
            cancelGeneration: true,
            detach: true
        )
    }

    /// Cap on generations that may run to completion after a disconnect. The host runs
    /// one model serially, so an orphan is not concurrency but a foreground that left
    /// while the background still pays a cold prefill. A cap of 1 stops a disconnect
    /// storm from queueing unconsumed prefills on the gate; the rest are cancelled.
    ///
    /// The request concurrency tier does not change this cap. The tier relaxes the
    /// number of in-flight requests, but an orphan occupies the single engine
    /// execution window; scaling the cap with the tier would only put unconsumed
    /// prefills ahead of real requests.
    private static let maxDetachedRequests = 1

    private let detachedLock = NSLock()
    private var detachedInFlight = 0
    /// Structured view of detach bookkeeping: decisions read this, not `[DETACH]` text.
    struct DetachedSnapshot: Sendable, Equatable {
        /// Orphans currently registered that still hold an engine window that may be yielded.
        let active: Int
        /// Cumulative registrations: disconnects accepted to run to completion.
        let registered: Int
        /// Cumulative disconnects refused continuation past the cap; these are cancelled.
        let refused: Int
        /// Cumulative engine yields made voluntarily under contention.
        let yielded: Int
        /// Recently registered orphan requests that keep running (short ids, at most 8).
        /// Keeps the identity of which request detached.
        let ids: [String]
    }

    private var detachedRegisteredCount = 0
    private var detachedRefusedCount = 0
    private var detachedYieldedCount = 0
    private var detachedRegisteredIDs: [String] = []

    func detachedSnapshot() -> DetachedSnapshot {
        detachedLock.lock()
        defer { detachedLock.unlock() }
        return DetachedSnapshot(
            active: detachedInFlight,
            registered: detachedRegisteredCount,
            refused: detachedRefusedCount,
            yielded: detachedYieldedCount,
            ids: detachedRegisteredIDs
        )
    }

    /// In-flight disconnect orphans (`detachedByClient` and still holding the engine).
    /// A yield must land before the prefill commits: the vendor's prefix proof
    /// `interruptedPrefixBoundary()` holds only while this round is uncommitted;
    /// cancelling after the prefill finishes and commits always gives
    /// `ledgerDisagrees` (rows ≠ ledger 0), losing the whole paid prefill so the next
    /// round can only rebuild.
    private var detachedOrphans: [ObjectIdentifier: ConnectionContext] = [:]

    private func beginDetachedRequest(_ context: ConnectionContext) -> Bool {
        detachedLock.lock()
        defer { detachedLock.unlock() }
        guard detachedInFlight < Self.maxDetachedRequests else {
            detachedRefusedCount += 1
            return false
        }
        detachedInFlight += 1
        detachedRegisteredCount += 1
        detachedRegisteredIDs.append(RuntimeTraceLogger.short(context.requestId))
        if detachedRegisteredIDs.count > 8 {
            detachedRegisteredIDs.removeFirst(detachedRegisteredIDs.count - 8)
        }
        return true
    }

    private func endDetachedRequest(_ key: ObjectIdentifier) {
        detachedLock.lock()
        if detachedInFlight > 0 {
            detachedInFlight -= 1
        }
        detachedLock.unlock()
        _ = connectionLock.withLock {
            detachedOrphans.removeValue(forKey: key)
        }
    }

    /// Orphan yield: after a disconnect this round runs to completion by default; if a
    /// request with a different question has entered the generation window (waiting or
    /// using the engine), nobody will consume the orphan's answer, so stop it at the
    /// next token boundary through the standard cancellation wiring. The engine keeps
    /// the provable prefix per its own criteria, and the protocol layer stays
    /// fail-closed (no settlement, no commit). A retry with the same promptDigest does
    /// not yield — it is the orphan's consumer: once the orphan settles, the retry is
    /// served by reusableAnswer before admission in under a second (zero model calls).
    /// Killing the orphan forces the retry to pay a cold prefill again, which under a
    /// client that resends on timeout becomes a livelock where no round ever completes.
    /// With nobody waiting, or only same-question retries waiting, the round runs to
    /// completion.
    nonisolated func stopDetachedOrphanIfContended(_ context: ConnectionContext) {
        guard context.detachedByClient else { return }
        guard orphanShouldYield(context) else { return }
        stopDetachedOrphan(context)
    }

    /// New request queues for the engine: an in-flight orphan of another question yields.
    ///
    /// The only difference from `stopDetachedOrphanIfContended` is when it fires:
    /// that path waits until the orphan emits its first chunk, when the prefill has
    /// already finished and committed and a cancel only turns the paid prefill into
    /// `memPoolCaptureRefused`. Here the cancel happens as the retry enters the
    /// admission queue, so the cancellation point falls on a chunk boundary of the
    /// prefill loop (the sole cancellation point of `forEachChunk`); the prefix stays
    /// provable and the retry can reuse the memory pool to compute only the rest.
    /// `incomingDigest` is the new contender not yet enqueued (the yield runs before
    /// acquire); same-question retries do not yield (see orphanShouldYield).
    nonisolated func yieldDetachedOrphans(incomingDigest: String?) {
        let orphans = connectionLock.withLock { Array(detachedOrphans.values) }
        for orphan in orphans {
            if orphanShouldYield(orphan, incomingDigest: incomingDigest) {
                stopDetachedOrphan(orphan)
            }
        }
    }

    nonisolated private func stopDetachedOrphan(_ context: ConnectionContext) {
        guard let task = context.takeDetachedRequestTask() else { return }

        task.cancel()
        detachedLock.lock()
        detachedYieldedCount += 1
        detachedLock.unlock()
        RuntimeTraceLogger.shared.trace(
            "[DETACH] stop=1 r=\(context.requestId) reason=generation_contended"
        )
    }

    /// Whether an orphan should yield to contention. It yields only for a different
    /// question, or when the digest cannot be decided (missing/stale), which is
    /// fail-safe; when every contender is the same question (same promptDigest) it
    /// does not yield. After detach this connection is out of `connections`, so a live
    /// generation seen here belongs to someone else; requests queueing for admission
    /// have not yet called `markGenerationStarted()`, so the admission queue's wait
    /// list supplies them. `incomingDigest` is the contender passed in at queueing.
    nonisolated private func orphanShouldYield(
        _ orphan: ConnectionContext, incomingDigest: String? = nil) -> Bool {
        let orphanDigest = RequestBudgetController.shared.promptDigest(
            requestID: orphan.requestId)
        if let incomingDigest, incomingDigest != orphanDigest { return true }
        let live = connectionLock.withLock {
            connections.values.filter {
                $0.generationStarted && $0.requestId != orphan.requestId
            }
        }
        let waiting = requestAdmission.waitingRequestIDs()
        // No contender → run to completion: this is the orphan window's semantics and
        // must not invert to "yield unconditionally" just because the digest is absent.
        // suspend/resume window probes skip remember (model_not_loaded), leaving the
        // orphan digest nil; yielding then kills an uncontended orphan whose retry is
        // still in IS prepare, not yet enqueued. With a contender, nil still yields.
        if live.isEmpty && waiting.isEmpty { return false }
        for other in live {
            let digest = RequestBudgetController.shared.promptDigest(requestID: other.requestId)
            if digest == nil || digest != orphanDigest { return true }
        }
        for id in waiting {
            let digest = RequestBudgetController.shared.promptDigest(requestID: id)
            if digest == nil || digest != orphanDigest { return true }
        }
        return false
    }

    // MARK: - Route 04 request admission

    enum GenerationAdmissionSlot {
        case local(RequestAdmissionScheduler.Ticket)
        case provider
    }

    /// Take a bounded in-flight slot for one generation window. The slot is
    /// taken after the IS/reuse/budget gates and before any SSE head or model
    /// work, so a saturated queue is refused as a real HTTP 503 instead of a
    /// terminal event on an already-accepted stream.
    ///
    /// The slot is taken before `markGenerationStarted()`: a queued turn has
    /// not begun generating, so a peer close must cancel it and leave the
    /// queue instead of qualifying for the detached-orphan window.
    func acquireGenerationAdmission(
        for context: ConnectionContext,
        endpoint: String,
        modelID: String? = nil
    ) async -> GenerationAdmissionSlot? {
        if let modelID, modelID != self.modelId {
            RuntimeTraceLogger.shared.trace(
                "[ADMIT] provider_bypass r=\(RuntimeTraceLogger.short(context.requestId)) "
                    + "endpoint=\(endpoint) model=\(modelID)")
            return .provider
        }
        context.armPeerCloseWatchWhileWaiting()
        // This request is about to take the engine window: an in-flight orphan yields at
        // prefill, rather than finishing a paid prefill and then being killed (see below).
        // yieldDetachedOrphans).
        yieldDetachedOrphans(
            incomingDigest: RequestBudgetController.shared.promptDigest(
                requestID: context.requestId))
        let started = Date()
        let result = await requestAdmission.acquire(requestId: context.requestId)
        let waitedMs = Int(Date().timeIntervalSince(started) * 1000)
        let snapshot = requestAdmission.debugSnapshot()

        switch result {
        case .admitted(let ticket):
            // agent/branch land with the admission row: each request keeps one traceable
            // identity line, which is what `[PROTOCOL] arrive` exists to provide.
            RuntimeTraceLogger.shared.trace(
                "[ADMIT] grant r=\(RuntimeTraceLogger.short(context.requestId)) endpoint=\(endpoint)"
                    + " agent=\(context.agentId ?? "default")"
                    + " branch=\(context.logicalBranchId ?? "main")"
                    + " level=\(snapshot.capacity) active=\(snapshot.active)"
                    + " waiting=\(snapshot.waiting) waited=\(waitedMs)ms")
            return .local(ticket)

        case .queueFull:
            RuntimeTraceLogger.shared.trace(
                "[ADMIT] reject r=\(RuntimeTraceLogger.short(context.requestId)) endpoint=\(endpoint)"
                    + " reason=queue_full level=\(snapshot.capacity)"
                    + " active=\(snapshot.active) waiting=\(snapshot.waiting)")
            sendError(
                "Server concurrency queue is full; retry shortly",
                status: 503,
                on: context.connection,
                context: context)
            return nil

        case .cancelled:
            RuntimeTraceLogger.shared.trace(
                "[ADMIT] cancel r=\(RuntimeTraceLogger.short(context.requestId)) endpoint=\(endpoint)")
            return nil

        case .shuttingDown:
            RuntimeTraceLogger.shared.trace(
                "[ADMIT] reject r=\(RuntimeTraceLogger.short(context.requestId)) endpoint=\(endpoint)"
                    + " reason=shutting_down")
            sendError(
                "Server is shutting down",
                status: 503,
                on: context.connection,
                context: context)
            return nil
        }
    }

    func releaseGenerationAdmission(
        _ slot: GenerationAdmissionSlot,
        endpoint: String
    ) {
        guard case .local(let ticket) = slot else { return }
        requestAdmission.release(ticket)
        // Keep only "who released": level/active/waiting duplicate release; the truth
        // lives in the admission field of `state/runtime.json`. Release pairs with LC's
        // RELEASED, so it is verbose by default; grant/reject/cancel stay.
        RuntimeTraceLogger.shared.traceVerbose(
            "[ADMIT] release r=\(RuntimeTraceLogger.short(ticket.requestId)) endpoint=\(endpoint)")
    }

    // MARK: - SSE Heartbeat

    /// Keepalive for the long-context silent window.
    ///
    /// A streaming response emits no bytes between headers/first event and first token
    /// (16k-token cold prefill can take 50s+), so the client stream watchdog kills
    /// the connection; the orphan inference also goes undetected since silence yields no
    /// send failure, holding the global generation gate while every retry queues.
    ///
    /// The heartbeat injects an SSE comment line (": ...", which the spec requires
    /// parsers to ignore) during silence, and surfaces a dead connection's send error at
    /// next heartbeat → terminate → cancel generation, release the gate. It is not
    /// injected while real data flows. Streaming only; cancel the returned Task.
    /// `interval` defaults to `tuning.sseHeartbeatSeconds` (5 s).
    func startSSEHeartbeat(
        for context: ConnectionContext,
        interval: TimeInterval? = nil,
        makeEvent: (@Sendable () -> Data?)? = nil
    ) -> Task<Void, Never> {
        let interval = interval ?? RuntimeConfig.tuning.sseHeartbeatSeconds

        let quietThreshold = interval * 0.9

        return Task { [weak self, weak context] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))

                guard !Task.isCancelled else { return }

                guard
                    let self,
                    let context,
                    !context.closed
                else {
                    return
                }

                guard
                    context.secondsSinceOutboundActivity
                        >= quietThreshold
                else {
                    continue
                }

                context.sendQueue.async {
                    [weak self, weak context] in

                    guard
                        let self,
                        let context,
                        context.canSend()
                    else {
                        return
                    }

                    // Heartbeat does not touchOutboundActivity: it is not data, so it
                    // must not flatten the next interval's silence check. If makeEvent
                    // supplies a real in-protocol event, send the event instead — the
                    // frontend watchdog counts event silence; comment lines do not
                    // satisfy.
                    if let makeEvent, let event = makeEvent() {
                        context.connection.send(
                            event,
                            isComplete: false,
                            completion: {
                                [weak self, weak context] error in

                                guard
                                    let self,
                                    let context
                                else {
                                    return
                                }

                                if error != nil {
                                    self.terminateForClientGone(
                                        context
                                    )
                                }
                            }
                        )
                    } else {
                        context.connection.send(
                            Data(": keepalive\n\n".utf8),
                            isComplete: false,
                            completion: {
                                [weak self, weak context] error in

                                guard
                                    let self,
                                    let context
                                else {
                                    return
                                }

                                if error != nil {
                                    self.terminateForClientGone(
                                        context
                                    )
                                }
                            }
                        )
                    }
                }
            }
        }
    }

    // MARK: - Routing

    // MARK: - LOCALB Route Permissions & Request Authorization (B3)

    /// Browser-origin requests are outside the native Agent API contract.
    /// Reject them before identity resolution or route dispatch: loopback
    /// connectivity alone must not turn a website into an Owner/IS client.
    nonisolated static func hasBrowserOriginHeader(_ headers: [String: String]) -> Bool {
        headers.keys.contains {
            $0.caseInsensitiveCompare("origin") == .orderedSame
        }
    }

    /// The single trusted route decision. The three states are strictly
    /// distinct — there is no nil case, so an explicitly denied route can
    /// never be mistaken for an open one, and an unknown route can never
    /// degrade to "no authorization required".
    enum LOCALBRoutePolicy: Equatable, Sendable {
        /// No proof required: OPTIONS preflight, health probes, and the
        /// challenge endpoint itself.
        case open
        /// Requires a verified V2 proof carrying exactly this permission.
        case protected(permission: LOCALBPermission)
        /// The operator's own page (`/ui`). Not an API surface and not an Agent
        /// door: it is served only to a loopback peer on the plaintext listener,
        /// because a browser cannot run the challenge → proof → consume ceremony
        /// a TLS listener requires. Every other peer is refused by name instead
        /// of being handed a page it could not use.
        case operatorSurface(reason: String)
        /// Explicitly refused under the LOCALB regime, with a machine-
        /// readable reason. Distinct from `open` at every enforcement
        /// point: challenge issuance, request authorization, and dispatch.
        case denied(reason: String)
    }

    /// The plaintext loopback compatibility surface serves protected routes
    /// WITHOUT the proof ceremony only for this explicit allowlist.
    /// P-BRANCH-CONTROL is deliberately absent: branch operations always run
    /// the full challenge → proof → consume ceremony, on loopback too. The
    /// compatibility surface is never a shortcut, and permissions added later
    /// do not silently join it.
    nonisolated static let localbPlaintextLoopbackPermissions: Set<LOCALBPermission> = [
        .inference, .informationRead, .srsWrite
    ]

    /// The single trusted route→policy table. Challenge issuance and
    /// request authorization MUST both derive their decision through this
    /// function; a permission is never taken from a client header, query
    /// parameter, or JSON field.
    nonisolated static func localbRoutePolicy(
        forMethod method: String,
        routePath: String
    ) -> LOCALBRoutePolicy {
        switch (method, routePath) {
        case ("OPTIONS", _),
             ("POST", "/v1/simigo/clients"),
             ("POST", "/v1/simigo/clients/revoke"),
             ("GET", "/health"),
             ("HEAD", "/health"),
             ("POST", "/localb/auth/challenge"):
            return .open
        case ("GET", "/v1/simigo/env"),
             ("GET", "/v1/simigo/brief"),
             ("GET", "/v1/simigo/notes"),
             ("GET", "/v1/simigo/roots"),
             ("GET", "/v1/simigo/is/status"),
             ("GET", "/v1/models"), ("GET", "/models"),
             ("GET", "/v1/simigo/is/settlement"),
             ("GET", "/v1/simigo/is/dependency"),
             ("GET", "/v1/simigo/is/file"),
             ("GET", "/v1/simigo/is/object"):
            return .protected(permission: .informationRead)
        case ("GET", "/v1/simigo/search"),
             ("POST", "/v1/simigo/search"),
             ("PUT", "/v1/simigo/roots"),
             ("POST", "/v1/simigo/roots"),
             ("POST", "/v1/simigo/is/reconcile"),
             ("POST", "/v1/simigo/is/declare-reuse"),
             // The HTTP doors onto the same settlement tools an MCP client gets:
             // a plain-HTTP agent asks and reports without a tool registry.
             ("POST", "/v1/simigo/es/settle"),
             ("POST", "/v1/simigo/es/consume"),
             // Product hooks write IS as MCP does: notes and turns are SRS writes.
             ("POST", "/v1/simigo/notes"),
             ("POST", "/v1/simigo/chats/rounds"),
             ("POST", "/mcp"), ("GET", "/mcp"):
            return .protected(permission: .srsWrite)
        case ("POST", "/v1/chat/completions"),
             ("POST", "/chat/completions"),
             ("POST", "/v1/completions"),
             ("POST", "/completions"),
             // Model selection is inference but tears down others' execution state,
             // so it skips open: plaintext loopback passes (P-INFERENCE), TLS must prove.
             ("POST", "/v1/simigo/models/load"),
             ("POST", "/v1/responses"),
             ("POST", "/v1/messages"):
            return .protected(permission: .inference)
        case ("POST", "/v1/branches/fork"),
             ("POST", "/v1/branches/delete"),
             ("POST", "/v1/branches/list"):
            // Branch operations carry their own least-privilege permission.
            // With a dedicated permission the routes are protected: never
            // open, never part of P-INFERENCE, and unauthorized clients are
            // refused at challenge issuance and at dispatch by the same
            // registry validation as every other protected route.
            return .protected(permission: .branchControl)
        default:
            if method == "GET", routePath.hasPrefix("/v1/models/") {
                return .protected(permission: .informationRead)
            }
            // The shell's page. Deliberately outside `/v1/`: no model, no
            // permission bit, no client identity — it is the operator's own
            // browser on the operator's own machine.
            if (method == "GET" || method == "HEAD"),
               routePath == WebUIAssets.routePrefix
                   || routePath.hasPrefix(WebUIAssets.routePrefix + "/")
            {
                return .operatorSurface(reason: "UI_LOOPBACK_PLAINTEXT_ONLY")
            }
            // MCP OAuth discovery probes (RFC 9728 / RFC 8414).
            // These paths do not exist and must answer 404; answering 403
            // LOCALB_ROUTE_UNKNOWN makes the client read an auth failure and
            // drive the authorization/retry loop. Pass them to the route switch,
            // which answers 404 truthfully.
            if method == "GET", routePath.contains("/.well-known/") {
                return .open
            }
            // Fail-closed default: anything not explicitly open or
            // protected is denied. The route switch can still answer 404,
            // but only after this explicit denial has been considered.
            return .denied(reason: "LOCALB_ROUTE_UNKNOWN")
        }
    }

    /// HTTP routes that enter the shared API/MCP Client identity boundary.
    /// Credential administration is loopback-only; health and LOCALB pairing challenge remain open.
    nonisolated static func requiresClientIdentity(method: String, routePath: String) -> Bool {
        guard method != "OPTIONS",
              routePath != "/health",
              routePath != "/localb/auth/challenge",
              routePath != "/v1/simigo/clients",
              routePath != "/v1/simigo/clients/revoke"
        else { return false }
        if routePath == "/mcp" { return true }
        if routePath.hasPrefix("/v1/") { return true }
        return ["/models", "/chat/completions", "/completions"].contains(routePath)
    }

    nonisolated static func isOwnerOnlyInformationRoute(
        method: String, path: String
    ) -> Bool {
        switch (method, path) {
        case ("GET", "/v1/simigo/env"),
             ("GET", "/v1/simigo/roots"),
             ("GET", "/v1/simigo/is/status"),
             ("GET", "/v1/simigo/is/dependency"),
             ("GET", "/v1/simigo/is/file"),
             ("GET", "/v1/simigo/is/object"),
             ("POST", "/v1/simigo/is/reconcile"),
             ("PUT", "/v1/simigo/roots"),
             ("POST", "/v1/simigo/roots"),
             ("POST", "/v1/branches/fork"),
             ("POST", "/v1/branches/delete"),
             ("POST", "/v1/branches/list"):
            return true
        default:
            return false
        }
    }

    /// Identity-selection headers that the signed request contract does
    /// NOT cover (LOCALBHTTPRequestV1 signs method, authority, target,
    /// content type, content encoding, and body — never arbitrary
    /// headers). On protected routes a client may select execution
    /// identity ONLY through signed JSON fields such as `agent_id`,
    /// `session_id`, `branch_id`, or `thread_id`.
    nonisolated static func localbIdentitySelectionHeaders()
        -> Set<String> {
        [
            "x-simigo-agent",
            "x-agent-id",
            "x-simigo-session",
            "x-session-id",
            "session-id",
            "thread-id",
            "x-thread-id",
            "x-codex-thread-id",
            "x-logical-branch-id",
            "x-branch-id",
            // Carries a thread_id JSON payload used for thread selection.
            "x-codex-turn-metadata",
        ]
    }

    /// Returns the first identity-selection header whose value would
    /// actually select an identity (non-empty after trimming), if any.
    /// Whitespace-only values select nothing and are not violations.
    /// Callers must REJECT the request — never strip the header and let
    /// it fall through to a default identity, which would change the
    /// execution semantics while appearing to succeed.
    nonisolated static func localbIdentityViolation(
        in headers: [String: String]
    ) -> String? {
        for name in localbIdentitySelectionHeaders().sorted() {
            if let value = headers[name],
               !value.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty {
                return name
            }
        }
        return nil
    }

    /// Reviewed dispatch-header allowlist for LOCALB-authorized requests
    /// (local inference handlers): the downstream request is rebuilt ONLY
    /// from the verified signed object, so the header map contains at most
    /// the signed content semantics. Nothing from the pre-authorization
    /// header map survives.
    nonisolated static func localbDispatchHeaders(
        contentType: String,
        contentEncoding: String
    ) -> [String: String] {
        var headers: [String: String] = [:]
        if !contentType.isEmpty {
            headers["content-type"] = contentType
        }
        headers["content-encoding"] = contentEncoding
        return headers
    }

    nonisolated static func decodeLowerHex(_ value: String) -> [UInt8]? {
        let chars = Array(value.utf8)
        guard !chars.isEmpty, chars.count.isMultiple(of: 2) else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                return c - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"):
                return c - UInt8(ascii: "a") + 10
            default:
                return nil
            }
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        for index in stride(from: 0, to: chars.count, by: 2) {
            guard let high = nibble(chars[index]),
                  let low = nibble(chars[index + 1])
            else {
                return nil
            }
            bytes.append((high << 4) | low)
        }
        return bytes
    }

    nonisolated static func encodeLowerHex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Verifies a protected request and returns the dispatch request built
    /// ONLY from the verified `authorized.request`: routePath for routing,
    /// bodyRaw for the body, signed content-type for content semantics.
    /// After this returns, the pre-authorization HTTPRequest is never routed.
    func verifyLOCALBProtectedRequest(
        _ request: HTTPRequest,
        tablePermission: LOCALBPermission,
        context: ConnectionContext
    ) throws -> HTTPRequest {
        // B1 transport trust boundary: only the accepting listener's own TLS
        // configuration state qualifies. Client-supplied SPKI values are
        // never read.
        guard context.transportSecurity.eligibleForLOCALBPairingBinding else {
            throw HTTPServerError.localbTransportNotTrusted
        }

        guard let authorization = localbRequestAuthorization else {
            throw HTTPServerError.localbAuthorizationUnavailable
        }

        guard let clientKeyID = request.headers["x-simigo-localb-client-key-id"],
              let challengeHex = request.headers["x-simigo-localb-challenge"],
              let proofBase64 = request.headers["x-simigo-localb-proof-v2"],
              let challenge = Self.decodeLowerHex(challengeHex),
              challenge.count == 32,
              let proof = Data(base64Encoded: proofBase64),
              proof.count == 64
        else {
            throw HTTPServerError.localbRequestRejected(
                reason: "LOCALB_CLIENT_PROOF_MISSING"
            )
        }

        // Unsigned identity-selection header boundary: identity on a
        // protected route may only come from the signed JSON body. A
        // request carrying one of these headers is rejected outright —
        // never silently stripped, because stripping would let it run
        // under a different (default) identity while appearing to
        // succeed.
        if let offendingHeader = Self.localbIdentityViolation(
            in: request.headers
        ) {
            throw HTTPServerError.localbRequestRejected(
                reason: "LOCALB_UNSIGNED_IDENTITY_HEADER_\(offendingHeader.uppercased())"
            )
        }

        // Build the signed representation from the SAME finalized parser
        // result that produced this request: exact method token, exact
        // origin-form target, authority from the single Host, raw body bytes.
        let signedRequest = try LOCALBHTTPRequestV1(
            method: request.method,
            authority: request.authority.lowercased(),
            requestTarget: request.requestTarget,
            contentType: request.headers["content-type"],
            contentEncoding: request.headers["content-encoding"] ?? "identity",
            bodyRaw: Array(request.body)
        )

        // Re-derive the route policy from the CANONICAL signed target and
        // require the same protected-table entry that governs this route —
        // the challenge was issued under exactly this mapping. Denied and
        // open policies both fail here: a denied route cannot be served
        // through the authorization path even with an otherwise valid
        // proof.
        guard case .protected(let canonicalPermission) = Self.localbRoutePolicy(
            forMethod: signedRequest.method,
            routePath: signedRequest.routePath
        ), canonicalPermission == tablePermission else {
            throw HTTPServerError.localbRequestRejected(
                reason: "LOCALB_INVALID_PROTECTED_REQUEST"
            )
        }

        let authorized: LOCALBAuthorizedRequest
        do {
            authorized = try authorization.coordinator.authorizeProtectedRequest(
                clientKeyID: clientKeyID,
                permission: canonicalPermission,
                request: signedRequest,
                challenge: challenge,
                proofSignatureRaw: Array(proof),
                checkpoint: try authorization.trustedCheckpoint()
            )
        } catch let status as LOCALBStatus {
            throw HTTPServerError.localbRequestRejected(reason: status.rawValue)
        }

        // Dispatch consumes ONLY the verified request object: method,
        // route path, query, authority and body come from
        // `authorized.request`, and headers are rebuilt through the
        // reviewed allowlist — the pre-authorization header map never
        // reaches the switch below.
        return HTTPRequest(
            method: authorized.request.method,
            path: authorized.request.routePath,
            requestTarget: authorized.request.requestTarget,
            authority: authorized.request.authority,
            headers: Self.localbDispatchHeaders(
                contentType: authorized.request.contentType,
                contentEncoding: authorized.request.contentEncoding
            ),
            body: Data(authorized.request.bodyRaw)
        )
    }

    /// LOCALB B3 challenge issuance. Requires a trusted LOCALB TLS
    /// connection — the same transport boundary as protected requests. The
    /// permission is derived server-side from the intended canonical method
    /// and route path; the issued challenge is single-use and bound to
    /// (clientKeyID, permission).
    // MARK: - Identity Helpers

    func resolveClientRequestId(
        from json: [String: Any],
        headers: [String: String]
    ) -> String? {

        if let value =
            normalizeIdentifier(
                json["request_id"] as? String
            ) {
            return value
        }

        return normalizeIdentifier(
            headers["x-request-id"]
        )
    }

    func normalizedHeaderValue(
        _ value: String?
    ) -> String? {
        normalizeIdentifier(value)
    }

    func normalizeIdentifier(
        _ value: String?
    ) -> String? {

        guard let value else {
            return nil
        }

        let trimmed =
            value.trimmingCharacters(
                in: .whitespacesAndNewlines
            )

        guard !trimmed.isEmpty else {
            return nil
        }

        if trimmed.count <= 128 {
            return trimmed
        }

        let prefix =
            String(trimmed.prefix(64))

        // Same bytes as the `Crypto` digest this used to format byte by byte,
        // without an import the core package cannot supply off Apple.
        let digest = NativeSHA256.hexDigest(Data(trimmed.utf8)).prefix(16)

        return "\(prefix)_\(digest)"
    }

    func resolveExplicitAgentId(
        from json: [String: Any],
        headers: [String: String]
    ) -> String? {

        if let value =
            normalizeIdentifier(
                json["agent_id"] as? String
            ) {
            return value
        }

        if let value =
            normalizeIdentifier(
                headers["x-simigo-agent"]
            ) {
            return value
        }

        if let value =
            normalizeIdentifier(
                headers["x-agent-id"]
            ) {
            return value
        }

        if let value =
            normalizeIdentifier(
                json["agent"] as? String
            ) {
            return value
        }

        if let metadata =
            json["metadata"] as? [String: Any] {

            if let value =
                normalizeIdentifier(
                    metadata["agent_id"] as? String
                ) {
                return value
            }

            if let value =
                normalizeIdentifier(
                    metadata["agent"] as? String
                ) {
                return value
            }
        }

        return nil
    }

    /// The standalone Session this HTTP request uses when no explicit Session is given.
    ///
    /// Note:
    /// - This is execution/session identity, not KV identity.
    /// - It does not participate in cross-request KV reuse decisions.
    /// - Every call generates a new UUID.
    func makeRequestScopedSessionId(
        requestNamespace: String
    ) -> String {

        return "\(requestNamespace)-request:\(UUID().uuidString.lowercased())"
    }

    // MARK: - Execution Identity

    struct ResolvedExecutionIdentity: Sendable {
        let agentId: String?
        let sessionId: String
        let logicalBranchId: String
        let source: String
    }

    /// Identity Resolution for OpenAI Chat / Completions.
    ///
    /// Core principles:
    ///
    /// 1. Explicit session_id / conversation_id / headers:
    ///    Preserved as-is (only length normalization and topology parsing).
    ///
    /// 2. Codex thread_id:
    ///    Kept as the Codex thread session.
    ///
    /// 3. `user` is not used as a Session.
    ///
    /// 4. A Session is not generated from a `messages` prefix.
    ///
    /// 5. Without an explicit Session, each HTTP request gets its own Session.
    ///
    /// 6. KV reuse is decided by NativeMLX / KV Runtime, not here.
    func resolveExecutionIdentity(
        from json: [String: Any],
        headers: [String: String]
    ) -> ResolvedExecutionIdentity {

        let agentId =
            resolveExplicitAgentId(
                from: json,
                headers: headers
            )

        // 1. Explicit Session
        if let explicitSession =
            resolveExplicitSession(
                from: json,
                headers: headers
            ) {

            let topology =
                normalizedSessionTopology(
                    explicitSession
                )

            return ResolvedExecutionIdentity(
                agentId: agentId,
                sessionId: topology.sessionId,
                logicalBranchId:
                    topology.branchId
                    ?? resolveExplicitBranch(
                        from: json,
                        headers: headers
                    )
                    ?? "main",
                source:
                    topology.branchId == nil
                    ? "explicit_session"
                    : "explicit_session_topology"
            )
        }

        // 2. Codex Thread
        if let threadId =
            resolveThreadId(
                from: json,
                headers: headers
            ) {

            return ResolvedExecutionIdentity(
                agentId: agentId,
                sessionId:
                    "codex-thread:\(threadId)",
                logicalBranchId:
                    resolveExplicitBranch(
                        from: json,
                        headers: headers
                    )
                    ?? "main",
                source:
                    "codex.thread_id"
            )
        }

        // 3. No explicit Session.
        //
        // A Session must never be derived from `messages` here.
        //
        // Each HTTP request is independent.
        //
        // NativeMLX can still do the following:
        // - token prefix match
        // - tool fingerprint match
        // - physical KV reuse
        //
        // Sessions therefore need no manual merging.
        let requestSessionId =
            makeRequestScopedSessionId(
                requestNamespace: "openai"
            )

        return ResolvedExecutionIdentity(
            agentId: agentId,
            sessionId: requestSessionId,
            logicalBranchId:
                resolveExplicitBranch(
                    from: json,
                    headers: headers
                )
                ?? "main",
            source:
                "generated_request_session"
        )
    }

    /// Logs the OpenAI Execution Identity in one place.
    ///
    /// This log line is important:
    ///
    /// [SimiGo Protocol] [EXECUTION]
    /// endpoint=chat.completions
    /// request=req-xxx
    /// clientRequest=...
    /// agent=...
    /// session=...
    /// branch=...
    ///
    /// It verifies:
    /// - Whether two different requests get distinct Sessions.
    /// - Whether any unexpected Session canonicalization occurs.
    func printExecutionIdentity(
        endpoint: String,
        context: ConnectionContext,
        stream: Bool? = nil
    ) {
        // No separate arrive line: `[LC] … to=RUNNING` and `[ADMIT] grant`
        // cover each request; a third arrive line would duplicate the same fact.
        // `RuntimeLifecycleCoordinator.state(of:)` answers whether arrival happened
        // (for example in cancellation-chain tests), so tests must not grep logs.
        // r=/s=/agent/branch/stream stay on the protocol line.

        print(
            "[SimiGo Protocol] " +
            "[EXECUTION] " +
            "endpoint=\(endpoint) " +
            "request=\(context.requestId) " +
            "clientRequest=\(context.clientRequestId ?? "-") " +
            "agent=\(context.agentId ?? "default") " +
            "session=\(context.sessionId ?? "-") " +
            "branch=\(context.logicalBranchId ?? "main")"
        )
    }

    // MARK: - Parameter Extraction

    /// Validate the protocol-level tool choice against the declarations that
    /// reached the runtime. Required/named choices without a matching function
    /// are rejected before any model work starts.
    func isToolChoiceSelectionValid(
        _ selection: ToolChoiceSelection,
        tools: [JSONValue]?
    ) -> Bool {
        switch selection.mode {
        case .auto:
            return true
        case .none:
            // Declared schemas are legal; the runtime enforces the prohibition.
            return true
        case .required, .function:
            let functionNames = (tools ?? []).compactMap { value -> String? in
                guard case .object(let tool) = value,
                      case .string(let type)? = tool["type"],
                      type == "function",
                      case .object(let function)? = tool["function"],
                      case .string(let name)? = function["name"],
                      !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                return name
            }
            guard !functionNames.isEmpty else { return false }
            if selection.mode == .required { return true }
            guard let requiredName = selection.functionName else { return false }
            return functionNames.contains(requiredName)
        }
    }


    /// IDs visible to Agents through /v1/models. Duplicate extra IDs are
    /// suppressed so a Cloud API default host cannot publish its model twice.
    var availableModelIDs: [String] {
        var seen: Set<String> = [modelId]
        return [modelId] + additionalModelEntriesProvider().compactMap { entry in
            guard let identifier = entry["id"] as? String,
                  !identifier.isEmpty,
                  seen.insert(identifier).inserted else { return nil }
            return identifier
        }
    }

    /// Missing model preserves the existing default (the primary/local model).
    ///
    /// A model id is a route, not a label: it is accepted only when this host can
    /// serve that exact name — a configured wire, a name on disk (the hardware
    /// serves one engine, so a name on disk IS a local switch), or the id serving
    /// now. A name none of those cover is not answered under some other model's
    /// name; `resolveRequestedModel` probes configured providers first, and a name
    /// nobody lists is refused.
    ///
    /// The id is taken as the route. A `cloud:` prefix left in an old config is
    /// stripped (`ModelRouteID.normalize`) so a rename never rejects a round;
    /// routing itself tests for `/`, not for a prefix.
    func requestedModelID(from json: [String: Any]) -> String? {
        guard json.keys.contains("model") else { return modelId }
        guard let raw = json["model"] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = ModelRouteID.normalize(trimmed)
        // Resolve `local` at entry to the serving model: downstream attribution,
        // summary, and branch checks see real ids; the alias never reaches the ledger.
        // `loaded` is the arbitration's view and can be nil in a runtime that was
        // started directly (tests, LOCALB); `modelId` is this server's own model and
        // is the honest fallback — falling back to the alias itself leaked `local`
        // into every downstream comparison (a `local` + `previous_es_state_id`
        // request was refused as a cloud-style mix, which is the opposite of what
        // the alias means).
        let requested = normalized == ModelRouteID.localAlias
            ? (ModelArbitration.current.loaded ?? modelId)
            : normalized
        guard !requested.isEmpty else { return nil }
        if availableModelIDs.contains(requested) {
            // No per-resolution trace: this function is read several times per
            // request, and the resolved id is already on the response and in the
            // ledger. Only a name nobody serves is worth a line.
            return requested
        }
        if servableModelID(requested) { return requested }
        RuntimeTraceLogger.shared.trace("[PROTOCOL] unknown_model name=\(trimmed)")
        return nil
    }

    /// The id a client may store and send back on its next turn. The listener's
    /// own `modelId` is an internal pseudo-route ("simigo-information-space"),
    /// not a model: echoing it teaches a client a name that no request can be
    /// routed to, and the next round is refused. Answer with what actually
    /// serves, or the `local` alias the host resolves at load.
    func reportedModelID(_ requested: String? = nil) -> String {
        guard let requested, requested != modelId else {
            return ModelArbitration.current.loaded ?? ModelRouteID.localAlias
        }
        return requested
    }

    /// One criterion for both readers of `model`: the request may name a wire
    /// this host configured, a name on disk (the hardware serves one engine, so a
    /// name on disk IS a local switch), the id serving now, or the `local` alias.
    private func servableModelID(_ id: String) -> Bool {
        if id == ModelRouteID.localAlias || availableModelIDs.contains(id) {
            return true
        }
        let arbitration = ModelArbitration.current
        return ModelHubCatalog.plan(for: id) != nil
            || arbitration.loaded == id
            || arbitration.loading == id
    }

    /// Cloud means "this host does not load it". `ModelRouteID.isCloud` can only
    /// test for the `/` of an `org/name`, so a model chosen from an arbitrary
    /// directory — a bare name this host has weights for — would read as cloud and
    /// lose the local engine's knobs. The catalogue answers that one question.
    func isCloudModel(_ id: String?) -> Bool {
        guard let raw = id else { return false }
        let normalized = ModelRouteID.normalize(raw)
        return ModelHubCatalog.plan(for: normalized) == nil
            && ModelRouteID.isCloud(normalized)
    }

    /// A request may name a model this host has never seen: a provider's list can
    /// change after startup, or the name may belong to a profile whose probe ran
    /// before that provider was configured. Before parsing, ask every configured
    /// provider whether it lists the id; only a provider's own list turns an
    /// unknown name into a route. A name nobody lists is refused — never served
    /// under the local model's name.
    func resolveRequestedModel(_ json: [String: Any]) async -> String? {
        guard json.keys.contains("model") else { return nil }
        guard let raw = json["model"] as? String else {
            return "model must be a string"
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "model must be a non-empty string"
        }
        let normalized = ModelRouteID.normalize(trimmed)
        if servableModelID(normalized) { return nil }
        if let probe = unknownModelProbe, await probe(normalized) {
            return nil
        }
        return "Unknown model \"\(trimmed)\": not a local model, and no "
            + "configured cloud provider lists it"
    }

    /// These fields rely on a local runtime's branch/KV authority. A request
    /// routed to a Cloud API model must not accidentally exercise that local
    /// authority under a different model identity.
    func usesLocalSnapshotFeatures(
        _ json: [String: Any],
        requestedModelID: String
    ) -> Bool {
        // Only a CLOUD route is the hazard named above. `isCloud` alone cannot
        // answer it (a bare name is "cloud" by shape), so the serving model is
        // exempted first — that is what kept a test harness whose `modelId` is a
        // bare name working — and a local `org/name` is local by the same
        // criterion the router uses.
        guard requestedModelID != modelId,
              isCloudModel(requestedModelID)
        else { return false }
        let fields = [
            "fork_from_branch", "previous_es_state_id",
            "continuation_settle",
            "settlement_consumption", "recompute_policy",
            "consumer_es_state_id", "idempotency_key",
        ]
        return fields.contains { json.keys.contains($0) }
    }

    func extractConfig(
        from json: [String: Any]
    ) -> ModelConfig {

        // UI model settings are the fallback: fields the request leaves unset take
        // UI values, while explicit fields override them. Sampling parameters on the
        // model page apply to protocol requests rather than ModelConfig defaults.
        var config = baseConfigProvider()
        config.requestedModelID = requestedModelID(from: json) ?? modelId

        // Only an explicit client value counts: `requestedMaxTokens` is non-nil only
        // when set; cloud forwarding then sends `max_tokens`, else provider default.
        config.requestedMaxTokens = nil
        if let maxTokens =
            json["max_completion_tokens"] as? Int
            ?? json["max_output_tokens"] as? Int
            ?? json["max_tokens"] as? Int {

            config.maxTokens =
                maxTokens
            config.requestedMaxTokens = maxTokens
        }

        if let value =
            (json["temperature"] as? NSNumber)?
            .floatValue {

            config.temperature =
                value
        }

        if let value =
            (json["top_p"] as? NSNumber)?
            .floatValue {

            config.topP =
                value
        }

        if let value =
            json["top_k"] as? Int {

            config.topK =
                value
        }

        if let value =
            (json["min_p"] as? NSNumber)?
            .floatValue {

            config.minP =
                value
        }

        if let value =
            (json["repeat_penalty"] as? NSNumber)?
            .floatValue {

            config.repeatPenalty =
                value
        }

        if let value =
            (json["presence_penalty"] as? NSNumber)?
            .floatValue {

            config.presencePenalty =
                value
        }

        if let disableThinking =
            json["disable_thinking"] as? Bool {

            config.disableThinking =
                disableThinking

        } else if let enableThinking =
                    json["enable_thinking"] as? Bool {

            config.disableThinking =
                !enableThinking
        }
        if json.keys.contains("reasoning")
            || json.keys.contains("reasoning_effort")
            || json.keys.contains("thinking") {
            config.disableThinking = true
        }

        // Request-level KV config: a `kvFingerprint` change invalidates the old cache.
        if let kvObj = json["kvCache"] as? [String: Any] {
            var settings = KVCacheSettings()
            if let strategy = kvObj["strategy"] as? String {
                settings.strategy = strategy
            }
            if let maxTokens = kvObj["maxTokens"] as? Int {
                settings.maxTokens = maxTokens
            }
            if let preserved = kvObj["preservedPrefixTokens"] as? Int {
                settings.preservedPrefixTokens = preserved
            }
            config.kvCache = settings
        }

        return config
    }

    // MARK: - Response Helpers

    func sendJSON(
        _ object: [String: Any],
        status: Int,
        on connection: any WireConnection,
        context: ConnectionContext,
        extraHeaders: [String: String] = [:]
    ) {

        guard
            let data =
                try? JSONSerialization.data(
                    withJSONObject:
                        object
                )
        else {
            return
        }

        var headers =
            corsHeaders()

        for (name, value) in extraHeaders {
            headers[name] = value
        }

        headers["Content-Type"] =
            "application/json; charset=utf-8"

        headers["Content-Length"] =
            "\(data.count)"

        headers["X-Request-Id"] =
            context.requestId

        if let clientRequestId =
            context.clientRequestId {

            headers["X-Client-Request-Id"] =
                clientRequestId
        }

        _ = sendResponse(
            status: status,
            headers: headers,
            body: data,
            on: connection,
            context: context,
            close: true
        )
    }

    @discardableResult
    func sendResponse(
        status: Int,
        headers: [String: String],
        body: Data,
        on connection: any WireConnection,
        context: ConnectionContext,
        close: Bool
    ) -> Bool {

        guard !context.closed else {
            return false
        }

        // LOCALB B1: every response declares its transport protection level.
        // The value comes exclusively from the server-side listener state
        // captured at accept(); plaintext responses are explicitly marked
        // "unprotected-by-LOCALB".
        var headers = headers
        headers["X-SimiGo-Protection"] =
            context.transportSecurity.protectionHeader

        let head = Self.serializeHead(
            status: status, reason: reasonPhrase(status),
            headers: headers, close: close)

        var packet =
            Data(head.utf8)

        packet.append(body)

        return enqueueSend(
            packet,
            context: context,
            close: close
        )
    }

    func sendRaw(
        _ data: Data,
        context: ConnectionContext,
        close: Bool
    ) {
        _ = enqueueSend(
            data,
            context: context,
            close: close
        )
    }

    @discardableResult
    private func enqueueSend(
        _ data: Data,
        context: ConnectionContext,
        close: Bool
    ) -> Bool {

        guard context.canSend() else {
            return false
        }

        context.touchOutboundActivity()

        context.sendQueue.async {
            [weak self, weak context] in

            guard
                let self,
                let context,
                context.canSend()
            else {
                return
            }

            context.connection.send(
                data,
                isComplete: close,
                completion: {
                    [weak self, weak context] error in

                        guard
                            let self,
                            let context
                        else {
                            return
                        }

                        if error != nil {

                            self.terminateForClientGone(
                                context
                            )

                        } else if close {

                            self.finish(context)

                            context.connection.cancel()
                        }
                    }
            )
        }

        return true
    }

    /// Builds an OpenAI-style error body: non-streaming keepalive mode always returns
    /// status 200, so errors must be carried in a body with the same shape.
    func errorBody(
        message: String,
        status: Int,
        errorKind: String? = nil,
        reasonCode: String? = nil
    ) -> [String: Any] {

        let errorType: String

        switch status {
        case 400, 404, 417:
            errorType =
                "invalid_request_error"

        case 413:
            errorType =
                "request_too_large"

        case 501:
            errorType =
                "not_implemented"

        case 503:
            errorType =
                "server_error"

        default:
            errorType =
                "server_error"
        }

        var error: [String: Any] = [
            "message": message,
            "type": errorType,
            "param": NSNull(),
            "code": NSNull()
        ]
        // Structured continuation contract v0.1: present ONLY when a kind is
        // supplied, so every legacy error body stays byte-for-byte unchanged.
        if let errorKind {
            error["error_kind"] = errorKind
            error["reason_code"] = reasonCode as Any
        }
        return ["error": error]
    }

    /// Transport class only: never an address, never a credential. Enough to
    /// tell a loopback client apart from a TLS peer without putting anybody's
    /// IP into the trace.
    private static func peerClass(_ context: ConnectionContext) -> String {
        let transport = context.transportSecurity
        let kind = transport.isTLS
            ? "tls"
            : (transport.isExplicitPlaintextCompatibility ? "plaintext-compat" : "plain")
        return context.clientIdentityID == nil ? kind : kind + "+client"
    }

    func sendError(
        _ message: String,
        status: Int,
        on connection: any WireConnection,
        context: ConnectionContext,
        errorKind: String? = nil,
        reasonCode: String? = nil
    ) {
        // A rejected request is otherwise invisible server-side; one log line
        // makes each rejection diagnosable without relying on the client's
        // error string.
        if status >= 400 {
            RuntimeTraceLogger.shared.trace(
                "[REJECT] status=\(status) r=\(RuntimeTraceLogger.short(context.requestId))"
                    + " route=\(context.requestLine ?? "-")"
                    + " peer=\(Self.peerClass(context))"
                    + " reason=\(message)")
        }
        sendJSON(
            errorBody(
                message: message,
                status: status,
                errorKind: errorKind,
                reasonCode: reasonCode
            ),
            status: status,
            on: connection,
            context: context
        )
    }

    // MARK: - Request budget gate

    /// `X-Simigo-Deadline-Ms`: a positive value overrides this request's
    /// budget. Absent, malformed or ≤ 0 falls back to the local setting — a
    /// header can tighten the budget but never switch governance off.
    ///
    /// Note this only has an effect on routes that carry the client's header
    /// map through. LOCALB-authorized routes rebuild headers from the signed
    /// request (`localbDispatchHeaders`), so an unsigned header never arrives
    /// there and the local setting governs — which is exactly why the product
    /// path must not depend on this header.
    nonisolated static func requestBudgetDeadlineMS(
        headers: [String: String]
    ) -> Int? {
        guard
            let raw = headers["x-simigo-deadline-ms"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            let value = Int(raw),
            value > 0
        else {
            return nil
        }
        return value
    }

    /// Takes the budget verdict as an OBSERVATION. There is no gate.
    ///
    /// No budget gate: it imposes no useful constraint on this path.
    /// answer "will this prefill fit the wall-clock budget" and write a 503
    /// `prefill_budget_exceeded` when it estimated it would not. Two things
    /// retired it: the estimate cannot see a proven memory-pool credit (so a
    /// rejection would kill a warm turn), and under
    /// a client that retries on timeout a rejection is just a slower timeout.
    /// What remains is the `[BUDGET]` reading in the trace — an estimate next
    /// to the next turn's real ttft, for whoever wants the number. Nothing
    /// can fail here, so it returns nothing.
    func observeRequestBudget(
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        agentId: String?,
        sessionId: String,
        logicalBranchId: String,
        headers: [String: String],
        context: ConnectionContext
    ) async {
        guard config.requestedModelID == nil || config.requestedModelID == modelId else {
            noteBudgetGateInactive(reason: "cloud_provider_manages_budget", context: context)
            return
        }
        guard let requestBudget else {
            noteBudgetGateInactive(reason: "handler_unavailable", context: context)
            return
        }
        _ = await requestBudget(
            context.requestId,
            agentId,
            sessionId,
            logicalBranchId,
            messages,
            tools,
            config,
            Self.requestBudgetDeadlineMS(headers: headers)
        )
    }

    /// A wire that never runs the (observation-only) budget estimate records
    /// that instead of leaving a gap in the trace.
    func noteBudgetGateInactive(reason: String, context: ConnectionContext) {
        RuntimeTraceLogger.shared.trace(
            "[BUDGET] r=\(RuntimeTraceLogger.short(context.requestId)) gate=inactive reason=\(reason)")
    }

    func reasonPhrase(
        _ status: Int
    ) -> String {

        switch status {
        case 200:
            return "OK"

        case 204:
            return "No Content"

        case 400:
            return "Bad Request"

        case 404:
            return "Not Found"

        case 413:
            return "Request Entity Too Large"

        case 417:
            return "Expectation Failed"

        case 500:
            return "Internal Server Error"

        case 501:
            return "Not Implemented"

        case 503:
            return "Service Unavailable"

        default:
            return "Error"
        }
    }

    // MARK: - JSON

    func decodeJSONObject(
        _ body: Data
    ) throws -> [String: Any] {

        guard
            !body.isEmpty,

            let json =
                try? JSONSerialization.jsonObject(
                    with: body
                ) as? [String: Any]
        else {
            throw HTTPServerError.badRequest(
                "Malformed JSON body"
            )
        }

        return json
    }

    // MARK: - HTTP Parsing

    /// Pure request-head parser — the single interpretation point between the
    /// raw request bytes and everything downstream (verification, routing,
    /// dispatch). LOCALB B3 parser-gate guarantees:
    ///
    /// - The request-line method token is preserved exactly: it must already
    ///   be canonical uppercase ASCII (letters/digits/hyphen, 1–16 bytes). A
    ///   lowercase method is rejected, never silently uppercased.
    /// - The exact origin-form request target (query included) is preserved
    ///   verbatim; the route path is derived exactly once from that validated
    ///   target and must never be re-derived after authorization.
    /// - Duplicate header names (case-insensitive) are rejected outright —
    ///   never resolved by dictionary overwrite.
    /// - Body framing is Content-Length only (plain decimal digits); any
    ///   Transfer-Encoding header is rejected.
    /// - HTTP/1.1 requires exactly one non-empty Host; the authority comes
    ///   from that single accepted value.
    enum HTTPRequestHeadParser {

        struct Head {
            let method: String
            let requestTarget: String
            let path: String
            let authority: String
            let headers: [String: String]
            let contentLength: Int
        }

        static let maxTargetBytes = 8_192
        static let maxMethodBytes = 16

        // RFC 9112 token characters. Field names are case-insensitive, so
        // both cases are valid raw tokens; the parser normalizes to
        // lower-case after validation.
        private static let tokenNameCharacters = Set(
            "abcdefghijklmnopqrstuvwxyz"
                + "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                + "0123456789!#$%&'*+-.^_`|~"
        )

        static func parse(_ headerText: String) throws -> Head {
            let lines = headerText.components(separatedBy: "\r\n")

            guard let requestLine = lines.first else {
                throw HTTPServerError.badRequest("Missing request line")
            }

            guard requestLine.utf8.count <= HTTPServer.maxHeaderLineBytes else {
                throw HTTPServerError.payloadTooLarge
            }

            // Strict request-line parsing (RFC 9112): exactly three
            // SP-separated components. Empty subsequences are NOT omitted, so
            // leading, trailing, or doubled spaces yield a wrong part count
            // (or an empty method/version token) and are rejected — never
            // silently normalized.
            let requestParts = requestLine.split(
                separator: " ",
                omittingEmptySubsequences: false
            )

            guard requestParts.count == 3 else {
                throw HTTPServerError.badRequest("Malformed request line")
            }

            let method = String(requestParts[0])
            guard isCanonicalMethodToken(method) else {
                throw HTTPServerError.badRequest(
                    "Non-canonical HTTP method: \(method)"
                )
            }

            let target = String(requestParts[1])

            guard let version = validateVersion(String(requestParts[2])) else {
                throw HTTPServerError.badRequest("Unsupported HTTP version")
            }

            try validateTarget(target)

            // The route path is derived exactly once, here, from the same
            // validated target bytes that a request proof must sign.
            let path = String(
                target.split(
                    separator: "?",
                    maxSplits: 1,
                    omittingEmptySubsequences: false
                ).first ?? ""
            )

            guard !path.isEmpty else {
                throw HTTPServerError.badRequest("Empty request target")
            }

            var headers: [String: String] = [:]
            var seenNames = Set<String>()
            var headerCount = 0

            for line in lines.dropFirst() {
                if line.isEmpty { continue }
                headerCount += 1

                guard headerCount <= HTTPServer.maxHeaderCount else {
                    throw HTTPServerError.payloadTooLarge
                }

                guard line.utf8.count <= HTTPServer.maxHeaderLineBytes else {
                    throw HTTPServerError.payloadTooLarge
                }

                guard let colon = line.firstIndex(of: ":") else {
                    throw HTTPServerError.badRequest("Malformed header")
                }

                // RFC 9112: whitespace between a header field name and the
                // colon MUST be rejected. The RAW name is validated as a token
                // first (SP/HTAB are not token characters); only then is the
                // case normalized. Illegal whitespace is never trimmed into
                // acceptance.
                let rawName = String(line[..<colon])
                guard !rawName.isEmpty,
                      tokenNameCharacters.isSuperset(of: rawName)
                else {
                    throw HTTPServerError.badRequest("Malformed header name")
                }
                let name = rawName.lowercased()

                let value = String(line[line.index(after: colon)...])
                    .trimmingCharacters(in: .whitespaces)

                guard !value.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F })
                else {
                    throw HTTPServerError.badRequest(
                        "Header value contains control characters"
                    )
                }

                // Duplicate names (including case variants) are rejected
                // instead of letting dictionary assignment pick a winner.
                guard seenNames.insert(name).inserted else {
                    throw HTTPServerError.badRequest(
                        "Duplicate header: \(name)"
                    )
                }

                headers[name] = value
            }

            // Framing: Content-Length only. Any Transfer-Encoding header —
            // even an empty one — is ambiguous with chunked framing and is
            // rejected.
            if let transferEncoding = headers["transfer-encoding"] {
                throw HTTPServerError.unsupportedTransferEncoding(
                    transferEncoding.isEmpty ? "(empty)" : transferEncoding
                )
            }

            let contentLength: Int
            if let rawLength = headers["content-length"] {
                guard let parsed = parseStrictContentLength(rawLength) else {
                    throw HTTPServerError.badRequest("Invalid Content-Length")
                }
                contentLength = parsed
            } else {
                contentLength = 0
            }

            guard contentLength <= HTTPServer.maxBodyBytes else {
                throw HTTPServerError.payloadTooLarge
            }

            // Authority comes from the single accepted Host value.
            let host = headers["host"]
            if version == "HTTP/1.1" {
                guard let host, !host.isEmpty else {
                    throw HTTPServerError.badRequest(
                        "HTTP/1.1 requires a non-empty Host header"
                    )
                }
            }

            return Head(
                method: method,
                requestTarget: target,
                path: path,
                authority: host ?? "",
                headers: headers,
                contentLength: contentLength
            )
        }

        static func isCanonicalMethodToken(_ token: String) -> Bool {
            let bytes = token.utf8
            guard (1...maxMethodBytes).contains(bytes.count) else {
                return false
            }
            return bytes.allSatisfy { byte in
                (UInt8(ascii: "A") ... UInt8(ascii: "Z")).contains(byte)
                    || (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
                    || byte == UInt8(ascii: "-")
            }
        }

        private static func validateVersion(_ raw: String) -> String? {
            let upper = raw.uppercased()
            return (upper == "HTTP/1.1" || upper == "HTTP/1.0") ? upper : nil
        }

        private static func validateTarget(_ target: String) throws {
            guard target.hasPrefix("/") else {
                throw HTTPServerError.badRequest(
                    "Request target must be origin-form"
                )
            }

            guard !target.contains("#") else {
                throw HTTPServerError.badRequest(
                    "Request target must not contain a fragment"
                )
            }

            guard target.utf8.allSatisfy({ $0 > 0x20 && $0 != 0x7F }) else {
                throw HTTPServerError.badRequest(
                    "Request target contains whitespace or control characters"
                )
            }

            guard target.utf8.count <= maxTargetBytes else {
                throw HTTPServerError.payloadTooLarge
            }
        }

        private static func parseStrictContentLength(_ raw: String) -> Int? {
            guard !raw.isEmpty else { return nil }
            var value = 0
            for byte in raw.utf8 {
                guard (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
                else {
                    return nil
                }
                let digit = Int(byte - UInt8(ascii: "0"))
                if value > (Int.max - digit) / 10 { return nil }
                value = value * 10 + digit
            }
            return value
        }
    }

    private func readRequest(
        from connection: any WireConnection
    ) async throws -> HTTPRequest {
        let clock = ContinuousClock()
        let headerDeadline = clock.now.advanced(by: requestLimits.headerTimeout)
        var buffer = Data()
        let delimiter = Data("\r\n\r\n".utf8)

        while buffer.range(of: delimiter) == nil {
            guard
                let chunk = try await receiveBeforeDeadline(
                    from: connection,
                    min: 1,
                    max: Self.receiveChunkSize,
                    deadline: headerDeadline),
                !chunk.isEmpty
            else {
                throw HTTPServerError.clientDisconnected
            }

            buffer.append(chunk)
            if buffer.count > Self.maxHeaderBytes {
                throw HTTPServerError.payloadTooLarge
            }
        }

        guard let headerRange = buffer.range(of: delimiter) else {
            throw HTTPServerError.badRequest("Malformed headers")
        }
        guard headerRange.lowerBound <= Self.maxHeaderBytes else {
            throw HTTPServerError.payloadTooLarge
        }
        guard let headerText = String(
            data: buffer[..<headerRange.lowerBound], encoding: .utf8)
        else {
            throw HTTPServerError.badRequest("Headers are not valid UTF-8")
        }

        let head = try Self.HTTPRequestHeadParser.parse(headerText)

        if let expect = head.headers["expect"] {
            let normalizedExpect = expect
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if normalizedExpect.isEmpty {
                // No Expect header.
            } else if normalizedExpect == "100-continue" {
                connection.send(
                    Data("HTTP/1.1 100 Continue\r\n\r\n".utf8),
                    isComplete: false,
                    completion: { _ in })
            } else {
                throw HTTPServerError.expectationFailed
            }
        }

        let bodyStart = headerRange.upperBound
        var body = buffer.subdata(in: bodyStart..<buffer.count)
        let contentLength = head.contentLength

        if contentLength == 0, !body.isEmpty {
            throw HTTPServerError.badRequest(
                "Request body requires Content-Length")
        }
        if body.count > contentLength {
            body = body.prefix(contentLength)
        }

        // One absolute body deadline. Receiving small chunks never extends it.
        let bodyDeadline = clock.now.advanced(by: requestLimits.bodyTimeout)
        while body.count < contentLength {
            guard
                let chunk = try await receiveBeforeDeadline(
                    from: connection,
                    min: 1,
                    max: min(
                        Self.receiveChunkSize,
                        contentLength - body.count),
                    deadline: bodyDeadline),
                !chunk.isEmpty
            else {
                throw HTTPServerError.clientDisconnected
            }

            let remaining = contentLength - body.count
            if chunk.count > remaining {
                body.append(chunk.prefix(remaining))
                break
            }
            body.append(chunk)
        }

        guard body.count == contentLength else {
            throw HTTPServerError.clientDisconnected
        }

        return HTTPRequest(
            method: head.method,
            path: head.path,
            requestTarget: head.requestTarget,
            authority: head.authority,
            headers: head.headers,
            body: body)
    }

    private func receiveBeforeDeadline(
        from connection: any WireConnection,
        min: Int,
        max: Int,
        deadline: ContinuousClock.Instant
    ) async throws -> Data? {
        let clock = ContinuousClock()
        let remaining = clock.now.duration(to: deadline)
        guard remaining > .zero else {
            connection.cancel()
            throw HTTPServerError.requestReadTimedOut
        }

        return try await withThrowingTaskGroup(of: Data?.self) { group in
            group.addTask {
                try await connection.receiveAsync(min: min, max: max)
            }
            group.addTask {
                try await Task.sleep(for: remaining)
                throw HTTPServerError.requestReadTimedOut
            }

            do {
                guard let result = try await group.next() else {
                    throw CancellationError()
                }
                group.cancelAll()
                return result
            } catch {
                group.cancelAll()
                // receiveAsync's cancellation handler cancels the connection,
                // forcing the outstanding receive callback to resume.
                connection.cancel()
                throw error
            }
        }
    }
}

// MARK: - Thread-Safe Value

nonisolated final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        self._value = value
    }

    var value: T {
        lock.lock()
        defer {
            lock.unlock()
        }

        return _value
    }

    func set(_ value: T) {
        lock.lock()
        defer {
            lock.unlock()
        }

        _value = value
    }

    func mutate(
        _ transform: (inout T) -> Void
    ) {
        lock.lock()
        defer {
            lock.unlock()
        }

        transform(&_value)
    }

    @discardableResult
    func mutateReturning<R>(
        _ transform: (inout T) -> R
    ) -> R {

        lock.lock()
        defer {
            lock.unlock()
        }

        return transform(&_value)
    }
}

// MARK: - NSLock Helper

private extension NSLock {
    nonisolated func withLock<T>(
        _ body: () throws -> T
    ) rethrows -> T {

        lock()
        defer {
            unlock()
        }

        return try body()
    }
}

// MARK: - Wire Connection Async Receive

private extension WireConnection {
    func receiveAsync(
        min: Int = 1,
        max: Int = 32 * 1024
    ) async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                continuation in
                receive(
                    minimum: min,
                    maximum: max
                ) { data, _, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: data)
                    }
                }
            }
        } onCancel: {
            // Cancelling the Swift task alone does not cancel a pending receive.
            // Cancel the connection so the callback resumes.
            self.cancel()
        }
    }
}

extension HTTPServer {
    // MARK: - Direct SSE Transport

    func sendImmediateStreamingHeaders(
        status: Int,
        headers: [String: String],
        context: ConnectionContext
    ) -> Bool {
        guard !context.closed else {
            return false
        }

        context.touchOutboundActivity()

        let head = Self.serializeHead(
            status: status, reason: reasonPhrase(status),
            headers: headers, close: false)

        context.connection.send(
            Data(head.utf8),
            isComplete: false,
            completion: { [weak self, weak context] error in
                guard let self, let context, let error else { return }
                self.terminateForClientGone(context)
                _ = error
            }
        )

        return true
    }

    /// One place builds a response head: status line, headers, optional
    /// Connection: close, blank line.
    nonisolated static func serializeHead(
        status: Int, reason: String, headers: [String: String], close: Bool
    ) -> String {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        for (key, value) in headers {
            head += "\(key): \(value)\r\n"
        }
        if close {
            head += "Connection: close\r\n"
        }
        head += "\r\n"
        return head
    }

    @discardableResult
    nonisolated func sendImmediateSSEChunk(
        _ object: [String: Any],
        context: ConnectionContext
    ) -> Bool {
        guard
            !context.closed,
            let data =
                try? JSONSerialization.data(
                    withJSONObject: object
                )
        else {
            return false
        }

        context.touchOutboundActivity()

        var payload =
            Data("data: ".utf8)

        payload.append(data)
        payload.append(contentsOf: "\n\n".utf8)

        context.connection.send(
            payload,
            isComplete: false,
            completion: { [weak self, weak context] error in
                guard let self, let context else { return }
                if error != nil {
                    self.terminateForClientGone(context)
                }
            }
        )

        return true
    }

    func sendImmediateSSERaw(
        _ data: Data,
        context: ConnectionContext,
        close: Bool
    ) {
        guard !context.closed else {
            return
        }

        context.touchOutboundActivity()

        context.connection.send(
            data,
            isComplete: close,
            completion: { [weak self, weak context] error in
                guard let self, let context else { return }

                if error != nil {
                    self.terminateForClientGone(context)
                } else if close {
                    self.finish(context)
                    context.connection.cancel()
                }
            }
        )
    }
}
