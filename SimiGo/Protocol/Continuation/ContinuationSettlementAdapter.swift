import Foundation
import SimiGoRuntimeContract

// ponytail: these builders bind the settlement contract to the authoritative
// Execution State store and the native prefix pool, neither of which this stage
// ports. The portable server target has no caller for them — it leaves the
// settlement handler slot empty, which fails closed — so the file is Apple-side
// only until stage 4 supplies a portable store.
#if !SIMIGO_CORE_PACKAGE

// The production builders of the continuation-settlement authority. They bind
// the contract in `ContinuationSettlement.swift` to the authoritative
// Execution State store and to the native prefix pool, so they live apart from
// that file, which is only the handler and its values.

// MARK: - Production settlement adapter (NativeMLX wiring)

/// Build the production post-generation settlement authority for a native
/// runtime bound to the model snapshot at `modelPath`. It is the wiring site
/// between the Responses hot path and the product's IS settlement authority,
/// and it adds no second result-contract validation, signature or settlement
/// logic:
///
/// * the generated text, the verified parent anchor, the child Execution State
///   and the verified bindings are the ones the pre-generation admission and
///   the dispatch produced for THIS request (see `settlementStep`); the adapter
///   never accepts a caller-fabricated result, a re-read of mutable ES state,
///   or an identity borrowed from another execution — the producer identity is
///   re-derived from the runtime's own model snapshot, the same way the
///   admission side derives its consumer;
/// * settlement runs through `ExecutionStateGraphStore.settleContinuationResult`
///   -> native gate + ONE authoritative SQLite transaction that creates the
///   child ES, its settlement and the producer identity bindings;
/// * a native result-contract refusal surfaces as
///   `NATIVE_RESULT_CONTRACT_REJECTED`, any infrastructure or missing-authority
///   fault as `SETTLEMENT_ENGINE_ERROR`, and the native gate throws BEFORE the
///   store writes, so a refused request leaves no child state and no partial
///   settlement.
func makeMLXContSettleHandler(
    modelPath: String
) -> ContinuationSettlementHandler {
    // A-2 write side: the engine exported this branch's prefix representation at
    // the end of the turn that generated THIS text (the export is awaited before
    // generation returns), and it is looked up by THIS request's child ES id —
    // never taken from the request body or from another execution.
    return makeContSettleHandler(modelPath: modelPath) { childESStateID in
        NativeMLXPrefixPool.shared.representation(forBranch: childESStateID)
    }
}

/// Carrier-neutral builder for the same authority. Only the KV lookup is
/// carrier-specific: a runtime that exports a prefix representation supplies it,
/// and a runtime that holds none (llama.cpp keeps its own prefix cells) supplies
/// `nil`. A nil representation records no KV claim, so the settlement stays fully
/// authoritative at the value level and the next admission simply has no KV
/// authority to grant — it still verifies the payload, validity and closure.
func makeContSettleHandler(
    modelPath: String,
    kvRepresentationProvider: @escaping @Sendable (String) -> SettlementKVBinding.Representation?
) -> ContinuationSettlementHandler {
    return { request in
        let kvRepresentation = kvRepresentationProvider(request.childESStateID)
        return try await MainActor.run {
            try settleForNativeMLXContinuation(
                store: ExecutionStateGraphStore(),
                request: request,
                modelPath: modelPath,
                kvRepresentation: kvRepresentation
            )
        }
    }
}

/// The adapter body, separated from the actor hop so it can be driven
/// directly against an isolated authoritative store. Same authority, same
/// native gate: it only calls the store's continuation settlement entry.
@MainActor
func settleForNativeMLXContinuation(
    store: ExecutionStateGraphStore,
    request: ContinuationSettlementRequest,
    modelPath: String,
    kvRepresentation: SettlementKVBinding.Representation? = nil
) throws -> ContinuationSettlementOutcome {
    // The anchor must name a live state in the authoritative graph; an
    // unknown anchor is an authority/infrastructure fault, never a
    // business (contract) refusal.
    guard store.state(request.parentESStateID) != nil else {
        throw ContinuationSettlementFailure.engine(
            safeReason: "continuation anchor not found in the authoritative graph")
    }
    // Producer identity is re-derived from THIS runtime's own model snapshot —
    // never supplied by the caller, never taken from another execution.
    let producer = ProducerIdentity.identity(fromPath: modelPath)
    let commit = try store.settleContinuationResult(
        generatedText: request.generatedText,
        parentStateID: request.parentESStateID,
        parentSettlementID: request.parentSettlementID,
        childStateID: request.childESStateID,
        verifiedBindings: request.verifiedBindings,
        contractJSON: request.contractJSON
            ?? ExecutionStateGraphStore.referenceResultContractJSON,
        producerIdentity: producer,
        kvRepresentation: kvRepresentation,
        acceptInvalidatedDependency: request.acceptInvalidatedDependency
    )
    // The atomic database method returns only after the child state row, the
    // settlement rows and both producer identity rows commit as one unit.
    // Tests independently read the stored rows back from SQLite; no racy
    // post-commit latest lookup is needed.
    return ContinuationSettlementOutcome(
        settlementID: commit.settlementID,
        identityBindingPublished: true,
        childESStateID: commit.childStateID,
        acceptInvalidatedDependency: request.acceptInvalidatedDependency,
        riskNotices: commit.riskNotices
    )
}

#endif
