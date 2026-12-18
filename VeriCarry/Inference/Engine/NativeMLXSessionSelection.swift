import Foundation

/// Select the next idle LRU candidate without consuming protected in-flight entries.
/// Shared by count- and pressure-driven eviction; pure so it can be tested without a model.
enum SessionEvictionSelection {
    static func takeNextUnprotected<Candidate>(
        _ candidates: inout [Candidate],
        isInFlight: (Candidate) -> Bool
    ) -> Candidate? {
        guard let index = candidates.firstIndex(where: { !isInFlight($0) }) else {
            return nil
        }
        return candidates.remove(at: index)
    }

    /// Re-check the live state at the final removal boundary, not only the snapshot.
    static func isEvictable(inFlightRequestId: String?) -> Bool {
        inFlightRequestId == nil
    }

    /// Active protection: the most recently active session other than the current
    /// key's is exempt from eviction. This prevents digest round-trip requests—
    /// which arrive between user rounds when the main session is not in flight—
    /// from evicting a freshly rebuilt primary shard when that shard alone
    /// exceeds warmTokenBudget. Pure function, testable without a model.
    static func activeProtectedKey(
        _ entries: [(key: String, lastActivity: Date)], keeping currentKey: String
    ) -> String? {
        entries.filter { $0.key != currentKey }
            .max { $0.lastActivity < $1.lastActivity }?.key
    }
}

/// Avoid O(history) transcript comparisons for adoption candidates that already
/// fail a cheaper compatibility gate. The false prefix placeholder deliberately
/// asks the existing eligibility function for its first metadata rejection;
/// only .notStrictPrefix means every cheaper gate passed and the comparison is due.
enum SessionAdoptionPrefixCheck {
    static func isStrictPrefixRequired(
        _ candidate: SessionAdoption.Candidate,
        for request: SessionAdoption.Request,
        compare: () -> Bool
    ) -> Bool {
        guard SessionAdoption.eligibility(candidate, for: request) == .notStrictPrefix else {
            return false
        }
        return compare()
    }
}

/// Global MLX buffer reclamation is a pressure response, not a consequence
/// of ordinary count-based LRU. Keeping reusable buffers avoids turning every
/// count-only eviction into a cold allocation path for the sessions that remain.
enum SessionEvictionCacheReclaim {
    static func shouldPurgeGlobalCache(
        swapPressure: Bool,
        residencyPressure: Bool
    ) -> Bool {
        pressureReason(
            swapPressure: swapPressure,
            residencyPressure: residencyPressure
        ) != nil
    }

    /// Stable reason code shared by both optional-pool and global-buffer reclaim.
    /// Swap wins when both signals are present so traces remain deterministic.
    static func pressureReason(
        swapPressure: Bool,
        residencyPressure: Bool
    ) -> String? {
        if swapPressure { return "swap_pressure" }
        if residencyPressure { return "residency_pressure" }
        return nil
    }
}

/// The same in-flight marker protects generation and lifecycle operations from LRU.
nonisolated enum SessionOperationLease {
    static func canAcquire(currentOwner: String?) -> Bool {
        currentOwner == nil
    }

    /// A stale releaser must never clear a lease acquired by a different operation.
    static func releasing(currentOwner: String?, operationID: String) -> String? {
        currentOwner == operationID ? nil : currentOwner
    }
}
