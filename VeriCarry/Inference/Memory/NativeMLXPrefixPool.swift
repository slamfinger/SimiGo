import Foundation
import MLX
import MLXLMCommon
import VeriCarry2Experimental
import VeriCarryRuntimeContract

/// In-process coordination for the memory prefix pool.
///
/// The disk pool and its artifact store were retired on 2026-12-13. What
/// remains is the cancelled-turn continuation carrier: after a long first
/// prefill is cut off by a client timeout, the retry does not recompute the
/// span the engine already proved it holds. The representation dies with the
/// process or model unload and never touches disk.
nonisolated final class NativeMLXPrefixPool: @unchecked Sendable {
    static let shared = NativeMLXPrefixPool()

    private let lock = NSLock()

    /// Execution→representation bindings used by the session fork path.
    let bindings = ExecutionBindingRegistry()

    /// The namespace is for PHYSICAL KV compatibility only. Producer/model identity
    /// remains provenance for semantic Information-Space result reuse; it is added
    /// here solely because a KV tensor cannot cross weight or tokenizer content.
    static func namespace(
        modelID: String, kvFingerprint: String?, thinkingDisabled: Bool,
        engineIdentity: SettlementIdentityBinding.Identity
    ) -> PrefixPoolNamespace? {
        guard engineIdentity.isSpecified else { return nil }
        let physicalIdentity = SettlementIdentityBinding.digest(
            engineIdentity.model + "\u{1f}" + engineIdentity.tokenizer)
        return PrefixPoolNamespace(
            modelID: modelID,
            kvFingerprint: (kvFingerprint ?? "none")
                + "|think:" + (thinkingDisabled ? "0" : "1")
                + "|physical:" + physicalIdentity)
    }

    /// Installs the token-level prefix lookup hook; called once at model load.
    /// The lookup consults only the in-process memory pool. A miss leaves the
    /// upstream `.prefillAll` path byte-identical.
    func installHook(
        modelID: String, kvFingerprint: String?, thinkingDisabled: Bool,
        engineIdentity: SettlementIdentityBinding.Identity
    ) {
        guard RuntimeTuning.prefixMemoryPoolEnabled else { return }
        guard let namespace = Self.namespace(
            modelID: modelID, kvFingerprint: kvFingerprint,
            thinkingDisabled: thinkingDisabled, engineIdentity: engineIdentity)
        else {
            lock.withLock { installedNamespace = nil }
            ChatSession.crossSessionPrefixLookup = nil
            RuntimeTraceLogger.shared.trace("[MLX] prefixPoolDisabled reason=physicalIdentityAbsent")
            return
        }
        lock.withLock { installedNamespace = namespace }
        ChatSession.crossSessionPrefixLookup = { promptTokenIds in
            PrefixMemoryPool.shared.adopt(
                promptTokenIds: promptTokenIds, namespace: namespace)
                .map { ($0.snapshot, $0.matchedTokenCount) }
        }
    }

    /// Base-config namespace at install time; capture accepts only equal sessions.
    private var installedNamespace: PrefixPoolNamespace?

    /// Boundary capture at the cancel point; only the engine's own proof may enter.
    ///
    /// Must be called before eviction (`session.clear()`).
    /// `interruptedPrefixBoundary()` throws a typed error when it cannot prove a
    /// boundary; here the reason is only recorded as one `memPoolCaptureRefused`
    /// line — objects still in the physical cache are never recovery evidence.
    /// Returns the token count actually booked (0 = none booked) for the caller.
    func captureInterruptedPrefix(
        _ session: ChatSession,
        modelID: String, kvFingerprint: String?, thinkingDisabled: Bool,
        engineIdentity: SettlementIdentityBinding.Identity,
        esStateID: String?, traceKey: String
    ) async -> Int {
        guard RuntimeTuning.prefixMemoryPoolEnabled,
            let namespace = Self.namespace(
                modelID: modelID, kvFingerprint: kvFingerprint,
                thinkingDisabled: thinkingDisabled, engineIdentity: engineIdentity)
        else { return 0 }
        guard lock.withLock({ installedNamespace }) == namespace else {
            RuntimeTraceLogger.shared.trace(
                "[MLX] memPoolCaptureSkip session=\(traceKey) reason=notBaseNamespace")
            return 0
        }
        do {
            let boundary = try await session.interruptedPrefixBoundary()
            // installHook may swap the namespace while the boundary is being
            // proven. Booking under the one captured before the await would put
            // this runtime's entry where the next model looks for its own.
            guard lock.withLock({ installedNamespace }) == namespace else {
                RuntimeTraceLogger.shared.trace(
                    "[MLX] memPoolCaptureSkip session=\(traceKey) reason=namespaceReplaced")
                return 0
            }
            guard let entry = PrefixMemoryPool.shared.capture(
                boundary, namespace: namespace, esStateID: esStateID)
            else {
                RuntimeTraceLogger.shared.trace(
                    "[MLX] memPoolCaptureRejected session=\(traceKey)"
                        + " tokens=\(boundary.tokenCount) bytes=\(boundary.bytes)")
                return 0
            }
            RuntimeTraceLogger.shared.trace(
                "[MLX] memPoolCapture session=\(traceKey) tokens=\(boundary.tokenCount)"
                    + " bytes=\(boundary.bytes)"
                    + " layers=\(boundary.attentionLayerCount)a/\(boundary.recurrentLayerCount)r"
                    + " es=\(esStateID.map { String($0.suffix(12)) } ?? "-")")
            return entry.tokenCount
        } catch let error as ChatSession.InterruptedPrefixBoundaryError {
            RuntimeTraceLogger.shared.trace(
                "[MLX] memPoolCaptureRefused session=\(traceKey) reason=\(error.description)")
            return 0
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[MLX] memPoolCaptureFailed session=\(traceKey) err=\(String(describing: error))")
            return 0
        }
    }
}
