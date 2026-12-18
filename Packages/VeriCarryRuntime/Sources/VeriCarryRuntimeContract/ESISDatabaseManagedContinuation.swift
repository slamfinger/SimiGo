import Foundation
import CSQLite

extension ESISDatabase {
    // MARK: - Managed continuation (v13)

    /// Payload digest of a settlement row, or nil when the row does not exist.
    public func settlementPayloadDigest(_ settlementID: String) throws -> String? {
        let stmt = try prepare("SELECT payload_digest FROM settlements WHERE settlement_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// The idempotency key an execution state was committed under, if any.
    public func executionStateIdempotencyKey(_ stateID: String) throws -> String? {
        let stmt = try prepare("SELECT idempotency_key FROM execution_states WHERE state_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// The execution state that already committed this idempotency key.
    public func executionStateID(idempotencyKey: String) throws -> String? {
        let stmt = try prepare("SELECT state_id FROM execution_states WHERE idempotency_key=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, idempotencyKey)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// Everything P2 writes for one managed continuation, committed as a single
    /// unit: the `final` snapshot object, the child execution state carrying the
    /// idempotency key, the settlement that references that snapshot, and the
    /// producer identity bindings.
    ///
    /// `preCommit` runs FIRST, while the write lock is held, and is where the
    /// caller re-verifies the pinned anchor, the dependency closure and the
    /// captured inputs. Throwing from it rolls everything back, so a recheck
    /// failure can never leave a partial settlement behind.
    public struct ManagedContinuationPlan {
        public let executionID: String
        public let attempt: Int
        public let idempotencyKey: String
        public let fingerprint: String
        public let finalSnapshot: Data
        public let settled: SettlementAuthority.SettledResult
        public let identity: SettlementIdentityBinding.Identity
        public let childState: ChildExecutionState
        /// The exact IS settlement pinned at P1. It becomes a dependency unless
        /// this execution explicitly recomputed against changed inputs.
        public let anchorSettlementID: String
        /// Declared entries actually named by the model's verified G-phase used set.
        public let sourceDependencies: [SnapshotContract.DeclaredEntry]
        public let recomputed: Bool
        public let preCommit: () throws -> Void

        public init(
            executionID: String, attempt: Int, idempotencyKey: String,
            fingerprint: String, finalSnapshot: Data,
            settled: SettlementAuthority.SettledResult,
            identity: SettlementIdentityBinding.Identity,
            childState: ChildExecutionState,
            anchorSettlementID: String,
            sourceDependencies: [SnapshotContract.DeclaredEntry],
            recomputed: Bool,
            preCommit: @escaping () throws -> Void
        ) {
            self.executionID = executionID
            self.attempt = attempt
            self.idempotencyKey = idempotencyKey
            self.fingerprint = fingerprint
            self.finalSnapshot = finalSnapshot
            self.settled = settled
            self.identity = identity
            self.childState = childState
            self.anchorSettlementID = anchorSettlementID
            self.sourceDependencies = sourceDependencies
            self.recomputed = recomputed
            self.preCommit = preCommit
        }
    }

    public struct ManagedContinuationCommit {
        public let finalSnapshotObjectID: String
        public let settlementID: String
        public let executionID: String
    }

    public func commitManagedContinuation(
        _ plan: ManagedContinuationPlan
    ) throws -> ManagedContinuationCommit {
        try transactionResult {
            try plan.preCommit()
            if let owner = try executionStateID(idempotencyKey: plan.idempotencyKey),
               owner != plan.childState.id {
                throw ManagedRefusal.Refusal(
                    cause: .idempotencyConflict, origin: .idempotency, phase: .p2,
                    evidence: [
                        "execution_id": plan.executionID,
                        "fingerprint": plan.fingerprint,
                        "existing_state_id": owner,
                    ])
            }
            let finalObjectID = try ensureObject(plan.finalSnapshot)
            try insertExecutionStateRow(
                id: plan.childState.id, parentID: plan.childState.parentID,
                modelIdentity: plan.childState.modelIdentity,
                position: plan.childState.position,
                continuationID: plan.childState.continuationID,
                anchor: plan.childState.anchor, lifecycle: "active",
                createdAt: plan.childState.createdAt,
                nextInput: plan.childState.nextInput,
                prefixJSON: plan.childState.prefixJSON,
                idempotencyKey: plan.idempotencyKey,
                branchID: plan.childState.branchID)
            let settlementID = UUID().uuidString
            try insertNativeSettlementRows(
                plan.settled, settlementID: settlementID, stateID: plan.childState.id,
                inputSnapshotObjectID: finalObjectID)
            try insertIdentityBindingRows(settlementID: settlementID, identity: plan.identity)
            try insertManagedContDeps(
                settlementID: settlementID,
                anchorSettlementID: plan.anchorSettlementID,
                sourceDependencies: plan.sourceDependencies,
                recomputed: plan.recomputed)
            return ManagedContinuationCommit(
                finalSnapshotObjectID: finalObjectID,
                settlementID: settlementID,
                executionID: plan.executionID)
        }
    }

    /// P2-only dependency writer. The caller already owns BEGIN IMMEDIATE, so
    /// source revision reconciliation, relationship insertion and settlement
    /// commit are one indivisible unit.
    private func insertManagedContDeps(
        settlementID: String,
        anchorSettlementID: String,
        sourceDependencies: [SnapshotContract.DeclaredEntry],
        recomputed: Bool
    ) throws {
        var seen = Set<String>()
        for entry in sourceDependencies.sorted(by: {
            $0.identity.identifier < $1.identity.identifier
        }) {
            guard seen.insert(entry.identity.identifier).inserted else { continue }
            switch entry.kind {
            case .file:
                try insertManagedContFileBinding(
                    settlementID: settlementID, entry: entry)
            case .settlement:
                guard let dependencyID = entry.settlementID,
                      !dependencyID.isEmpty else {
                    throw DatabaseError.sql(
                        "managed continuation has a settlement source without an identifier")
                }
                try insertManagedContSettleEdge(
                    from: settlementID, to: dependencyID,
                    kind: "managed-continuation-source")
            }
        }

        // A safe recompute deliberately detaches the new result from the stale
        // anchor settlement: the new result is grounded in the newly captured
        // source revisions, while ES parent_id still preserves progression lineage.
        // On an unchanged-input continuation, keep the authoritative IS edge.
        if !recomputed {
            try insertManagedContSettleEdge(
                from: settlementID, to: anchorSettlementID,
                kind: "managed-continuation-anchor")
        }
    }

    /// Attach one used file to this settlement. The file inventory is refreshed
    /// from the exact P1/P2-verified snapshot digest; if that revision changed,
    /// every older dependent is invalidated before this new edge is inserted.
    private func insertManagedContFileBinding(
        settlementID: String,
        entry: SnapshotContract.DeclaredEntry
    ) throws {
        guard let rootID = entry.rootID, !rootID.isEmpty,
              let relativePath = entry.relativePath, !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.split(separator: "/").contains("..") else {
            throw DatabaseError.sql("managed continuation file source has an unusable locator")
        }

        let rootExists: Bool
        do {
            let rootStmt = try prepare("SELECT 1 FROM roots WHERE root_id=? LIMIT 1;")
            defer { sqlite3_finalize(rootStmt) }
            try bind(rootStmt, 1, rootID)
            rootExists = try stepRowOrDone(rootStmt)
        }
        guard rootExists else {
            throw DatabaseError.sql("managed continuation source root is not registered: \(rootID)")
        }

        let existingFileID = try externalFileID(rootID: rootID, relativePath: relativePath)
        let previousDigest = try externalFileDigest(rootID: rootID, relativePath: relativePath)
        if existingFileID != nil, previousDigest != Optional(entry.digest) {
            let affected = try affectedClosure(rootID: rootID, relativePath: relativePath)
            try invalidateRetrievalSettlesTx(
                rootID: rootID, relativePath: relativePath, oldDigest: previousDigest ?? "")
            try markSettlesInvalidTx(
                affected, cause: "managed-source-revision:\(rootID)/\(relativePath)")
        }

        let now = Self.stamp(Date())
        let ext = URL(fileURLWithPath: relativePath).pathExtension.lowercased()
        let kind = ext.isEmpty ? "file" : ext
        try execBinding("""
        INSERT INTO external_files(
            root_id, relative_path, kind, size, modified_at, content_digest,
            indexed_at, last_seen_at, status)
        VALUES(?,?,?,?,?,?,?,?, 'present')
        ON CONFLICT(root_id, relative_path) DO UPDATE SET
            kind=excluded.kind, size=excluded.size, modified_at=excluded.modified_at,
            content_digest=excluded.content_digest, last_seen_at=excluded.last_seen_at,
            status='present';
        """) { stmt in
            try bind(stmt, 1, rootID)
            try bind(stmt, 2, relativePath)
            try bind(stmt, 3, kind)
            try bind(stmt, 4, entry.size.map { Int64($0) })
            try bind(stmt, 5, entry.modified)
            try bind(stmt, 6, entry.digest)
            try bind(stmt, 7, now)
            try bind(stmt, 8, now)
        }

        guard let fileID = try externalFileID(rootID: rootID, relativePath: relativePath) else {
            throw DatabaseError.sql("managed continuation source inventory row was not committed")
        }
        let sourceDependencyID = try ensureExtSourceDepTx(
            rootID: rootID, relativePath: relativePath)
        try execBinding("""
        INSERT INTO settlement_bindings(
            settlement_id, name, value_digest, source_root_id, source_file_id,
            source_dependency_id)
        VALUES(?,?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, settlementID)
            try bind(stmt, 2, "managed-source:\(rootID)/\(relativePath)")
            try bind(stmt, 3, entry.digest)
            try bind(stmt, 4, rootID)
            try bind(stmt, 5, fileID)
            try bind(stmt, 6, sourceDependencyID)
        }

        if let address = try fileContentObject(rootID: rootID, relativePath: relativePath),
           address == entry.digest, try objectRow(address) != nil {
            _ = try recordExtSourceContentObsTx(
                dependencyID: sourceDependencyID, rootID: rootID,
                relativePath: relativePath, contentAddress: address,
                sourceDigest: entry.digest,
                reason: "managed-continuation-source")
        }
    }

    /// Validate the upstream receipt and record both the recursive invalidation
    /// edge and the append-only content-addressed dependency revision.
    private func insertManagedContSettleEdge(
        from: String, to: String, kind: String
    ) throws {
        guard !from.isEmpty, !to.isEmpty, from != to else {
            throw DatabaseError.sql("managed continuation settlement dependency is invalid")
        }
        let objectID = try validatedSettleDepObjectID(to)
        try execBinding("""
        INSERT INTO dependency_edges(from_settlement, to_settlement, kind)
        SELECT ?,?,?
        WHERE NOT EXISTS (
            SELECT 1 FROM dependency_edges
            WHERE from_settlement=? AND to_settlement=? AND kind=?);
        """) { stmt in
            try bind(stmt, 1, from)
            try bind(stmt, 2, to)
            try bind(stmt, 3, kind)
            try bind(stmt, 4, from)
            try bind(stmt, 5, to)
            try bind(stmt, 6, kind)
        }
        _ = try appendDependencyInTransaction(
            dependencyID: "settlement:\(from) -> settlement:\(to)",
            contentAddress: objectID, reason: kind)
    }

    /// Binding rows recorded for one settlement, as name -> digest. Constraint
    /// bindings from the native gate live in the same table, so callers must look
    /// up the `producer.` keys rather than assume the dictionary is exhaustive.
    public func settlementBindings(settlementID: String) throws -> [String: String] {        let stmt = try prepare("""
        SELECT name, value_digest FROM settlement_bindings WHERE settlement_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        var out: [String: String] = [:]
        while try stepRowOrDone(stmt) {
            let name = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let value = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            if !name.isEmpty { out[name] = value }
        }
        return out
    }

    /// Newest settlement recorded for a state, or nil when the state never settled.
    ///
    /// This is a recency pointer inside ONE state's own lifecycle. It never
    /// ranks two settlements of the same question against each other: those
    /// live under different states and different settlement ids, and retrieval
    /// (`citableSettlementSummaries`) returns all of them. The IS holds both;
    /// it does not pick which one is right.
    public func latestSettlementID(forStateID stateID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT settlement_id FROM settlements WHERE state_id=?
        ORDER BY settled_at DESC, settlement_id DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        if try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0) {
            return String(cString: c)
        }
        return nil
    }
}
