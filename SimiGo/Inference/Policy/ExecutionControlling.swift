import Foundation

/// Execution Controlling protocol surface: a thin wrapper with no new semantics —
/// all five actions map onto existing run paths; no second execution semantics.
///
/// Action-to-call mapping: single source of truth; entries must not diverge.
/// ```text
/// execute    → NativeMLX.generate (new execution)
/// continue   → NativeMLX.generate (same lineage; the reuse decision lives
///              inside generate; this surface does not distinguish lineage)
/// fork       → NativeMLX.forkSessionBranch (in-process live fork).
/// ```

/// Execution identity is a direct mapping of the existing AgentExecutionKey triple.
/// No new identity semantics: the standalone ExecutionID (random id8) exists only
/// for trace observation and is a separate concern from addressing identity here.
public struct ExecutionID: Equatable, Sendable {
    public var agentId: String?
    public var sessionId: String
    public var logicalBranchId: String

    public init(agentId: String? = nil, sessionId: String, logicalBranchId: String = "main") {
        self.agentId = agentId
        self.sessionId = sessionId
        self.logicalBranchId = logicalBranchId
    }
}

/// Execution request mirrors generate's parameters; the streaming callback may be empty.
public struct ExecutionRequest: Sendable {
    public var requestId: String
    public var identity: ExecutionID
    public var messages: [JSONValue]
    public var tools: [JSONValue]?
    public var config: ModelConfig
    public var onChunk: @Sendable (String) -> Void
    public var onToolCall: @Sendable (ParsedToolCall) -> Void

    public init(
        requestId: String,
        identity: ExecutionID,
        messages: [JSONValue],
        tools: [JSONValue]? = nil,
        config: ModelConfig,
        onChunk: @escaping @Sendable (String) -> Void = { _ in },
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void = { _ in }
    ) {
        self.requestId = requestId
        self.identity = identity
        self.messages = messages
        self.tools = tools
        self.config = config
        self.onChunk = onChunk
        self.onToolCall = onToolCall
    }
}

public protocol ExecutionControlling: Sendable {
    /// New execution: direct mapping of NativeMLX.generate.
    func execute(_ request: ExecutionRequest) async throws -> GenerationResult
    /// Same-lineage continuation: same mapping as execute; the reuse decision stays
    /// inside the lower layer, and this surface adds no lineage distinction.
    func `continue`(_ request: ExecutionRequest) async throws -> GenerationResult
    /// Fork: maps forkSessionBranch (in-process live fork; one parent
    /// → one child, never a merge).
    func fork(
        _ id: ExecutionID, sourceBranch: String, targetBranch: String
    ) async throws -> SessionCacheMetadata
}

extension NativeMLX: ExecutionControlling {
    public func execute(_ request: ExecutionRequest) async throws -> GenerationResult {
        try await generate(
            requestId: request.requestId,
            agentId: request.identity.agentId,
            sessionId: request.identity.sessionId,
            logicalBranchId: request.identity.logicalBranchId,
            messages: request.messages,
            tools: request.tools,
            config: request.config,
            onChunk: request.onChunk,
            onToolCall: request.onToolCall)
    }

    public func `continue`(_ request: ExecutionRequest) async throws -> GenerationResult {
        // Same mapping as execute: reuse/extend dispatch is lower-layer execution
        // semantics; this surface only provides a single entry point.
        try await execute(request)
    }

    public func fork(
        _ id: ExecutionID, sourceBranch: String, targetBranch: String
    ) async throws -> SessionCacheMetadata {
        try await forkSessionBranch(
            agentId: id.agentId,
            sessionId: id.sessionId,
            sourceBranch: sourceBranch,
            targetBranch: targetBranch)
    }
}
