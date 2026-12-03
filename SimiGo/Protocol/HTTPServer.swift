import Foundation
import CryptoKit
import LOCALBCore
import SimiGoRuntimeContract
import Network
import Synchronization

/// SimiGo 本机 / 局域网共享 OpenAI-compatible HTTP Server
///
/// 设计边界：
/// - 负责 HTTP/TCP、OpenAI JSON、SSE、连接生命周期、Responses 状态链与请求取消。
/// - 不负责 generation queue / KV cache / prefix cache / tool execution。
/// - NativeMLX.generate(...) 是唯一推理入口。
/// - 同一 Session 的并发一致性由 NativeMLX.SessionGenerationGate 负责。
///
/// Session / KV 分层原则：
///
/// 1. HTTPServer 只负责确定“这个请求属于哪个逻辑 Session”。
/// 2. HTTPServer 不根据 messages 猜测 Session。
/// 3. HTTPServer 不为了 KV reuse 主动压缩不同请求的 SessionId。
/// 4. Physical KV 是否复用，由 NativeMLX / KV Runtime 根据真实 token prefix、
///    tool fingerprint、runtime lineage 等条件决定。
///
/// OpenAI Chat / Completions：
///
///     explicit session
///             ↓
///     preserve client identity
///             ↓
///     no explicit session
///             ↓
///     request-scoped session
///
/// 不再存在：
///
///     messages
///        ↓
///     deriveStableSessionId()
///        ↓
///     强行合并 Session
///
/// Responses：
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
/// StoredResponse 只保存协议层逻辑历史，不保存 Physical KV。
/// Physical KV 是否复用由 NativeMLX 自己依据真实 token prefix /
/// tool fingerprint / runtime lineage 决定。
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

        public static let production = RequestLimits()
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
    ) -> (live: [String], checkpoints: [String])

    /// W4/A pre-generation budget gate. Called AFTER the information turn is
    /// prepared (IS injection applied) and BEFORE any SSE head or model work.
    /// Returns the rendered-prompt verdict; the runtime owns the counting.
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

    nonisolated final class ConnectionContext: @unchecked Sendable {
        let connection: NWConnection
        let key: ObjectIdentifier
        let requestId: String
        let sendQueue: DispatchQueue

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
        /// rejection can name the route it refused. A [REJECT] line without a
        /// route sent the operator to the client's error string (external review
        /// 2026-12-02, note 17A7470E item b).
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

        /// 孤儿轮让位用：detach 时被取出的请求任务另行留存一份，供
        /// 「另一个生成已在等引擎」时在 token 边界停止本轮（ADR 补充）。
        /// 一次性取走，避免重复取消。
        private var _detachedRequestTask: Task<Void, Never>?

        /// 让位与结算认领互斥：一旦孤儿任务被取走准备取消，本轮就不能再
        /// claim 结算。两件事在同一把锁里判定，谁先到谁定局；否则
        /// 「生成刚返回、让位恰好同时发生」会既取消又结算。
        private var _detachedTaskTaken = false

        /// Slice 8: this request's continuation admission result. Set by the
        /// pre-generation gate, read by the post-generation settlement of the
        /// SAME request — never looked up again from mutable ES state.
        private var _continuationBinding: ContinuationRequestBinding?

        /// 生成期对端关闭监听（2026-10-15 孤儿推理收口）。
        /// NWConnection 对客户端优雅关闭（FIN）不产生 state 变化，只在
        /// receive 侧以 EOF 浮出；此前检测全靠出站 send 错误（流式）或
        /// 心跳，非流式路径在整段生成期间零出站字节——客户端关掉后推理
        /// 会空转到自然结束。生成期挂一条 1 字节 receive：EOF/错误即
        /// terminate → cancelGeneration；由 accept() 注入回调。
        private var _peerCloseWatcherArmed = false
        var onPeerClosed: (@Sendable () -> Void)?

        /// 出站真实数据（headers / chunk / 事件）最后一次发送的时刻。
        /// SSE 心跳据此判断当前是否处于静默窗口。
        private let outboundActivity = Locked(Date())

        init(
            connection: NWConnection,
            transportSecurity: TransportSecurity = .plainHTTP
        ) {
            self.connection = connection
            self.key = ObjectIdentifier(connection)
            self.transportSecurity = transportSecurity
            // 短字节串 ID（8 hex）：仅作取消映射字典键 / X-Request-Id / trace
            // 展示，本机单用户量级下碰撞可忽略，紧凑 trace 不再拖全量 UUID。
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
            // started=原语义（closed 时 false，调用方据此放弃）；
            // armWatcher 独立——重复 start（容错路径）只挂一条监听。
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

            // receive 注册不能在 stateLock 内做（回调可能立即入队重入）。
            if outcome.armWatcher {
                armPeerCloseWatch()
            }

            return outcome.started
        }

        /// 路线 04：排队等准入期间也要感知对端断连。此阶段生成尚未开始
        /// （`_generationStarted=false`），断连必须取消请求并从队列摘除，
        /// 而不是走 detach 让无人消费的轮次占住引擎窗口。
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

        /// 挂起 1 字节 receive 直到本连接生成结束。任何非空入站数据
        /// （客户端提前管道化）不视为断连，续听；EOF / 错误才触发回调。
        /// 自身 cancel（正常收尾）产生的 ECANCELED 由 active 判定拦下。
        private func armPeerCloseWatch() {
            connection.receive(
                minimumIncompleteLength: 1,
                maximumLength: 1
            ) { [weak self] data, _, isComplete, error in

                guard let self else {
                    return
                }

                let clientGone =
                    error != nil
                    || (isComplete && (data?.isEmpty ?? true))

                let active: Bool = stateLock.withLock {
                    // 监听存活即可判定。排队期（尚未开始生成）同样需要
                    // 在 EOF 时取消请求并退出队列；收尾路径会清掉该标志。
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

        /// 统一终止入口：defer 中无法 await，以独立 Task 汇入协调器（幂等）。
        /// 失败路径必须给出 P0-1 分类 reason；未显式分类时按连接状态回落。
        func finishLifecycle(success: Bool, failureReason: String? = nil) {
            // A-2 grant lifetime is this request, not a table size. Every
            // endpoint funnels its completion, failure and cancellation here,
            // so the KV bind authority registered on admission is dropped at
            // the only moment nothing can bind it any more.
            if let child = continuationBinding?.childESStateID {
                ISKVBindAuthority.shared.release(esStateID: child)
            }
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

        /// P0-1 失败分类：runtime shutdown > 客户端断连（detached 单列） >
        /// 关闭但未 detach > 引擎内部取消。
        func cancellationFailureReason() -> String {
            stateLock.withLock {
                if _cancelledByRuntime { return "cancelled_by_runtime" }
                if _detachedByClient { return "detached_by_client" }
                if _closed { return "cancelled_by_client" }
                return "cancelled_internally"
            }
        }

        /// 是否还有一件可以在断连后继续跑完的生成。读取即判断；真正的
        /// 落地由 `closeAndTakeRequestTask(detach:…)` 在同一把锁内完成。
        var canDetachGeneration: Bool {
            stateLock.withLock {
                _generationStarted && !_cancellationSignalled
                    && !_settlementClaimed && !_closed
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
        /// settle trace, which cost a full session on 2026-12-01 to localise.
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

        /// 另一个请求是否已在生成窗口内（含排队等引擎）。孤儿轮让位判据
        /// 只读它：有别的生成在等引擎，孤儿的答案已无人消费。
        var generationStarted: Bool {
            stateLock.withLock {
                _generationStarted && !_closed
            }
        }

        /// 一次性取走 detach 时留存的请求任务；取走后再次调用返回 nil。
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

        /// Runtime shutdown / 配置重载时标记：取消责任在 Runtime 而非客户端。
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

        /// ADR 2026-10-30：客户端断连时本轮生成可以继续跑完（detached）。
        /// `detach` 只在「生成已开始、未被任何取消征用、连接尚未关闭、且
        /// 调用方拿到孤儿名额」时成立。名额在同一把锁内判定，避免两个断连
        /// 同时读到「还有空位」而各留下一个孤儿。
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

    private static func endpointPort(for value: Int) -> NWEndpoint.Port? {
        guard (1...65535).contains(value), let rawValue = UInt16(exactly: value) else {
            return nil
        }
        return NWEndpoint.Port(rawValue: rawValue)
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

    /// 回答请求的「后端」。监听器与连接属于 server 本身，后端可以整体替换：
    /// 换模型只换这一份值，不 cancel listener、不动 connection 表，在飞的
    /// 云端流不因为本地模型装载被切断。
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
        /// Backend-declared digest-compaction default (owner 2026-11-28, L31).
        /// `nil` = the backend cannot answer; the explicit
        /// `SIMIGO_DIGEST_COMPACTION_KEEP` env value always wins.
        var digestCompactionDefaultKeep: Int?
        /// W4/A pre-generation budget gate. Absent (nil) means this backend
        /// cannot evaluate a prefill estimate; the turn runs ungoverned.
        var requestBudget: RequestBudgetHandler?
        /// Route 04 bounded request admission.
        var requestAdmission: RequestAdmissionScheduler
        var kvRepresentationAvailable: CapabilityStatus

        /// Availability is read off the wiring, not declared separately: a nil
        /// handler IS the absence of that authority on this backend.
        var authorityStatus: RuntimeAuthorityStatus {
            RuntimeAuthorityStatus(
                continuationAdmission: continuationAdmission == nil ? .unsupported : .supported,
                continuationSettlement: continuationSettlement == nil
                    ? .unsupported : .supported,
                kvRepresentation: kvRepresentationAvailable,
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
    var authorityStatus: RuntimeAuthorityStatus { backendBox.get().authorityStatus }

    /// 整体替换后端。监听器与已接受的连接不受影响：在途请求在自己的连接里
    /// 继续跑完，新请求从这一行之后落到新后端。
    func install(_ backend: Backend) {
        backendBox.set(backend)
    }

    var backendSnapshot: Backend { backendBox.get() }

    private let queue = DispatchQueue(
        label: "com.simigo.httpserver.connections",
        qos: .userInitiated
    )

    private var listener: NWListener?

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
    private var localbPlaintextCompatibilityPort: NWEndpoint.Port?
    private var plaintextCompatListener: NWListener?
    /// Original typed LOCALBStatus behind a fail-closed transport decision
    /// (identity corrupt / index corrupt / mismatch / …), recorded by the
    /// transport policy so start() propagates the ORIGINAL failure instead
    /// of flattening every cause into transportIdentityMissing. A recorded
    /// failure takes PRIORITY over any previously-configured identity: a
    /// re-applied policy decision on a reused server instance must never be
    /// bypassed by a stale cached identity. If a separate loopback compatibility
    /// port was explicitly configured, only the LAN listener is withheld while
    /// that local endpoint remains available.
    private var localbTransportDecisionFailure: LOCALBStatus?

    /// Called by LOCALBTransportPolicy.apply for .failClosed decisions.
    /// Recording a failure ALSO clears any previously-configured identity —
    /// the latest decision owns the server state.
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
    public func configureLOCALBRequestAuthorization(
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
        kvRepresentationAvailable: CapabilityStatus = .unverified,
        informationTurnProducer: InformationTurnProducerProvider? = nil,
        requestBudget: RequestBudgetHandler? = nil,
        requestAdmission: RequestAdmissionScheduler? = nil,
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
                kvRepresentationAvailable: kvRepresentationAvailable))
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

    private func startPlaintextCompatibilityListener(
        on port: NWEndpoint.Port
    ) throws {
        guard plaintextCompatListener == nil else { return }

        let compatTCP = NWProtocolTCP.Options()
        compatTCP.noDelay = true
        let compatParameters = NWParameters(tls: nil, tcp: compatTCP)
        compatParameters.allowLocalEndpointReuse = true
        compatParameters.requiredInterfaceType = .loopback

        // Do not use try?: synchronous construction failures propagate; async
        // Network.framework bind failures are also explicitly logged below.
        let compatListener = try NWListener(
            using: compatParameters,
            on: port
        )
        compatListener.newConnectionHandler = {
            [weak self] connection in
            self?.accept(
                connection,
                transportSecurity: .plaintextCompatibility()
            )
        }
        compatListener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                print(
                    "✅ [HTTPServer] loopback compatibility listener ready " +
                    "127.0.0.1:\(port.rawValue)"
                )
            case .failed(let error):
                print(
                    "❌ [HTTPServer] loopback compatibility listener failed " +
                    "127.0.0.1:\(port.rawValue): \(error.localizedDescription)"
                )
            case .cancelled:
                print(
                    "🛑 [HTTPServer] loopback compatibility listener stopped " +
                    "127.0.0.1:\(port.rawValue)"
                )
            default:
                break
            }
        }
        plaintextCompatListener = compatListener
        compatListener.start(queue: queue)
    }

    /// Wait for the actual Network.framework listener state. Constructing an
    /// NWListener is not evidence that its port was bound: address-in-use and
    /// interface failures are delivered asynchronously.
    @MainActor
    private func waitUntilReady(
        _ candidate: NWListener,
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
            let requiredLocalListener: NWListener?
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

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true

        let isLoopback = InferenceNodeDefaults.isLoopbackBindHost(bindHost)

        if case .secure = localbSecurityMode,
           let compatPort = localbPlaintextCompatibilityPort {
            // This local endpoint is required for on-device inference in LAN mode.
            // Let synchronous construction/bind errors fail Runtime startup.
            try startPlaintextCompatibilityListener(on: compatPort)
        }

        var bonjourServiceType = "_http._tcp"
        let parameters: NWParameters
        let acceptSecurity: ConnectionContext.TransportSecurity
        switch localbSecurityMode {
        case .secure:
            // LAN TLS remains fail-closed. When its identity is missing or
            // invalid, preserve only the explicitly configured loopback API;
            // never substitute plaintext on the LAN-facing port.
            //
            // What changed and why (owner decision D7C3D1AA, #295 single-port
            // doctrine): a LAN bind without a usable TLS identity now refuses
            // to start instead of silently degrading to loopback-only, because
            // the shipped configuration never sets a compatibility port — the
            // degraded mode was the norm, not the exception. The fallback
            // branches below keep the explicit `plaintextCompatibilityPort`
            // opt-in for callers that configure one themselves.
            if let failure = localbTransportDecisionFailure {
                if plaintextCompatListener != nil {
                    print(
                        "⚠️ [HTTPServer] LAN TLS unavailable (\(failure)); " +
                        "loopback API/MCP remains on 127.0.0.1:\(localbPlaintextCompatibilityPort?.rawValue ?? 0)"
                    )
                    return
                }
                throw failure
            }
            guard let identity = localbTransportIdentity else {
                if plaintextCompatListener != nil {
                    print(
                        "⚠️ [HTTPServer] LAN TLS identity missing; " +
                        "loopback API/MCP remains on 127.0.0.1:\(localbPlaintextCompatibilityPort?.rawValue ?? 0)"
                    )
                    return
                }
                throw LOCALBStatus.transportIdentityMissing
            }
            guard let secIdentity = sec_identity_create(identity.secIdentity) else {
                if plaintextCompatListener != nil {
                    print(
                        "⚠️ [HTTPServer] LAN TLS identity unusable; " +
                        "loopback API/MCP remains on 127.0.0.1:\(localbPlaintextCompatibilityPort?.rawValue ?? 0)"
                    )
                    return
                }
                throw LOCALBStatus.transportIdentityMismatch
            }
            let tlsOptions = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(
                tlsOptions.securityProtocolOptions,
                secIdentity
            )
            parameters = NWParameters(tls: tlsOptions, tcp: tcpOptions)
            bonjourServiceType = "_simigo._tcp"
            acceptSecurity = .tls(spkiSHA256Hex: identity.spkiSHA256Hex)
        case .legacyPlaintextCompat:
            // Listener-boundary invariant: legacy plaintext is loopback-only.
            guard isLoopback else {
                throw LOCALBStatus.plaintextNotAllowedOnLAN
            }
            parameters = NWParameters(tls: nil, tcp: tcpOptions)
            acceptSecurity = .plainHTTP
        }

        parameters.allowLocalEndpointReuse = true
        if isLoopback {
            parameters.requiredInterfaceType = .loopback
        }

        let newListener: NWListener
        do {
            newListener = try NWListener(
                using: parameters,
                on: endpointPort
            )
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

        if !isLoopback && bonjourEnabled {
            newListener.service = NWListener.Service(
                name: "SimiGo",
                type: bonjourServiceType,
                domain: nil,
                txtRecord: nil
            )
        }

        newListener.newConnectionHandler = {
            [weak self] connection in
            self?.accept(connection, transportSecurity: acceptSecurity)
        }

        newListener.stateUpdateHandler = {
            [weak self] state in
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
        listener?.cancel()
        listener = nil
        plaintextCompatListener?.cancel()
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

    // MARK: - Connection Lifecycle

    private func accept(
        _ connection: NWConnection,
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
            // An accepted NWConnection is still in setup until it is started.
            // Starting then immediately cancelling makes the over-cap refusal
            // observable to a TLS peer; cancelling an unstarted accepted
            // connection can leave the remote handshake waiting indefinitely.
            connection.start(queue: queue)
            connection.cancel()
            return
        }

        connection.stateUpdateHandler = {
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

        // 生成期对端关闭监听回调（EOF 路径与 state 失败路径共用 terminate）。
        // r= 展示 6 位短 ID，与 [LC] 行可直连（2026-09-19 展示惯例）。
        // 回调自 receive completion（@Sendable、连接队列）进入：
        // terminate 是 MainActor 隔离，经 Task 跳演员执行，此时无锁持有。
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

        // V1.6.1（事件 B 修复，2026-09-19）：每连接独立串行队列——
        // 原实现全部连接共享一条串行队列，单个连接回调卡死（os_state
        // dispatch_sync 等主事件，事件 B 3/3 复现）即冻结全部连接 I/O
        // 与监听回调 → 服务全局无响应。隔离后卡死仅影响该连接自身，
        // 其余连接与监听不受牵连。
        connection.start(queue: DispatchQueue(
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
                // The receive deadline cancels the underlying NWConnection;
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

    // terminate 为模块默认 MainActor 隔离（勿显式标注：隐性隔离下既有
    // 连接队列调用点无警告，显式化会翻成硬警告）。本方法由连接队列
    // 回调进入时须跳主演员执行（见 onPeerClosed 注释）。
    //
    // ADR 2026-10-30: detach is client-disconnect-only. A running local prefill
    // is hardware work; a remote watchdog is not its semantic end. If the detached
    // generation reaches its completed-turn boundary without cancellation/yield,
    // it may claim and persist the answer, but the closed connection remains
    // fail-closed for outbound events. Manual cancel, Runtime shutdown and a
    // contended orphan yield do not acquire this settlement claim.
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
            // 登记在途孤儿：detach 后连接已移出 `connections`，重试请求
            // 无法再通过它找到孤儿——而让位必须发生在预填循环内部
            // （见 yieldDetachedOrphansForContention）。
            connectionLock.withLock {
                detachedOrphans[context.key] = context
            }

            // 名额随任务结束归还；任务在取出前已结束（或不存在）时立即归还。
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

    /// 客户端已经消失（断连 / 发送失败 / 心跳失败）：本轮 detach 继续跑完。
    /// 手动取消与 Runtime 停止不经过这里，仍走 `terminate(cancelGeneration:)`。
    func terminateForClientGone(_ context: ConnectionContext) {
        terminate(
            context,
            cancelGeneration: true,
            detach: true
        )
    }

    /// 断连后允许继续跑完的生成上限（ADR 2026-10-30）。本机是单模型串行
    /// 生成，孤儿不是并发，而是「前台已走、后台仍在付冷 prefill」。上限 1
    /// 保证断连风暴不会把全局 generation gate 排成一串无人消费的 prefill；
    /// 超过上限的断连按旧语义取消。
    ///
    /// 路线 04 裁定：请求并发等级不改变这个上限。等级放宽的是「在途请求
    /// 数」，而孤儿占的是唯一的引擎执行窗口；把上限跟着等级放大只会让
    /// 无人消费的 prefill 排在真实请求前面。
    private static let maxDetachedRequests = 1

    private let detachedLock = NSLock()
    private var detachedInFlight = 0
    /// detach 记账的结构化视图（2026-11-06）：判定读这里，不解析 `[DETACH]` 文本。
    struct DetachedSnapshot: Sendable, Equatable {
        /// 当前在册、仍持有可能被让位的引擎窗口的孤儿数。
        let active: Int
        /// 累计登记次数（本轮被接受继续跑完的断连）。
        let registered: Int
        /// 累计因超过名额而被拒绝继续的断连（按旧语义取消）。
        let refused: Int
        /// 累计因竞争主动让出引擎的次数。
        let yielded: Int
        /// 最近登记继续跑的孤儿请求（短 id，最多 8 个）——保留
        /// “哪个请求 detach 了”这一身份信息，替代原先从 `[DETACH] r=` 反读。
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

    /// 在途断连孤儿（`detachedByClient` 且仍持有引擎）。让位要抢在预填
    /// 提交之前发生：vendor 的前缀证明 `interruptedPrefixBoundary()` 只在
    /// 「本轮尚未提交」时成立，预填结束、提交之后再取消一律
    /// `ledgerDisagrees`（rows ≠ ledger 0）→ 已付的 prefill 全丢，下一轮
    /// 只能 rebuild。旧仓 2026-10-30 的真机对照正好两种都在：预填中被取消
    /// 那次 `memPoolCapture tokens=24408` 成立并让重试 `memPoolHit`；预填
    /// 完成后再取消那次 `memPoolCaptureRefused rows 26439 ≠ ledger 0`。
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
        connectionLock.withLock {
            detachedOrphans.removeValue(forKey: key)
        }
    }

    /// 孤儿轮让位（ADR 2026-10-30 补充裁定；2026-11-24 同题例外）：断连后
    /// 本轮默认跑完；若此刻已有「异题」请求进入生成窗口（等待或正在用引擎），
    /// 孤儿的答案已无人消费，在下一个 token 边界停止它：走标准取消接线，
    /// 引擎按 #134/#136 的判据决定可证明前缀的保留，协议层仍然 fail-closed
    /// （不结算、不提交）。同题重试（同 promptDigest）不让位——它正是孤儿
    /// 答案的消费者：孤儿跑完结算后，重试在准入前由 reusableAnswer 亚秒
    /// serve（零模型调用）。杀掉孤儿反而逼重试重付冷 prefill，在「超时即
    /// 重发」的客户端下形成无轮可完成的 livelock（qoder build23 实测 5 次
    /// 重试全 committed=0）。没人在等、或只有同题重试在等时语义不变——照常跑完。
    nonisolated func stopDetachedOrphanIfContended(_ context: ConnectionContext) {
        guard context.detachedByClient else { return }
        guard orphanShouldYield(context) else { return }
        stopDetachedOrphan(context)
    }

    /// 有新请求开始排队等引擎：在途孤儿若为异题立刻让位。
    ///
    /// 与 `stopDetachedOrphanIfContended` 的区别只在触发时机——那一支要等
    /// 孤儿自己吐出第一个 chunk，而此刻预填早已结束并提交，取消只会把
    /// 已付的 prefill 变成 `memPoolCaptureRefused`。这里在重试进入准入
    /// 队列时就取消，取消点落在预填循环的 chunk 边界（`forEachChunk` 的
    /// 唯一取消点），前缀可证明，重试才可能靠内存池只补算剩余部分。
    /// `incomingDigest` 是尚未入队的新竞争者（yield 在 acquire 之前调用）；
    /// 同题重试不让位（见 orphanShouldYield）。
    nonisolated func yieldDetachedOrphansForContention(incomingDigest: String?) {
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

    /// 孤儿是否该让位竞争。只有异题、或 digest 无法判定（缺失/过期）才让位
    /// （fail-safe 回旧语义）；竞争者全是同题（同 promptDigest）则不让位。
    /// detach 后本连接已移出 `connections`，故这里看到的活生成就是「别人」；
    /// 排队等准入的请求尚未 `markGenerationStarted()`，须由准入队列等待名单
    /// 补上。`incomingDigest` 是准入排队那一刻显式传入、尚未入队的新竞争者。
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
        // 无竞争者 → 跑完：这是孤儿窗口的原语义，不得因 digest 缺失反转成
        // 「无条件让位」。suspend/resume 窗口探针跳过 remember
        // （model_not_loaded），孤儿 digest 为 nil；此刻若无条件让位，会杀掉
        // 无人竞争的孤儿（qoder build28 00:55:55 实证：被杀时重试还在 IS
        // prepare，尚未入队）。有竞争者时 nil 仍 fail-safe 让位（旧语义）。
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
        // 本请求即将占用引擎窗口：在途孤儿在预填阶段就让位，别让它把
        // 已付的 prefill 跑完再被杀掉（那一段前缀已不可证明，见
        // yieldDetachedOrphansForContention）。
        yieldDetachedOrphansForContention(
            incomingDigest: RequestBudgetController.shared.promptDigest(
                requestID: context.requestId))
        let started = Date()
        let result = await requestAdmission.acquire(requestId: context.requestId)
        let waitedMs = Int(Date().timeIntervalSince(started) * 1000)
        let snapshot = requestAdmission.debugSnapshot()

        switch result {
        case .admitted(let ticket):
            // agent/branch 随准入行一起落（2026-11-06）：原 `[PROTOCOL] arrive`
            // 就是为这两项存在，合并后每请求仍是一行可追溯身份。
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
        // 只留“谁释放了”。level/active/waiting 与 release 自身的含义重复，
        // 真值在 `state/runtime.json` 的 admission 字段里。释放与 LC 的
        // RELEASED 同刻成对出现，默认档降为 verbose；grant/reject/cancel 照留。
        RuntimeTraceLogger.shared.traceVerbose(
            "[ADMIT] release r=\(RuntimeTraceLogger.short(ticket.requestId)) endpoint=\(endpoint)")
    }

    // MARK: - SSE Heartbeat

    /// 长上下文静默窗口保活（2026-09-12）。
    ///
    /// 流式响应从 headers/首事件到第一个 token 之间没有出站字节
    /// （16k token 冷预填充可达 50s+），客户端流闲置看门狗会判死连接重连；
    /// 孤儿推理又因静默期没有 send 失败而无法被感知，占住全局 generation
    /// gate，重试请求全部排队——表现为「重新连接 N/10、后台推理进行中」。
    ///
    /// 心跳在静默窗口注入 SSE 注释行（": ..."，规范要求解析器忽略），
    /// 同时让死连接在下一个心跳浮出 send 错误 → terminate → 取消生成、
    /// 释放 gate。有真实数据出站时不注入。仅流式 handler 使用，
    /// handler 返回时必须 cancel 返回的 Task。
    func startSSEHeartbeat(
        for context: ConnectionContext,
        interval: TimeInterval = 5,
        makeEvent: (@Sendable () -> Data?)? = nil
    ) -> Task<Void, Never> {

        let quietThreshold = interval * 0.9

        return Task { [weak self, weak context] in
            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds: UInt64(interval * 1_000_000_000)
                )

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

                    // 心跳不 touchOutboundActivity：它不是数据，
                    // 下一个 interval 的静默判定不应被自己抹平。
                    // makeEvent 提供协议内真实事件时优先发事件——
                    // 前端看门狗按「事件静默」计数，注释行满足不了它
                    // （2026-09-13 dense/MoE 长预填双双 ~605-671s 被断实测）。
                    if let makeEvent, let event = makeEvent() {
                        context.connection.send(
                            content: event,
                            isComplete: false,
                            completion: .contentProcessed {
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
                            content: Data(": keepalive\n\n".utf8),
                            isComplete: false,
                            completion: .contentProcessed {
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
        /// Explicitly refused under the LOCALB regime, with a machine-
        /// readable reason. Distinct from `open` at every enforcement
        /// point: challenge issuance, request authorization, and dispatch.
        case denied(reason: String)
    }

    /// Owner ruling 2026-11-05 (S2): the plaintext loopback compatibility
    /// surface serves protected routes WITHOUT the proof ceremony only for
    /// this explicit allowlist. P-BRANCH-CONTROL is deliberately absent —
    /// branch operations always run the full challenge → proof → consume
    /// ceremony, on loopback too. The compatibility surface is never a
    /// shortcut, and permissions added later do not silently join it.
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
             // 产品自己的钩子写 IS：笔记与轮次都是 SRS 写入，与 MCP 同一条权限。
             ("POST", "/v1/simigo/notes"),
             ("POST", "/v1/simigo/chats/rounds"),
             ("POST", "/mcp"), ("GET", "/mcp"):
            return .protected(permission: .srsWrite)
        case ("POST", "/v1/chat/completions"),
             ("POST", "/chat/completions"),
             ("POST", "/v1/completions"),
             ("POST", "/completions"),
             // 选哪个本地模型跑 = 推理的一部分，但它会拆掉别人的执行状态，
             // 所以不走 open：明文回环按 P-INFERENCE 放行，TLS 侧照常要证明。
             ("POST", "/v1/simigo/models/load"),
             ("POST", "/v1/responses"):
            return .protected(permission: .inference)
        case ("POST", "/v1/branches/fork"),
             ("POST", "/v1/branches/delete"),
             ("POST", "/v1/branches/list"):
            // Owner ruling 2026-11-05 (S2): branch operations carry their own
            // least-privilege permission. This supersedes the B3 2026-10-16
            // outright denial — with a dedicated permission the routes are
            // protected: never open, never part of P-INFERENCE, and
            // unauthorized clients are refused at challenge issuance and at
            // dispatch by the same registry validation as every other
            // protected route.
            return .protected(permission: .branchControl)
        default:
            if method == "GET", routePath.hasPrefix("/v1/models/") {
                return .protected(permission: .informationRead)
            }
            // MCP 客户端的 OAuth 发现探测（RFC 9728 / RFC 8414）。这些路径本来
            // 就不存在，该答 404；答 403 LOCALB_ROUTE_UNKNOWN 会被客户端读成
            // 「鉴权失败」，据此进授权/重试循环。实测 2026-12-02 20:38:54 一轮
            // 连打 7 条（/.well-known/oauth-protected-resource、/mcp/.well-known/
            // openid-configuration …）。放行到路由开关，由它如实答 404。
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
    nonisolated static func localbIdentitySelectionViolation(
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
        if let offendingHeader = Self.localbIdentitySelectionViolation(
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

        let digest =
            SHA256.hash(
                data: Data(trimmed.utf8)
            )
            .map {
                String(
                    format: "%02x",
                    $0
                )
            }
            .joined()
            .prefix(16)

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

    /// 本次 HTTP 请求在没有明确 Session 时使用的独立 Session。
    ///
    /// 注意：
    /// - 这是 execution/session identity，不是 KV identity。
    /// - 不参与跨请求 KV reuse 判断。
    /// - 每次调用都会生成新的 UUID。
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

    /// OpenAI Chat / Completions 的 Identity Resolution。
    ///
    /// 核心原则：
    ///
    /// 1. 显式 session_id / conversation_id / headers：
    ///    原样保留（只做长度规范化和 topology 解析）。
    ///
    /// 2. Codex thread_id：
    ///    保留为 Codex thread session。
    ///
    /// 3. 不再使用 user 作为 Session。
    ///
    /// 4. 不再根据 messages 前缀生成 Session。
    ///
    /// 5. 没有明确 Session 时，每个 HTTP request 使用独立 Session。
    ///
    /// 6. KV reuse 不在这里做，由 NativeMLX / KV Runtime 决定。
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
        // 这里绝对不能再从 messages 推导。
        //
        // 每个 HTTP request 独立。
        //
        // NativeMLX 后续仍可以：
        // - token prefix match
        // - tool fingerprint match
        // - physical KV reuse
        //
        // 因此不需要人为合并 Session。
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

    /// 统一打印 OpenAI Execution Identity。
    ///
    /// 这条日志非常重要：
    ///
    /// [SimiGo Protocol] [EXECUTION]
    /// endpoint=chat.completions
    /// request=req-xxx
    /// clientRequest=...
    /// agent=...
    /// session=...
    /// branch=...
    ///
    /// 用于验证：
    /// - 两个不同 request 是否真的拿到不同 Session。
    /// - 是否存在意外 Session canonicalization。
    func printExecutionIdentity(
        endpoint: String,
        context: ConnectionContext,
        stream: Bool? = nil
    ) {
        // 到达锚点不再单独落一行（2026-11-06）：`[LC] … to=RUNNING` 与
        // `[ADMIT] grant` 已经逐请求覆盖，独立 arrive 行是同一事实的第三份
        // 抄写；到达与否的**判定**改由 `RuntimeLifecycleCoordinator.state(of:)`
        // 回答（例如取消链测试），不再要求测试 grep 日志。
        // 机器判定需要的信息（r=/s=/agent/branch/stream）保留在协议行上。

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
    /// A malformed or unknown explicit model is rejected instead of silently
    /// executing against whichever backend happens to be primary.
    ///
    /// 带废弃 `cloud:` 前缀的旧 id 在这里剥掉再查目录（owner 2026-12-02：云端
    /// 直接用大模型名），并留痕——老配置不因一次改名就整轮打回。判路由不再看
    /// 前缀，看 id 里有没有 `/`（见 `ModelRouteID`）。
    func requestedModelID(from json: [String: Any]) -> String? {
        guard json.keys.contains("model") else { return modelId }
        guard let raw = json["model"] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = ModelRouteID.normalize(trimmed)
        // 代称 `local` 在入口就解析成此刻在服务的模型：下游的归属/摘要/分支
        // 判据看到的都是真实 id，代称不会漏进账本。
        let requested = normalized == ModelRouteID.localAlias
            ? (ModelArbitration.current.loaded ?? normalized)
            : normalized
        guard !requested.isEmpty, availableModelIDs.contains(requested) else { return nil }
        if requested != trimmed {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] model_alias from=\(trimmed) to=\(requested)")
        }
        return requested
    }

    /// These fields rely on a local runtime's branch/KV authority. A request
    /// routed to a Cloud API model must not accidentally exercise that local
    /// authority under a different model identity.
    func requestUsesLocalSnapshotFeatures(
        _ json: [String: Any],
        requestedModelID: String
    ) -> Bool {
        guard requestedModelID != modelId else { return false }
        let fields = [
            "fork_from_branch", "previous_es_state_id",
            "accept_invalidated_dependency", "continuation_settle",
            "settlement_consumption", "recompute_policy",
            "consumer_es_state_id", "idempotency_key",
        ]
        return fields.contains { json.keys.contains($0) }
    }

    func extractConfig(
        from json: [String: Any]
    ) -> ModelConfig {

        // UI 模型设置为兜底（2026-09-13）：请求未显式指定的字段落 UI 值，
        // 显式字段仍覆盖 UI——模型页采样参数此前只落 ModelConfig 硬编码
        // 默认（1.0/0.9/20），对协议请求完全不生效。
        var config = baseConfigProvider()
        config.requestedModelID = requestedModelID(from: json) ?? modelId

        // 客户端真写了才算数：`requestedMaxTokens` 只在显式给定时非 nil，云端
        // 转发据此决定带不带 `max_tokens`（不给就走供应商自己的默认）。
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

        // P0-5 验收入口：请求级 KV 配置（kvFingerprint 变更 → 旧缓存失效）。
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
        on connection: NWConnection,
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
        on connection: NWConnection,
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
                content: data,
                isComplete: close,
                completion:
                    .contentProcessed {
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

    /// OpenAI 风格错误体构造（2026-10-16 从 sendError 提取，行为不变）：
    /// 非流式 keepalive 模式头已恒 200，错误需以同构体承载。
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
            error["reason_code"] = reasonCode as Any ?? NSNull()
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
        on connection: NWConnection,
        context: ConnectionContext,
        errorKind: String? = nil,
        reasonCode: String? = nil
    ) {
        // A rejected request used to leave no trace at all: measured
        // 2026-12-02, ZCode's 400 was invisible in the log and the only way to
        // find it was the client's own error string. One line, so the next
        // rejection is diagnosable from the server side.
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

    // MARK: - W4/A request budget gate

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
    /// The gate is gone (owner 2026-12-01: 预算门没有意义，拆掉). It used to
    /// answer "will this prefill fit the wall-clock budget" and write a 503
    /// `prefill_budget_exceeded` when it estimated it would not. Two things
    /// retired it: the estimate cannot see a proven prefix-pool credit or a
    /// restored checkpoint (so a rejection would kill a warm turn), and under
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

        // RFC 9112 §5.1 token characters. Field names are case-
        // insensitive, so BOTH cases are valid raw tokens; the parser
        // normalizes to lower-case after validation.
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

            // Strict request-line parsing (RFC 9112 §3): exactly three
            // SP-separated components. Empty subsequences are NOT omitted,
            // so leading, trailing, or doubled spaces yield a wrong part
            // count (or an empty method/version token) and are rejected —
            // never silently normalized.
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

                // RFC 9112 §5.1: whitespace between a header field name
                // and the colon MUST be rejected. The RAW name is validated
                // as a token first (SP/HTAB are not token characters);
                // only then is the case normalized. Illegal whitespace is
                // never trimmed into acceptance.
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
        from connection: NWConnection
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
                    content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8),
                    completion: .contentProcessed { _ in })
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
        from connection: NWConnection,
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
                // receiveAsync's cancellation handler cancels NWConnection,
                // forcing the outstanding Network.framework callback to resume.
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

// MARK: - NWConnection Async Receive

private extension NWConnection {
    func receiveAsync(
        min: Int = 1,
        max: Int = 32 * 1024
    ) async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                continuation in
                receive(
                    minimumIncompleteLength: min,
                    maximumLength: max
                ) { data, _, _, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: data)
                    }
                }
            }
        } onCancel: {
            // Cancelling the Swift task alone does not cancel Network.framework's
            // pending receive. Cancel the connection so the callback resumes.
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
            content: Data(head.utf8),
            isComplete: false,
            completion: .contentProcessed { [weak self, weak context] error in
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
            content: payload,
            isComplete: false,
            completion: .contentProcessed { [weak self, weak context] error in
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
            content: data,
            isComplete: close,
            completion: .contentProcessed { [weak self, weak context] error in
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
