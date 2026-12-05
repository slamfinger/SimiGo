import Foundation

/// PhysicalUseRegistry (F3 Coordinator Skeleton, IMPLEMENTATION_PLANNING
/// Q1) — transient in-flight physical-operation protection.
///
/// D-I4: this counts PHYSICAL OPERATIONS in flight, never Execution
/// Bindings (BindingCount ≠ PhysicalUseCount). D-C2: a deletion request
/// while count > 0 is DEFERRED, not dropped — eviction delayed ≠
/// artifact pinned. P2 continuity: the onDelete sink is the store's
/// artifact deletion (the same deletion the eviction path always
/// performed, now gated).
public final class PhysicalUseRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var pendingDeletes: Set<String> = []
    private let onDelete: (String) -> Void

    /// `onDelete(key)` performs the physical deletion for one artifact
    /// key. Called synchronously; must not re-enter the registry.
    public init(onDelete: @escaping (String) -> Void) {
        self.onDelete = onDelete
    }

    /// Acquire one physical use of the artifact `key`.
    public func acquire(_ key: String) {
        lock.lock()
        counts[key, default: 0] += 1
        lock.unlock()
    }

    /// Release one physical use. When the count reaches zero, any
    /// deferred deletion fires.
    public func release(_ key: String) {
        lock.lock()
        let remaining = (counts[key] ?? 1) - 1
        if remaining <= 0 {
            counts[key] = nil
            let owed = pendingDeletes.remove(key) != nil
            lock.unlock()
            if owed { onDelete(key) }
        } else {
            counts[key] = remaining
            lock.unlock()
        }
    }

    /// Eviction path (D-C2): request physical deletion. If uses are in
    /// flight the deletion is DEFERRED until the count reaches zero.
    public func requestDelete(_ key: String) {
        lock.lock()
        let inFlight = (counts[key] ?? 0) > 0
        if inFlight { pendingDeletes.insert(key) }
        lock.unlock()
        if !inFlight { onDelete(key) }
    }
}
