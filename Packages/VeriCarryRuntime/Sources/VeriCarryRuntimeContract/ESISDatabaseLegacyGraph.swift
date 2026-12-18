import Foundation
import CSQLite

extension ESISDatabase {
    // MARK: - Legacy JSON graph migration

    /// Mirror of the app's persisted `ExecutionGraphDocument`. Decoded directly so
    /// the database layer stays independent of SwiftUI/app types.
    private struct LegacyGraphDocument: Codable {
        struct State: Codable {
            let id: String; let parentID: String?; let modelIdentity: String
            let createdAt: Date; var position: Int; var continuationID: String
            var nextInput: String; var anchor: String; var prefix: [String]
            var lifecycle: String; let checkpointIDs: [UUID]; let branchID: String?
        }
        struct Checkpoint: Codable {
            let id: UUID; let stateID: String; let modelIdentity: String; let position: Int
            let continuationID: String; let nextInput: String; let anchor: String
            let prefix: [String]; let createdAt: Date; let checksum: String
        }
        let contractVersion: String
        let representationID: String
        let states: [State]
        let checkpoints: [Checkpoint]
    }

    public struct LegacyImportOutcome: Equatable {
        public let statesImported: Int
        public let settlementsImported: Int
        public let contractVersion: String
    }

    /// Import a legacy JSON execution graph into SQLite inside ONE transaction,
    /// validate it field-by-field on read-back, then write a migration receipt.
    /// On any failure the transaction rolls back and the source file is untouched,
    /// so no half-written authority remains and nothing is double-written.
    @discardableResult
    public func importLegacyGraph(jsonData: Data, sourceLabel: String, contractVersion expected: String = "v1.0-amended") throws -> LegacyImportOutcome {
        let decoder = JSONDecoder()
        let doc: LegacyGraphDocument
        do { doc = try decoder.decode(LegacyGraphDocument.self, from: jsonData) }
        catch { throw DatabaseError.notADatabase("legacy graph decode failed: \(error)") }

        guard doc.contractVersion == expected else {
            throw DatabaseError.contractVersionMismatch(doc.contractVersion)
        }

        var outcome = LegacyImportOutcome(statesImported: 0, settlementsImported: 0, contractVersion: doc.contractVersion)

        var legacyStatesByID: [String: LegacyGraphDocument.State] = [:]
        for state in doc.states {
            guard legacyStatesByID.updateValue(state, forKey: state.id) == nil else {
                throw DatabaseError.migrationMismatch("duplicate legacy execution state: \(state.id)")
            }
        }
        func resolveLegacyBranch(_ stateID: String, visiting: Set<String> = []) throws -> String {
            guard !visiting.contains(stateID) else {
                throw DatabaseError.migrationMismatch("cycle in legacy execution graph at \(stateID)")
            }
            guard let state = legacyStatesByID[stateID] else {
                return try executionStateBranchID(stateID) ?? stateID
            }
            if let explicit = state.branchID?.trimmingCharacters(in: .whitespacesAndNewlines) {
                guard !explicit.isEmpty else {
                    throw DatabaseError.migrationMismatch("empty legacy branch ID: \(stateID)")
                }
                return explicit
            }
            if let parentID = state.parentID {
                if legacyStatesByID[parentID] != nil {
                    return try resolveLegacyBranch(parentID, visiting: visiting.union([stateID]))
                }
                return try executionStateBranchID(parentID) ?? parentID
            }
            return stateID
        }
        var legacyBranchIDs: [String: String] = [:]
        for state in doc.states {
            legacyBranchIDs[state.id] = try resolveLegacyBranch(state.id)
        }

        let enc = JSONEncoder()
        func jsonText(_ value: some Encodable) -> String {
            String(data: (try? enc.encode(value)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
        }
        try transaction {
            // Import the FULL representation so retiring the legacy JSON after a
            // validated hand-off is loss-free: next_input, prefix and checkpoint
            // links land in the same v2 columns `writeGraph` uses.
            for s in doc.states {
                try execBinding("""
                INSERT INTO execution_states(state_id, parent_id, model_identity, position, continuation_id, anchor, lifecycle, created_at, next_input, prefix_json, checkpoint_ids_json, client_identity_id, branch_id)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?);
                """) { stmt in
                    try bind(stmt, 1, s.id)
                    try bind(stmt, 2, s.parentID)
                    try bind(stmt, 3, s.modelIdentity)
                    try bind(stmt, 4, Int64(s.position))
                    try bind(stmt, 5, s.continuationID)
                    try bind(stmt, 6, s.anchor)
                    try bind(stmt, 7, s.lifecycle)
                    try bind(stmt, 8, Self.stamp( s.createdAt))
                    try bind(stmt, 9, s.nextInput)
                    try bind(stmt, 10, jsonText(s.prefix))
                    try bind(stmt, 11, jsonText(s.checkpointIDs.map { $0.uuidString }))
                    try bind(stmt, 12, Self.ownerNamespace)
                    try bind(stmt, 13, legacyBranchIDs[s.id])
                }
            }
            for c in doc.checkpoints {
                let canonical = (try? enc.encode(c.prefix)) ?? Data()
                let payloadObject = try ensureObject(canonical)
                try execBinding("""
                INSERT INTO settlements(settlement_id, state_id, schema_version, payload, payload_digest, signature, contract_version, settled_at, validation_status, payload_object_id)
                VALUES(?,?,?,?,?,?,?,?,?,?);
                """) { stmt in
                    try bind(stmt, 1, c.id.uuidString)
                    try bind(stmt, 2, c.stateID)
                    try bind(stmt, 3, doc.representationID)
                    try bind(stmt, 4, Data())
                    try bind(stmt, 5, c.checksum)
                    try bind(stmt, 6, String?.none)
                    try bind(stmt, 7, doc.contractVersion)
                    try bind(stmt, 8, Self.stamp( c.createdAt))
                    try bind(stmt, 9, "MIGRATED_LEGACY")
                    try bind(stmt, 10, payloadObject)
                }
                try recordSettleValidityEventTx(
                    settlementID: c.id.uuidString, validity: "valid", cause: nil,
                    at: Self.stamp(c.createdAt))
                _ = try appendIndexEntryInTransaction(
                    identity: "settlement:\(c.id.uuidString)", objectID: payloadObject)
                // Also land the checkpoint in the ES-owned checkpoints table so a
                // post-retirement readGraph() reproduces the graph, not only the
                // settlement receipts.
                try execBinding("""
                INSERT INTO checkpoints(checkpoint_id, state_id, model_identity, position, continuation_id, next_input, anchor, prefix_json, created_at, checksum)
                VALUES(?,?,?,?,?,?,?,?,?,?);
                """) { stmt in
                    try bind(stmt, 1, c.id.uuidString)
                    try bind(stmt, 2, c.stateID)
                    try bind(stmt, 3, c.modelIdentity)
                    try bind(stmt, 4, Int64(c.position))
                    try bind(stmt, 5, c.continuationID)
                    try bind(stmt, 6, c.nextInput)
                    try bind(stmt, 7, c.anchor)
                    try bind(stmt, 8, jsonText(c.prefix))
                    try bind(stmt, 9, Self.stamp( c.createdAt))
                    try bind(stmt, 10, c.checksum)
                }
            }

            // Read-back verification, field by field.
            try verifyReadBack(doc: doc, expectedBranchIDs: legacyBranchIDs)

            try execBinding("INSERT INTO migration_receipts(source_kind, source_digest, result, rows_imported, completed_at) VALUES(?,?,?,?,?);") { stmt in
                try bind(stmt, 1, "legacy_execution_graph")
                try bind(stmt, 2, sourceLabel)
                try bind(stmt, 3, "ok")
                try bind(stmt, 4, Int64(doc.states.count + doc.checkpoints.count))
                try bind(stmt, 5, Self.stamp( Date()))
            }
            outcome = LegacyImportOutcome(statesImported: doc.states.count,
                                          settlementsImported: doc.checkpoints.count,
                                          contractVersion: doc.contractVersion)
        }
        return outcome
    }

    private func verifyReadBack(
        doc: LegacyGraphDocument, expectedBranchIDs: [String: String]
    ) throws {
        let dec = JSONDecoder()
        for s in doc.states {
            let stmt = try prepare("SELECT position, continuation_id, anchor, lifecycle, next_input, prefix_json, checkpoint_ids_json, branch_id FROM execution_states WHERE state_id=?;")
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, s.id)
            guard try stepRowOrDone(stmt) else {
                throw DatabaseError.migrationMismatch("state not read back: \(s.id)")
            }
            let pos = Int(sqlite3_column_int64(stmt, 0))
            let cont = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let anchor = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            let nextInput = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
            let prefixText = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? "[]"
            let cpText = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? "[]"
            let branchID = sqlite3_column_text(stmt, 7).map { String(cString: $0) } ?? ""
            let prefixRead = try dec.decode([String].self, from: Data(prefixText.utf8))
            let cpStrings = try dec.decode([String].self, from: Data(cpText.utf8))
            let cpRead = try cpStrings.map { value -> UUID in
                guard let id = UUID(uuidString: value) else {
                    throw DatabaseError.migrationMismatch(
                        "invalid checkpoint UUID in state \(s.id): \(value)")
                }
                return id
            }
            guard pos == s.position, cont == s.continuationID, anchor == s.anchor,
                  nextInput == s.nextInput, prefixRead == s.prefix,
                  cpRead == s.checkpointIDs, branchID == expectedBranchIDs[s.id] else {
                throw DatabaseError.migrationMismatch("state field drift: \(s.id)")
            }
        }
        // Checkpoints must also be present in the ES-owned table for a loss-free
        // post-retirement graph read, not only as settlement receipts.
        for c in doc.checkpoints {
            let stmt = try prepare("SELECT checksum, state_id, prefix_json FROM checkpoints WHERE checkpoint_id=?;")
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, c.id.uuidString)
            guard try stepRowOrDone(stmt) else {
                throw DatabaseError.migrationMismatch("checkpoint not read back: \(c.id)")
            }
            let sum = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let state = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let prefixText = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "[]"
            let prefixRead = try dec.decode([String].self, from: Data(prefixText.utf8))
            guard sum == c.checksum, state == c.stateID, prefixRead == c.prefix else {
                throw DatabaseError.migrationMismatch("checkpoint field drift: \(c.id)")
            }
        }
        for c in doc.checkpoints {
            let stmt = try prepare("SELECT payload_digest, state_id FROM settlements WHERE settlement_id=?;")
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, c.id.uuidString)
            guard try stepRowOrDone(stmt) else {
                throw DatabaseError.migrationMismatch("settlement not read back: \(c.id)")
            }
            let digest = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let state = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            guard digest == c.checksum, state == c.stateID else {
                throw DatabaseError.migrationMismatch("settlement field drift: \(c.id)")
            }
        }
    }
}
