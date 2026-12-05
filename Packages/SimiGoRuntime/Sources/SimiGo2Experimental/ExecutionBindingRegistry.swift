import Foundation

// FORK-3 structural implementation (SIMIGO17_FORK3_STRUCTURAL_CONTRACT,
// step 8 first cut): the Gate A/B contracts become real runtime types.
// Zero-MLX. The registry API takes NO artifact/store parameters — a
// fork is O(binding metadata) by construction (zero-checkpoint-copy is
// structural, not tested-in).
// Execution identity and runtime address stay opaque strings: callers must not parse
// or order them, and RepresentationRef embeds no execution identity.

/// Gate A — content/physical identity of one Representation
/// (immutable; deterministic; no Execution identity inside, R-I3).
public enum RepresentationKind: String, Sendable {
    case prefixSnapshot
    case checkpoint
    case residentKV
    case sharedCOW
}

public struct RepresentationRef: Equatable, Sendable {
    public let kind: RepresentationKind
    public let modelIdentity: String
    public let kvLayoutIdentity: String
    public let renderIdentity: String
    /// Chain hash over the address space's content stream.
    public let contentHash: UInt64
    /// Collision-resistant content commitment; contentHash is only the fast index.
    public let contentDigest: String
    /// The covered logical token-prefix boundary (NOT a session position).
    public let boundLength: Int
    public let backendIdentity: String

    public init(
        kind: RepresentationKind,
        modelIdentity: String,
        kvLayoutIdentity: String,
        renderIdentity: String,
        contentHash: UInt64,
        boundLength: Int,
        contentDigest: String,
        backendIdentity: String = "mlx"
    ) {
        precondition(boundLength > 0, "a Ref always covers a non-empty prefix")
        self.kind = kind
        self.modelIdentity = modelIdentity
        self.kvLayoutIdentity = kvLayoutIdentity
        self.renderIdentity = renderIdentity
        self.contentHash = contentHash
        self.contentDigest = contentDigest
        self.boundLength = boundLength
        self.backendIdentity = backendIdentity
    }

    /// Canonical key (R-I1 deterministic derivation): every identity
    /// field, joined with a delimiter that cannot appear inside the
    /// components' normalized forms.
    public var key: String {
        [kind.rawValue, modelIdentity, kvLayoutIdentity, renderIdentity,
         backendIdentity, String(contentHash), contentDigest, String(boundLength)]
            .joined(separator: "\u{1f}")
    }
}

public enum BindingState: String, Sendable {
    case active
    case superseded
    case detached
}

/// Gate B — the Execution↔Representation relation row (append-only;
/// Binding is a RELATION, never a RepresentationRef attribute — B-I1).
public struct ExecutionRepresentationBinding: Equatable, Sendable {
    public let executionID: String
    public let runtimeAddress: String
    public let ref: RepresentationRef
    /// == ref.boundLength by construction (Gate A R-I5).
    public let boundPositionAtBind: Int
    /// Per-Execution monotonic (B-R3); a relation version, nothing else.
    public let generation: Int
    public let state: BindingState
    public let boundAt: Date

    /// The same relation row in another state; the rest is history.
    func with(state: BindingState) -> ExecutionRepresentationBinding {
        ExecutionRepresentationBinding(
            executionID: executionID, runtimeAddress: runtimeAddress, ref: ref,
            boundPositionAtBind: boundPositionAtBind, generation: generation,
            state: state, boundAt: boundAt)
    }
}

/// Gate B registry — the first REAL holder of multi-Execution bindings
/// over one RepresentationRef (F-I5's N=2 instance lives here).
/// Canonical key: ExecutionID. No AgentExecutionKey reverse index.
public final class ExecutionBindingRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [ExecutionRepresentationBinding] = []
    /// Per-Execution last generation (B-R3: scoped, monotonic).
    private var lastGeneration: [String: Int] = [:]

    public init() {}

    public func allRows() -> [ExecutionRepresentationBinding] {
        lock.lock()
        defer { lock.unlock() }
        return rows
    }

    /// Current binding of one Execution (B-R2): at most one ACTIVE row,
    /// selected by highest generation. max-generation is the RESOLUTION
    /// rule; the ≤1 guarantee is maintained by bind/rebind below.
    public func currentBinding(executionID: String) -> ExecutionRepresentationBinding? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = activeIndex(executionID) else { return nil }
        return rows[index]
    }

    /// Create (or re-bind) an Execution's binding to a Representation.
    /// R-I5 by construction: boundPositionAtBind IS ref.boundLength.
    /// A pre-existing active row is superseded (B-I3/B-I4: append-only,
    /// rewind creates a new binding, never silently reuses the stale one).
    @discardableResult
    public func bind(
        executionID: String, runtimeAddress: String, ref: RepresentationRef
    ) -> ExecutionRepresentationBinding {
        lock.lock()
        defer { lock.unlock() }
        supersedeActiveLocked(executionID: executionID)
        let generation = (lastGeneration[executionID] ?? 0) + 1
        lastGeneration[executionID] = generation
        let binding = ExecutionRepresentationBinding(
            executionID: executionID, runtimeAddress: runtimeAddress, ref: ref,
            boundPositionAtBind: ref.boundLength, generation: generation,
            state: .active, boundAt: Date())
        rows.append(binding)
        return binding
    }

    /// Explicit detach operation (Gate C: detached is an OPERATION, never
    /// a resolution outcome). The row is retained, state = detached.
    @discardableResult
    public func detach(executionID: String) -> ExecutionRepresentationBinding? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = activeIndex(executionID) else { return nil }
        rows[index] = rows[index].with(state: .detached)
        return rows[index]
    }

    /// Caller holds `lock`. Index of the Execution's one active row.
    private func activeIndex(_ executionID: String) -> Int? {
        rows.lastIndex(where: { $0.executionID == executionID && $0.state == .active })
    }

    private func supersedeActiveLocked(executionID: String) {
        guard let index = activeIndex(executionID) else { return }
        rows[index] = rows[index].with(state: .superseded)
    }
}
