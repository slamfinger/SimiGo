import Foundation
import CSQLite

extension ESISDatabase {
    // MARK: - Source identity resolution (v17)

    struct StoredSettlementReuse {
        let settlementID: UUID
        let stateID: String
        let advancementID: String?
    }

    struct StoredSourceIdentityRow {
        let settlementID: String
        let payloadDigest: String
        let revision: Int
        let previousSettlementID: String?
    }

    static func cleanedOperationKey(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty
        else { return nil }
        return value
    }

    static func sourceLabel(_ identity: SettlementSourceIdentity) -> String {
        "\(identity.sourceType)/\(identity.sourceSessionID)"
            + "/\(identity.sourceTurnID)/\(identity.sourceMessageID)"
    }

    /// Resolve a declared submission against what the carrier already holds.
    /// Returns a hit only for an exact identity (and, when present, operation
    /// key) match with the same payload digest; every other overlap throws.
    /// Caller owns the transaction, so the read and the later insert cannot be
    /// interleaved with a competing submission on another connection.
    func settlementReuse(
        declared: SettlementSourceIdentity?,
        operationKey: String?,
        payloadDigest: String,
        requestedStateID: String,
        declaredDependencies: [DeclaredDependency],
        settlementEdges: [SettlementDependency]
    ) throws -> StoredSettlementReuse? {
        var identityHit: StoredSourceIdentityRow?
        if let declared, let stored = try storedSourceIdentity(declared) {
            guard stored.payloadDigest == payloadDigest else {
                throw SettlementIdentityError.identityConflict(
                    "source \(Self.sourceLabel(declared)) revision \(declared.revision) "
                        + "already carries a different payload digest")
            }
            identityHit = stored
        }
        if let operationKey, let stored = try storedOperationKey(operationKey) {
            guard stored.payloadDigest == payloadDigest else {
                throw SettlementIdentityError.operationKeyConflict(
                    "operation key '\(operationKey)' already carries a different payload digest")
            }
            if let identityHit, identityHit.settlementID != stored.settlementID {
                throw SettlementIdentityError.operationKeyConflict(
                    "operation key '\(operationKey)' settled a different submission "
                        + "than the declared source identity")
            }
            if declared != nil, identityHit == nil {
                // The key settled a submission that declared no source; attaching
                // this declaration afterwards would merge two distinct sources.
                throw SettlementIdentityError.operationKeyConflict(
                    "operation key '\(operationKey)' was settled without the declared source identity")
            }
            return try settlementReuseOf(
                settlementID: stored.settlementID,
                requestedStateID: requestedStateID,
                declaredDependencies: declaredDependencies,
                settlementEdges: settlementEdges)
        }
        if let identityHit {
            let hit = try settlementReuseOf(
                settlementID: identityHit.settlementID,
                requestedStateID: requestedStateID,
                declaredDependencies: declaredDependencies,
                settlementEdges: settlementEdges)
            if let operationKey {
                // The identity is the authority; the key only makes this call
                // replayable. It is bound to the identity's settlement, never
                // to a new one.
                try insertOperationKeyRow(
                    operationKey, payloadDigest: payloadDigest,
                    settlementID: identityHit.settlementID)
            }
            return hit
        }
        return nil
    }

    func settlementReuseOf(
        settlementID: String,
        requestedStateID: String,
        declaredDependencies: [DeclaredDependency],
        settlementEdges: [SettlementDependency]
    ) throws -> StoredSettlementReuse {
        guard let uuid = UUID(uuidString: settlementID) else {
            throw DatabaseError.sql("stored settlement id is not a UUID: \(settlementID)")
        }
        if !declaredDependencies.isEmpty {
            let recorded = try settlementDependencies(settlementID: settlementID)
            for dependency in declaredDependencies {
                let expectedID = Self.settlementDependencyID(
                    settlementID: settlementID, dependencyID: dependency.dependencyID)
                let address = recorded.last { $0.dependencyID == expectedID }?.contentAddress
                guard address == dependency.contentAddress else {
                    throw SettlementIdentityError.identityConflict(
                        "reused settlement does not carry declared dependency "
                            + "'\(dependency.dependencyID)'")
                }
            }
        }
        for dependency in settlementEdges {
            let stmt = try prepare("""
            SELECT dependency_scope, branch_id FROM dependency_edges
            WHERE from_settlement=? AND to_settlement=? AND kind=? LIMIT 1;
            """)
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, settlementID)
            try bind(stmt, 2, dependency.settlementID)
            try bind(stmt, 3, dependency.kind)
            guard try stepRowOrDone(stmt) else {
                throw SettlementIdentityError.identityConflict(
                    "reused settlement does not carry settlement dependency "
                        + "\(dependency.settlementID) (\(dependency.kind))")
            }
            let storedScope = sqlite3_column_text(stmt, 0)
                .map { String(cString: $0) } ?? "shared_base"
            let storedBranch = sqlite3_column_text(stmt, 1)
                .map { String(cString: $0) }
            let expectedBranch = dependency.scope == .branchLocal
                ? try executionStateBranchID(requestedStateID) : nil
            guard storedScope == dependency.scope.rawValue, storedBranch == expectedBranch else {
                throw SettlementIdentityError.identityConflict(
                    "reused settlement dependency scope differs for "
                        + "\(dependency.settlementID)")
            }
        }
        return StoredSettlementReuse(
            settlementID: uuid,
            stateID: try settlementStateID(settlementID) ?? requestedStateID,
            advancementID: try latestAdvancementID(settlementID: settlementID))
    }

    /// Enforce explicit version transitions: the first declared revision is 1,
    /// every later one is exactly the next revision of the same source, and a
    /// new revision must carry new content. A retry can never be mistaken for
    /// an update, and a version can never be skipped or overwritten.
    func assertRevisionTransition(
        _ identity: SettlementSourceIdentity, payloadDigest: String
    ) throws -> String? {
        let newest = try newestSourceRevision(identity)
        let label = Self.sourceLabel(identity)
        guard let newest else {
            guard identity.revision == 1 else {
                throw SettlementIdentityError.revisionConflict(
                    "source \(label) has no settled predecessor; the first declared revision is 1, got \(identity.revision)")
            }
            return nil
        }
        guard identity.revision == newest.revision + 1 else {
            throw SettlementIdentityError.revisionConflict(
                "source \(label) is settled at revision \(newest.revision); "
                    + "the next declared revision is \(newest.revision + 1), got \(identity.revision)")
        }
        guard newest.payloadDigest != payloadDigest else {
            throw SettlementIdentityError.revisionConflict(
                "source \(label) revision \(identity.revision) repeats the content of "
                    + "revision \(newest.revision); a new version must change the result")
        }
        return newest.settlementID
    }

    func storedSourceIdentity(
        _ identity: SettlementSourceIdentity
    ) throws -> StoredSourceIdentityRow? {
        let stmt = try prepare("""
        SELECT settlement_id, payload_digest, source_revision, previous_settlement_id
        FROM settlement_source_identities
        WHERE source_type=? AND source_session_id=? AND source_turn_id=?
          AND source_message_id=? AND source_revision=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, identity.sourceType)
        try bind(stmt, 2, identity.sourceSessionID)
        try bind(stmt, 3, identity.sourceTurnID)
        try bind(stmt, 4, identity.sourceMessageID)
        try bind(stmt, 5, Int64(identity.revision))
        guard try stepRowOrDone(stmt) else { return nil }
        return StoredSourceIdentityRow(
            settlementID: sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            payloadDigest: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
            revision: Int(sqlite3_column_int64(stmt, 2)),
            previousSettlementID: sqlite3_column_text(stmt, 3).map { String(cString: $0) })
    }

    func newestSourceRevision(
        _ identity: SettlementSourceIdentity
    ) throws -> StoredSourceIdentityRow? {
        let stmt = try prepare("""
        SELECT settlement_id, payload_digest, source_revision, previous_settlement_id
        FROM settlement_source_identities
        WHERE source_type=? AND source_session_id=? AND source_turn_id=?
          AND source_message_id=?
        ORDER BY source_revision DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, identity.sourceType)
        try bind(stmt, 2, identity.sourceSessionID)
        try bind(stmt, 3, identity.sourceTurnID)
        try bind(stmt, 4, identity.sourceMessageID)
        guard try stepRowOrDone(stmt) else { return nil }
        return StoredSourceIdentityRow(
            settlementID: sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            payloadDigest: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
            revision: Int(sqlite3_column_int64(stmt, 2)),
            previousSettlementID: sqlite3_column_text(stmt, 3).map { String(cString: $0) })
    }

    func storedOperationKey(
        _ key: String
    ) throws -> (payloadDigest: String, settlementID: String)? {
        let stmt = try prepare("""
        SELECT payload_digest, settlement_id FROM settlement_operation_keys
        WHERE operation_key=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, key)
        guard try stepRowOrDone(stmt) else { return nil }
        return (
            sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "")
    }

    /// Caller owns the transaction.
    func insertSourceIdentityRow(
        _ identity: SettlementSourceIdentity,
        payloadDigest: String,
        settlementID: String,
        previousSettlementID: String?
    ) throws {
        try execBinding("""
        INSERT INTO settlement_source_identities(
            identity_id, source_type, source_session_id, source_turn_id,
            source_message_id, source_revision, payload_digest, settlement_id,
            previous_settlement_id, created_at)
        VALUES(?,?,?,?,?,?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, UUID().uuidString)
            try bind(stmt, 2, identity.sourceType)
            try bind(stmt, 3, identity.sourceSessionID)
            try bind(stmt, 4, identity.sourceTurnID)
            try bind(stmt, 5, identity.sourceMessageID)
            try bind(stmt, 6, Int64(identity.revision))
            try bind(stmt, 7, payloadDigest)
            try bind(stmt, 8, settlementID)
            try bind(stmt, 9, previousSettlementID)
            try bind(stmt, 10, Self.stamp(Date()))
        }
    }

    /// Caller owns the transaction.
    func insertOperationKeyRow(
        _ key: String, payloadDigest: String, settlementID: String
    ) throws {
        try execBinding("""
        INSERT INTO settlement_operation_keys(
            operation_key, payload_digest, settlement_id, created_at)
        VALUES(?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, key)
            try bind(stmt, 2, payloadDigest)
            try bind(stmt, 3, settlementID)
            try bind(stmt, 4, Self.stamp(Date()))
        }
    }

    func settlementStateID(_ settlementID: String) throws -> String? {
        let stmt = try prepare("SELECT state_id FROM settlements WHERE settlement_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    func settlementForState(_ stateID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT settlement_id FROM settlements
        WHERE state_id=? AND state_id IS NOT NULL LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    func latestAdvancementID(settlementID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT advancement_id FROM information_advancements
        WHERE settlement_id=?
        ORDER BY advanced_at DESC, rowid DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    func latestAdvRetrievalSettleID(settlementID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT retrieval_settlement_id FROM information_advancements
        WHERE settlement_id=?
        ORDER BY advanced_at DESC, rowid DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    static func settlementDependencyID(
        settlementID: String, dependencyID: String
    ) -> String {
        "settlement:\(settlementID) -> \(dependencyID)"
    }

    /// Insert the settlement row and the native gate's constraint-binding rows.
    /// Caller owns the transaction so this can participate in the atomic identity
    /// commit without opening a nested transaction.
    func insertNativeSettlementRows(
        _ settled: SettlementAuthority.SettledResult,
        settlementID: String,
        stateID: String?,
        validationStatusOverride: String? = nil,
        inputSnapshotObjectID: String? = nil
    ) throws {
        let payloadObject = try ensureObject(settled.validatedPayload)
        if let inputSnapshotObjectID {
            // The referenced object must already exist in this transaction
            // (the FK enforces it); a settlement never references a snapshot it
            // did not also write before commit.
            guard try objectRow(inputSnapshotObjectID) != nil else {
                throw DatabaseError.sql("input snapshot object missing: \(inputSnapshotObjectID)")
            }
        }
        try execBinding("""
        INSERT INTO settlements(settlement_id, state_id, schema_version, payload, payload_digest, signature, contract_version, settled_at, validation_status, payload_object_id, input_snapshot_object_id, result_contract_id, result_contract_digest)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, settlementID)
            try bind(stmt, 2, stateID)
            try bind(stmt, 3, settled.schemaVersion)
            try bind(stmt, 4, Data())
            try bind(stmt, 5, settled.payloadDigest)
            try bind(stmt, 6, String?.none)
            try bind(stmt, 7, NativeResultContract.supportedVersion)
            try bind(stmt, 8, Self.stamp(settled.settledAt))
            try bind(stmt, 9, validationStatusOverride ?? settled.trace.validationStatus)
            try bind(stmt, 10, payloadObject)
            try bind(stmt, 11, inputSnapshotObjectID)
            try bind(stmt, 12, settled.contractID)
            try bind(stmt, 13, settled.contractDigest)
        }
        try recordSettleValidityEventTx(
            settlementID: settlementID, validity: "valid", cause: nil,
            at: Self.stamp(settled.settledAt))
        _ = try appendIndexEntryInTransaction(
            identity: "settlement:\(settlementID)", objectID: payloadObject)
        // Settlement payload is a JSON wrapper; the same fact body has a separate
        // content-addressed object. Register it so the body can be retrieved.
        if (validationStatusOverride ?? settled.trace.validationStatus) != "IS_RETRIEVAL" {
            _ = try registerSettlementFactBody(payloadObjectID: payloadObject)
        }
        for ct in settled.trace.constraintChecks {
            try execBinding("INSERT INTO settlement_bindings(settlement_id, name, value_digest, source_root_id, source_file_id) VALUES(?,?,?,?,?);") { stmt in
                try bind(stmt, 1, settlementID)
                try bind(stmt, 2, ct.binding ?? ct.field)
                try bind(stmt, 3, ct.kind)
                try bind(stmt, 4, String?.none)
                try bind(stmt, 5, nil as Int64?)
            }
        }
    }
}
