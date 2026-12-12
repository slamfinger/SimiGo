import Foundation

/// A risk notice annotating a preserved settlement whose freshness, payload or
/// upstream lineage is compromised. Notices never delete or rewrite a result;
/// they let a human judge the risk (owner ruling A7195E7A, R-42).
///
/// Only two findings are hard refusals: the record does not exist and the
/// recoverable value is empty. Everything else is a notice — a changed payload
/// digest is normal data revision, an invalid or missing upstream does not
/// unsay a result, and all of them are served with the notice attached.
public struct SettlementRiskNotice: Sendable, Equatable {
    public static let payloadDigestMismatch = "payload_digest_mismatch"
    public static let invalidated = "invalidated"
    public static let upstreamInvalidated = "upstream_invalidated"
    public static let upstreamMissing = "upstream_missing"

    public let code: String
    /// The settlement the notice is about (the invalidated or missing member).
    public let settlementID: String
    /// Recorded invalidation cause, when known (e.g. the changed source file).
    public let detail: String

    public init(code: String, settlementID: String, detail: String = "") {
        self.code = code
        self.settlementID = settlementID
        self.detail = detail
    }
}

/// Read-only risk report for a preserved settlement (ruling ⑤). The settled value
/// is returned regardless of validity: invalidation flips a status, it never
/// deletes a result, so a historical query is always answerable. Notices flag the
/// stale freshness / broken lineage for a human to judge; this imposes no gate.
public struct SettlementRiskReport: Sendable, Equatable {
    public let settlementID: String
    public let validity: String
    /// The preserved semantic value, when recoverable for the requested field.
    public let value: String?
    public let notices: [SettlementRiskNotice]

    public init(
        settlementID: String, validity: String,
        value: String?, notices: [SettlementRiskNotice]
    ) {
        self.settlementID = settlementID
        self.validity = validity
        self.value = value
        self.notices = notices
    }
}

/// The one refusal of the ruling-④ gate: the settlement record is absent.
/// Payload drift, own validity and upstream findings do not appear here — the
/// gate appends their `SettlementRiskNotice` and the result is served.
public struct SettlementFreshnessFinding: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case unknownSettlement
    }

    public let kind: Kind
    /// The settlement the finding is about: the gate's subject for the integrity
    /// and own-validity kinds, the closure member for the upstream kinds.
    public let settlementID: String
    /// Recorded invalidation cause, when the row carries one.
    public let detail: String

    public init(kind: Kind, settlementID: String, detail: String = "") {
        self.kind = kind
        self.settlementID = settlementID
        self.detail = detail
    }
}
