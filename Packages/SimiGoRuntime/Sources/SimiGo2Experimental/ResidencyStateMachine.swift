import Foundation

/// Minimal pure state and event model for Runtime Residency contract verification.
///
/// This is a verification skeleton only. It does not execute materialization,
/// touch MLX, own runtime concurrency, or implement a controller.
public struct ResidencyBookkeeping: Equatable, Sendable {
    public private(set) var residentGroupIDs: Set<String>

    public init(residentGroupIDs: Set<String> = []) {
        self.residentGroupIDs = residentGroupIDs
    }

    public mutating func apply(_ transfer: ResidencyTransfer) {
        switch transfer {
        case .load(let groupID):
            residentGroupIDs.insert(groupID)
        case .evict(let groupID):
            residentGroupIDs.remove(groupID)
        }
    }
}

public enum ResidencyTransfer: Equatable, Sendable {
    case load(groupID: String)
    case evict(groupID: String)
}

/// Append-only transfer audit trail. Replay is the authoritative verification
/// operation for INV-1; it is deliberately independent of a future controller.
public final class ResidencyTransferLog: @unchecked Sendable {
    private var entries: [ResidencyTransfer] = []

    /// Record the transfer and return the bookkeeping after applying it.
    func appendAndApply(
        _ transfer: ResidencyTransfer,
        to bookkeeping: ResidencyBookkeeping
    ) -> ResidencyBookkeeping {
        entries.append(transfer)
        var next = bookkeeping
        next.apply(transfer)
        return next
    }

    func replay(initial: ResidencyBookkeeping) -> ResidencyBookkeeping {
        entries.reduce(into: initial) { $0.apply($1) }
    }
}

public enum ResidencyControllerState: Equatable, Sendable {
    case clean
    case dirty
}

public enum ResidencyStateMachineEvent: Equatable, Sendable {
    case planAdmission(requiredGroupIDs: Set<String>)
    case loadCommitted(groupID: String)
    case loadFailed(groupID: String, reason: String)
    case evictCommitted(groupID: String)
    case evictFailed(groupID: String, reason: String)
    case auditMatched
    case auditMismatch(expectedBytes: Int64, observedBytes: Int64)
    case recover
}

public enum ResidencyStateMachineEffect: Equatable, Sendable {
    case admissionAccepted
    case admissionRejectedDirty
    case enteredDirty
    case transferCommitted
    case transferRejected
    case auditAccepted
    case recoverRequired
    case recovered
}

public struct ResidencyStateMachineResult: Equatable, Sendable {
    public let state: ResidencyControllerState
    public let effect: ResidencyStateMachineEffect

    public init(
        state: ResidencyControllerState,
        effect: ResidencyStateMachineEffect
    ) {
        self.state = state
        self.effect = effect
    }
}

/// Deterministic state-machine skeleton for L2 verification.
///
/// Invariants represented here:
/// - DIRTY is entered only by eviction failure or audit mismatch.
/// - DIRTY rejects plan admission.
/// - DIRTY can leave only through explicit recovery.
/// - an ordinary load failure does not silently poison bookkeeping.
///
/// Transfer execution remains outside this type.
public final class ResidencyStateMachine: @unchecked Sendable {
    public private(set) var state: ResidencyControllerState = .clean
    public private(set) var bookkeeping: ResidencyBookkeeping
    public let transferLog: ResidencyTransferLog
    private let initialBookkeeping: ResidencyBookkeeping

    public init(initialBookkeeping: ResidencyBookkeeping = ResidencyBookkeeping()) {
        self.initialBookkeeping = initialBookkeeping
        self.bookkeeping = initialBookkeeping
        self.transferLog = ResidencyTransferLog()
    }

    @discardableResult
    public func reduce(
        _ event: ResidencyStateMachineEvent
    ) -> ResidencyStateMachineResult {
        switch event {
        case .planAdmission:
            return result(state == .clean ? .admissionAccepted : .admissionRejectedDirty)

        case .loadCommitted(let groupID):
            return commit(.load(groupID: groupID))

        case .evictCommitted(let groupID):
            return commit(.evict(groupID: groupID))

        case .loadFailed:
            return result(.transferRejected)

        case .evictFailed:
            state = .dirty
            return result(.enteredDirty)

        case .auditMatched:
            return result(state == .clean ? .auditAccepted : .recoverRequired)

        case .auditMismatch:
            state = .dirty
            return result(.enteredDirty)

        case .recover:
            guard state == .dirty else { return result(.recoverRequired) }
            state = .clean
            bookkeeping = transferLog.replay(initial: initialBookkeeping)
            return result(.recovered)
        }
    }

    /// Record one committed transfer and apply it; refused outside CLEAN.
    private func commit(_ transfer: ResidencyTransfer) -> ResidencyStateMachineResult {
        guard state == .clean else { return result(.transferRejected) }
        bookkeeping = transferLog.appendAndApply(transfer, to: bookkeeping)
        return result(.transferCommitted)
    }

    private func result(_ effect: ResidencyStateMachineEffect) -> ResidencyStateMachineResult {
        ResidencyStateMachineResult(state: state, effect: effect)
    }
}
