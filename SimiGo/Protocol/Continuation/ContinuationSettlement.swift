import Foundation
import SimiGoRuntimeContract

// MARK: - Continuation response contract v0.1
//
// Machine-readable terminals for the ES/IS continuation edge, per the owner's
// ruling: the two refusal classes must never masquerade as each other.
//
// * admission authority not wired            -> 503 ADMISSION_AUTHORITY_UNAVAILABLE
// * explicit admission refusal                 -> 422 INPUT_ADMISSION_REFUSED
//   with stable reason_code {invalid_anchor, is_refusal}
// * unknown admission-stage error              -> 500 ADMISSION_ENGINE_ERROR
//   (never falls back to 422)
// * settlement authority not wired, or asked
//   without a continuation anchor              -> fail closed BEFORE generation
//   (503 SETTLEMENT_AUTHORITY_UNAVAILABLE / 400 SETTLEMENT_WITHOUT_ANCHOR)
// * post-generation native contract rejection  -> 422 NATIVE_RESULT_CONTRACT_REJECTED
// * settlement infrastructure / unclassified   -> 500 SETTLEMENT_ENGINE_ERROR
// * success                                    -> 200 + continuation_settlement
//   payload {settlement_id, identity_binding_published}
//
// The kind travels in structured JSON fields (`error.error_kind` /
// `error.reason_code`). Clients must never infer a refusal cause from prose.

/// One structured continuation error: status + stable kind + optional stable
/// reason code. `message` is audit-safe prose kept for humans only.
struct ContinuationTerminal: Equatable {
    let status: Int
    let message: String
    let errorKind: String
    let reasonCode: String?
}

extension ContinuationTerminal {
    static let settleWithoutAnchor = ContinuationTerminal(
        status: 400,
        message: "continuation_settle requires previous_es_state_id",
        errorKind: "SETTLEMENT_WITHOUT_ANCHOR",
        reasonCode: nil
    )

    static let admissionAuthorityUnavailable = ContinuationTerminal(
        status: 503,
        message: "Continuation refused before generation: admission authority unavailable",
        errorKind: "ADMISSION_AUTHORITY_UNAVAILABLE",
        reasonCode: nil
    )

    static let settlementAuthorityUnavailable = ContinuationTerminal(
        status: 503,
        message: "Continuation refused before generation: settlement authority unavailable",
        errorKind: "SETTLEMENT_AUTHORITY_UNAVAILABLE",
        reasonCode: nil
    )

    static let settlementUnsupportedOnStream = ContinuationTerminal(
        status: 501,
        message: "continuation_settle is not supported on the streaming Responses path",
        errorKind: "SETTLEMENT_UNSUPPORTED_ON_STREAM",
        reasonCode: nil
    )

    static let admissionEngineError = ContinuationTerminal(
        status: 500,
        message: "Continuation refused before generation: admission engine error",
        errorKind: "ADMISSION_ENGINE_ERROR",
        reasonCode: nil
    )

    static let settlementEngineError = ContinuationTerminal(
        status: 500,
        message: "Continuation settlement failed: settlement engine error",
        errorKind: "SETTLEMENT_ENGINE_ERROR",
        reasonCode: nil
    )

    /// A client-declared task-level `result_contract` that cannot authorize this
    /// settlement. Refused BEFORE generation: an unusable contract must not cost
    /// a model call, and it must never be silently replaced by the restatement
    /// default (`reason_code` carries the native contract error code).
    static func resultContractInvalid(detail: String) -> ContinuationTerminal {
        ContinuationTerminal(
            status: 400,
            message: "result_contract is not a usable task-level contract: \(detail)",
            errorKind: "RESULT_CONTRACT_INVALID",
            reasonCode: detail
        )
    }

    /// `result_contract` only has meaning for a request that will settle. Kept
    /// distinct from `SETTLEMENT_WITHOUT_ANCHOR`: the flag pair is fine, the
    /// contract is the stray one, and telling them apart is the difference
    /// between "add the anchor" and "drop the contract".
    static let resultContractWithoutSettlement = ContinuationTerminal(
        status: 400,
        message: "result_contract requires continuation_settle: true",
        errorKind: "RESULT_CONTRACT_WITHOUT_SETTLEMENT",
        reasonCode: nil
    )

    static let invalidContinuationSettle = ContinuationTerminal(
        status: 400,
        message: "continuation_settle must be a JSON boolean",
        errorKind: "INVALID_REQUEST_ENTRY",
        reasonCode: "invalid_continuation_settle"
    )

    static let invalidRiskAcceptance = ContinuationTerminal(
        status: 400,
        message: "accept_invalidated_dependency must be a JSON boolean",
        errorKind: "INVALID_REQUEST_ENTRY",
        reasonCode: "invalid_accept_invalidated_dependency"
    )

    static let riskAcceptanceWithoutAnchor = ContinuationTerminal(
        status: 400,
        message: "accept_invalidated_dependency requires previous_es_state_id",
        errorKind: "INVALID_REQUEST_ENTRY",
        reasonCode: "risk_acceptance_without_anchor"
    )

    static let conflictingResponseOperations = ContinuationTerminal(
        status: 400,
        message: "settlement_consumption cannot be combined with continuation or managed-continuation fields",
        errorKind: "INVALID_REQUEST_ENTRY",
        reasonCode: "request_operation_conflict"
    )
}

extension ContinuationAdmissionFailure {
    /// Stable reason codes for the v0.1 contract.
    var terminal: ContinuationTerminal {
        switch self {
        case .invalidAnchor:
            return ContinuationTerminal(
                status: 422,
                message: "Continuation refused before generation: invalid ES state anchor",
                errorKind: "INPUT_ADMISSION_REFUSED",
                reasonCode: "invalid_anchor"
            )
        case .unavailable:
            return .admissionAuthorityUnavailable
        case .refused(let detail):
            return ContinuationTerminal(
                status: 422,
                message: "Continuation refused before generation: IS admission refused: \(detail)",
                errorKind: "INPUT_ADMISSION_REFUSED",
                reasonCode: "is_refusal"
            )
        }
    }
}

/// Outcome of a successful post-generation settlement step through the
/// product's IS settlement authority. `identityBindingPublished` reports
/// whether the settlement's producer identity binding was made readable.
/// `childESStateID` is the child Execution State the settlement belongs to; it
/// is returned to the client so the NEXT continuation admits through it.
public struct ContinuationSettlementOutcome: Sendable, Equatable {
    public let settlementID: String
    public let identityBindingPublished: Bool
    public let childESStateID: String
    /// Whether this commit explicitly accepted freshness/lineage risk.
    public let acceptInvalidatedDependency: Bool
    /// Freshness/lineage risks accepted and durably recorded by the child commit.
    public let riskNotices: [SettlementRiskNotice]

    public init(
        settlementID: String,
        identityBindingPublished: Bool,
        childESStateID: String,
        acceptInvalidatedDependency: Bool = false,
        riskNotices: [SettlementRiskNotice] = []
    ) {
        self.settlementID = settlementID
        self.identityBindingPublished = identityBindingPublished
        self.childESStateID = childESStateID
        self.acceptInvalidatedDependency = acceptInvalidatedDependency
        self.riskNotices = riskNotices
    }
}

/// One continuation settlement request: the text THIS dispatch generated, the
/// verified parent anchor, the child Execution State the settlement belongs to,
/// and the bindings the pre-generation admission verified. There is no channel
/// for a caller-fabricated result or a re-read of mutable ES state.
public struct ContinuationSettlementRequest: Sendable {
    public let generatedText: String
    public let parentESStateID: String
    /// The parent settlement the pre-generation admission verified. The child
    /// settlement records it as its `continuation-parent` dependency.
    public let parentSettlementID: String
    public let childESStateID: String
    public let verifiedBindings: [String: NativeContractValue]
    /// Same freshness choice used at pre-generation admission. Default true:
    /// a stale parent is committed with a risk notice. The native commit
    /// rechecks the parent dependency under its write transaction either way.
    public let acceptInvalidatedDependency: Bool
    /// Task-level result contract that authorizes THIS settlement, already
    /// parsed and validated by the transport layer. `nil` means the restatement
    /// default — the transport never swaps in a deriving contract on its own.
    public let contractJSON: Data?

    public init(
        generatedText: String,
        parentESStateID: String,
        parentSettlementID: String,
        childESStateID: String,
        verifiedBindings: [String: NativeContractValue],
        acceptInvalidatedDependency: Bool = true,
        contractJSON: Data? = nil
    ) {
        self.generatedText = generatedText
        self.parentESStateID = parentESStateID
        self.parentSettlementID = parentSettlementID
        self.childESStateID = childESStateID
        self.verifiedBindings = verifiedBindings
        self.acceptInvalidatedDependency = acceptInvalidatedDependency
        self.contractJSON = contractJSON
    }
}

/// Typed failures of the settlement step. Only a native result-contract
/// rejection may be `contractRejected`; SQLite, signature and other
/// infrastructure errors must map to `engine` and never masquerade as a
/// business refusal.
public enum ContinuationSettlementFailure: Error, Sendable {
    /// Generated output was refused by the native pre-settlement contract.
    /// `auditDetail` must be audit-safe (no internal disclosure).
    case contractRejected(auditDetail: String)
    /// Settlement infrastructure or unclassified failure.
    case engine(safeReason: String)
}

extension ContinuationSettlementFailure {
    /// Map authoritative-store errors. A native contract rejection is the ONLY
    /// source of `contractRejected`; everything else is engine.
    init(storeError error: Error) {
        if let contract = error as? NativeResultContractError {
            self = .contractRejected(
                auditDetail: "generated output does not satisfy the declared result contract (\(contract.code))"
            )
        } else {
            self = .engine(safeReason: "authoritative settlement unavailable")
        }
    }

    var terminal: ContinuationTerminal {
        switch self {
        case .contractRejected(let detail):
            return ContinuationTerminal(
                status: 422,
                message: "Generated output refused by the native result contract: \(detail)",
                errorKind: "NATIVE_RESULT_CONTRACT_REJECTED",
                reasonCode: nil
            )
        case .engine(let reason):
            return ContinuationTerminal(
                status: 500,
                message: "Continuation settlement failed: \(reason)",
                errorKind: "SETTLEMENT_ENGINE_ERROR",
                reasonCode: nil
            )
        }
    }
}

/// Pure admission-stage classification: typed failure -> its terminal; any
/// unknown error -> 500 ADMISSION_ENGINE_ERROR, never a 422 business refusal.
func continuationAdmissionTerminal(for error: Error) -> ContinuationTerminal {
    if let failure = error as? ContinuationAdmissionFailure {
        return failure.terminal
    }
    return .admissionEngineError
}

/// Pure settlement-stage classification. A raw `NativeResultContractError`
/// thrown through an untyped boundary still maps to the contract refusal;
/// everything else is a 500 engine error.
func continuationSettlementTerminal(for error: Error) -> ContinuationTerminal {
    if let failure = error as? ContinuationSettlementFailure {
        return failure.terminal
    }
    return ContinuationSettlementFailure(storeError: error).terminal
}

/// Injected post-generation settlement authority. It MUST drive the existing
/// native gate + IS settlement (`ExecutionStateGraphStore.settleProducerResult
/// (...producerIdentity:)`) and MUST NOT create a second validation path.
/// Throws `ContinuationSettlementFailure` (or a raw store error, which maps
/// through `init(storeError:)`).
public typealias ContinuationSettlementHandler =
    @Sendable (_ request: ContinuationSettlementRequest) async throws
    -> ContinuationSettlementOutcome

/// Result of the post-generation settlement step on the dispatch path.
enum ContinuationSettlementStep {
    case notRequested
    case settled(ContinuationSettlementOutcome)
    /// An error terminal has already been written for this request; the
    /// dispatch must return without emitting a completed response.
    case refused
}
