import Foundation
import Synchronization

/// Execution lineage: Session, Execution, Branch, Checkpoint, and Trace remain
/// distinct identities. This file describes only one execution's lifecycle and
/// associations; it does not absorb other identity objects or make execution decisions.

public enum ExecutionStatus: String, Sendable {
    case running
    case completed
    case failed
    case cancelled
}

public struct ExecutionRecord: Sendable {
    public let executionId: String
    public let requestId: String
    public let agentId: String?
    public let sessionId: String
    public let logicalBranchId: String
    public var status: ExecutionStatus
    public let startedAt: Date
    public var completedAt: Date?
    /// Storage key of the persisted checkpoint; set only after performSave succeeds.
    public var checkpointKey: String?
}

/// Branch fork event: parent and child are addressed at the storageKey level,
/// meaning which branch a checkpoint was copied from. This is not
/// execution→execution lineage; a fork produces no execution-level parent/child.
public struct BranchForkEvent: Sendable, Hashable {
    public let parent: String
    public let child: String
    public let at: Date
}

/// Bounded per-Runtime lineage log with FIFO eviction; append and query only.
nonisolated public final class ExecutionLineage: @unchecked Sendable {
    private struct Storage {
        var records: [ExecutionRecord] = []
        var forks: [BranchForkEvent] = []
    }

    private let capacity: Int
    private let lock: Mutex<Storage>

    public init(capacity: Int = 128) {
        self.capacity = capacity
        self.lock = Mutex(Storage())
    }

    public func begin(_ record: ExecutionRecord) {
        lock.withLock { storage in
            storage.records.append(record)
            if storage.records.count > capacity {
                storage.records.removeFirst(storage.records.count - capacity)
            }
        }
    }

    public func end(executionId: String, status: ExecutionStatus) {
        lock.withLock { storage in
            guard let idx = storage.records.firstIndex(where: { $0.executionId == executionId }) else { return }
            storage.records[idx].status = status
            storage.records[idx].completedAt = Date()
        }
    }

    public func attachCheckpoint(executionId: String, checkpointKey: String) {
        lock.withLock { storage in
            if let idx = storage.records.firstIndex(where: { $0.executionId == executionId }) {
                storage.records[idx].checkpointKey = checkpointKey
            }
        }
    }

    /// Branch fork event: recorded only after the entire fork (save→copy→load)
    /// succeeds; a failed fork leaves no false parent→child provenance.
    public func recordFork(parent: String, child: String) {
        lock.withLock { storage in
            storage.forks.append(
                BranchForkEvent(parent: parent, child: child, at: Date()))
            if storage.forks.count > capacity {
                storage.forks.removeFirst(storage.forks.count - capacity)
            }
        }
    }

    public var snapshot: (records: [ExecutionRecord], forks: [BranchForkEvent]) {
        lock.withLock { storage in
            (records: storage.records, forks: storage.forks)
        }
    }
}
