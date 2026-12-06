import Foundation
import SQLite3
import XCTest
@testable import SimiGoRuntimeContract

/// C-3 proof: the managed continuation pins the anchor, writes one declared
/// snapshot before the model call, and commits the final snapshot + settlement
/// + idempotency key in a single P2 transaction. Refusals never masquerade as
/// successes and never rewrite history.
final class ManagedContinuationTests: XCTestCase {
    private typealias Snapshot = SnapshotContract
    private typealias Managed = ManagedContinuation
    private typealias Refusal = ManagedRefusal

    private enum TestError: Error { case notCommitted, notRefused, corruptObject }

    // MARK: - Fixtures

    private func makeDatabase(_ name: String) throws -> (ESISDatabase, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("simigo-managed-\(UUID().uuidString)-\(name).sqlite3")
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        // Managed-source P2 tests use a registered inventory row; the runtime
        // refreshes its digest from the exact captured source before settlement.
        try db.indexExternalFile(
            rootID: "root-1", relativePath: "Sources/A.swift", kind: "swift",
            size: 0, modifiedAt: nil, contentDigest: nil)
        addTeardownBlock {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(
                    at: URL(fileURLWithPath: url.path + suffix))
            }
        }
        return (db, url)
    }

    /// Run one SQL, return affected rows; throw on failure, do not swallow the reason.
    @discardableResult
    private func exec(_ handle: OpaquePointer, _ sql: String) throws -> Int32 {
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &error)
        if let error {
            sqlite3_free(error)
        }
        guard rc == SQLITE_OK else { throw TestError.corruptObject }
        return sqlite3_changes(handle)
    }

    /// Simulate disk corruption: corrupt stored object bytes so content no longer matches address.
    /// The source object table is write-once (ABORT trigger): drop the trigger, change bytes,
    /// matching real corruption bypassing SQL. Byte count stays the same, CHECK still passes.
    private func corruptObject(_ objectID: String, at url: URL) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let handle else { throw TestError.corruptObject }
        defer { sqlite3_close_v2(handle) }
        let changed = try exec(
            handle,
            """
            DROP TRIGGER IF EXISTS is_objects_append_only_update;
            UPDATE is_objects SET content=x'00', byte_size=1 WHERE object_id='\(objectID)';
            """)
        guard changed == 1 else { throw TestError.corruptObject }
    }

    /// Inject invalidation: append an invalid event to the verdict ledger; the view takes latest.
    /// The ledger is append-only; no reverse rewrite.
    private func invalidateSettlement(_ settlementID: String, at url: URL) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let handle else { throw TestError.corruptObject }
        defer { sqlite3_close_v2(handle) }
        let changed = try exec(handle, """
        INSERT INTO settlement_validity_events(settlement_id, validity, cause, recorded_at)
        VALUES ('\(settlementID)', 'invalid', 'injected-test-invalidation',
                '2026-11-13T00:00:00.000Z');
        """)
        guard changed == 1 else { throw TestError.corruptObject }
    }

    /// Change the authoritative ES lifecycle through a separate SQLite
    /// connection, matching a concurrent graph discard while a managed request runs.
    private func setLifecycle(_ lifecycle: String, stateID: String, at url: URL) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let handle else { throw TestError.corruptObject }
        defer { sqlite3_close_v2(handle) }
        let changed = try exec(
            handle,
            "UPDATE execution_states SET lifecycle='\(lifecycle)' WHERE state_id='\(stateID)';")
        guard changed == 1 else { throw TestError.corruptObject }
    }

    private func setUnknownLifecycle(_ stateID: String, at url: URL) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let handle else { throw TestError.corruptObject }
        defer { sqlite3_close_v2(handle) }
        _ = try exec(handle, """
            DROP TRIGGER IF EXISTS execution_states_lifecycle_insert_guard;
            DROP TRIGGER IF EXISTS execution_states_lifecycle_update_guard;
            UPDATE execution_states SET lifecycle='quarantined'
            WHERE state_id='\(stateID)';
            """)
    }
    private func settled(_ text: String) throws -> SettlementAuthority.SettledResult {
        let contract = #"{"schema_version":"simigo.result-contract/v1","fields":{"secret":{"pattern":"^SECRET=(.+)$","type":"string"}},"constraints":[{"kind":"digest_equals_binding","field":"secret","binding":"secret_commitment"}]}"#
        return try SettlementAuthority.authorize(
            generatedText: text,
            contractJSON: Data(contract.utf8),
            verifiedBindings: ["secret_commitment": .string("2b1a5d9f0a1183c966ce8325a252424579a625c1b2314654dd6aaebaf9c334a8")])
    }

    private func entry(_ content: String, path: String = "Sources/A.swift") throws -> Snapshot.DeclaredEntry {
        let data = Data(content.utf8)
        return try Snapshot.DeclaredEntry(
            fileRootID: "root-1", relativePath: path,
            sha256: Snapshot.sha256Hex(data), byteSource: .embedded(data),
            size: data.count, modified: "2026-10-27T00:00:00.000Z",
            statIdentity: .init(device: "1", inode: "2", modificationNanoseconds: "3"))
    }

    private func request(_ policy: RecomputePolicy) -> Snapshot.Request {
        Snapshot.Request(
            kind: "chat", rootIDs: ["root-1"],
            contractJSON: Data(#"{"schema_version":"simigo.result-contract/v1","fields":{}}"#.utf8),
            recomputePolicy: policy.rawValue, idempotencyKey: "idem-1")
    }

    private func seedParent(_ db: ESISDatabase) throws {
        try db.recordExecutionState(
            id: "state-parent", parentID: nil, modelIdentity: "mlx:m",
            position: 1, continuationID: "C-parent", anchor: "a",
            lifecycle: "saved", createdAt: Date(timeIntervalSince1970: 1_790_000_000))
        _ = try db.recordNativeSettlementWithIdentity(
            try settled("SECRET=NORTH>EAST"), stateID: "state-parent",
            identity: .init(model: "mlx:m", tokenizer: "tok:t"))
    }

    private func config(
        anchor: String, policy: RecomputePolicy, child: String, position: Int,
        key: String? = nil
    ) -> Managed.Config {
        Managed.Config(
            executionID: "exec-\(child)", attempt: 1, anchorStateID: anchor,
            policy: policy, snapshotRequest: request(policy),
            childStateID: child, childModelIdentity: "mlx:m", childPosition: position,
            identity: .init(model: "mlx:m", tokenizer: "tok:t"),
            capturedAt: Date(timeIntervalSince1970: 1_790_000_050),
            idempotencyKey: key)
    }

    private func capture(_ content: String) -> Managed.Capture {
        { _ in Managed.Captured(entries: [try self.entry(content)],
                                asOf: Date(timeIntervalSince1970: 1_790_000_050)) }
    }

    private func generate(_ content: String, calls: Counter) -> Managed.Generate {
        { declared in
            calls.value += 1
            return Managed.Generated(
                used: [Snapshot.UsedItem.from(declared: declared.entries[0], injectedAs: "context[0]")],
                settled: try self.settled("SECRET=NORTH>EAST"),
                nextInput: content)
        }
    }

    final class Counter: @unchecked Sendable { var value = 0 }

    private func committed(
        _ outcome: Managed.Outcome, file: StaticString = #filePath, line: UInt = #line
    ) throws -> Managed.Committed {
        guard case .committed(let value) = outcome else {
            XCTFail("expected committed, got \(outcome)", file: file, line: line)
            throw TestError.notCommitted
        }
        return value
    }

    private func refused(
        _ outcome: Managed.Outcome, file: StaticString = #filePath, line: UInt = #line
    ) throws -> (Refusal.Refusal, Bool) {
        guard case .refused(let refusal, let persisted) = outcome else {
            XCTFail("expected refused, got \(outcome)", file: file, line: line)
            throw TestError.notRefused
        }
        return (refusal, persisted)
    }

    // MARK: - Policy typing

    func testPolicyResolutionRejectsConflictAndUnsupportedValues() {
        XCTAssertEqual(
            try RecomputePolicy.resolve(
                managedAnchorPresent: true, settlementConsumptionPresent: false, raw: nil),
            .never)
        XCTAssertEqual(
            try RecomputePolicy.resolve(
                managedAnchorPresent: true, settlementConsumptionPresent: false,
                raw: "allow_safe_recompute"),
            .allowSafeRecompute)
        XCTAssertThrowsError(try RecomputePolicy.resolve(
            managedAnchorPresent: true, settlementConsumptionPresent: true, raw: "never")
        ) { error in
            XCTAssertEqual((error as? Refusal.Refusal)?.cause, .recomputePolicyConflict)
            XCTAssertEqual(
                Refusal.external(error as! Refusal.Refusal, entry: .managedContinuation).status, 400)
        }
        XCTAssertThrowsError(try RecomputePolicy.resolve(
            managedAnchorPresent: true, settlementConsumptionPresent: false, raw: "always")
        ) { error in
            XCTAssertEqual((error as? Refusal.Refusal)?.cause, .recomputePolicyInvalid)
        }
        // An unsupported value is reported before the two-entry conflict (§D3).
        XCTAssertThrowsError(try RecomputePolicy.resolve(
            managedAnchorPresent: true, settlementConsumptionPresent: true, raw: "sometimes")
        ) { error in
            XCTAssertEqual((error as? Refusal.Refusal)?.cause, .recomputePolicyInvalid)
        }
        XCTAssertThrowsError(try RecomputePolicy.resolve(
            managedAnchorPresent: false, settlementConsumptionPresent: false, raw: "never")
        ) { error in
            XCTAssertEqual((error as? Refusal.Refusal)?.cause, .recomputePolicyInvalid)
        }
        // Absence is not an entry: an anchor plus settlement_consumption request
        // without the policy field keeps its pre-C behavior instead of becoming
        // a 400 conflict.
        XCTAssertEqual(
            try RecomputePolicy.resolve(
                managedAnchorPresent: true, settlementConsumptionPresent: true, raw: nil),
            .never)
    }

    func testFingerprintCoversSevenDimensionsAndChangesWithPolicy() {
        let base = IdempotencyFingerprint.make(
            anchorStateID: "s", anchorSettlementID: "t", declaredInputDigest: "d",
            contractJSON: Data("{}".utf8), rootIDs: ["b", "a"], policy: .never)
        XCTAssertEqual(base.components.count, 7)
        XCTAssertEqual(Set(base.components.keys), Set(IdempotencyFingerprint.dimensions))

        let reordered = IdempotencyFingerprint.make(
            anchorStateID: "s", anchorSettlementID: "t", declaredInputDigest: "d",
            contractJSON: Data("{}".utf8), rootIDs: ["a", "b"], policy: .never)
        XCTAssertEqual(base.digest, reordered.digest, "root order must not change the fingerprint")

        let allowed = IdempotencyFingerprint.make(
            anchorStateID: "s", anchorSettlementID: "t", declaredInputDigest: "d",
            contractJSON: Data("{}".utf8), rootIDs: ["a", "b"], policy: .allowSafeRecompute)
        XCTAssertNotEqual(base.digest, allowed.digest)
    }

    func testFingerprintBindsResultContractSoDifferentTasksDoNotCollide() {
        // Same anchor, same declared input, same snapshot contract, same roots and
        // policy — only the task-level RESULT contract differs. Opening derivation
        // lets one input settle under different task contracts; those must never
        // share an idempotency key, or a deriving task would be served the
        // restatement's already-committed settlement.
        let restatement = IdempotencyFingerprint.make(
            anchorStateID: "s", anchorSettlementID: "t", declaredInputDigest: "d",
            contractJSON: Data("{}".utf8), rootIDs: ["a"], policy: .never,
            resultContractJSON: Data("{\"contract_id\":\"simigo.continuation.restatement\"}".utf8))
        let derivation = IdempotencyFingerprint.make(
            anchorStateID: "s", anchorSettlementID: "t", declaredInputDigest: "d",
            contractJSON: Data("{}".utf8), rootIDs: ["a"], policy: .never,
            resultContractJSON: Data("{\"contract_id\":\"simigo.continuation.derive.v1\"}".utf8))
        XCTAssertNotEqual(restatement.digest, derivation.digest)
        XCTAssertEqual(
            restatement.components["contract"], derivation.components["contract"],
            "the snapshot/input contract is unchanged between the two tasks")
        XCTAssertNotEqual(
            restatement.components["result_contract"], derivation.components["result_contract"])
    }

    // MARK: - Happy path

    func testCommitWritesDeclaredFinalAndSettlementTogether() async throws {
        let (db, _) = try makeDatabase("commit")
        try seedParent(db)
        let calls = Counter()

        let outcome = try await Managed.run(
            db: db,
            config: config(anchor: "state-parent", policy: .never, child: "child-1", position: 2),
            capture: capture("let a = 1\n"),
            generate: generate("let a = 1\n", calls: calls))

        let commit = try committed(outcome)
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(commit.modelCalls, 1)
        XCTAssertEqual(commit.settlementsWritten, 1)
        XCTAssertEqual(commit.replayable, true)
        XCTAssertFalse(commit.reusedExecution)
        XCTAssertFalse(commit.recomputed)

        // The settlement points at the final snapshot, and the final snapshot
        // points back at the declared one.
        XCTAssertEqual(
            try db.settlementInputSnapshotObjectID(settlementID: commit.settlementID),
            commit.finalSnapshotID)
        let final = try Snapshot.Final.decode(try db.readObject(commit.finalSnapshotID))
        XCTAssertEqual(final.declaredSnapshotID, commit.declaredSnapshotID)
        XCTAssertTrue(final.replayable)
        XCTAssertNoThrow(try final.verify(
            against: Snapshot.Declared.decode(try db.readObject(commit.declaredSnapshotID))))

        // The idempotency key lives on the child state, not on a side table.
        XCTAssertEqual(try db.executionStateIdempotencyKey("child-1"), commit.fingerprint)
        XCTAssertNil(db.failureAudit(executionID: "exec-child-1"))
    }

    // MARK: - Policy `never`

    func testPolicyNeverRefusesWhenInputsChangedWithoutCallingTheModel() async throws {
        let (db, _) = try makeDatabase("never")
        try seedParent(db)

        let first = try committed(try await Managed.run(
            db: db, config: config(anchor: "state-parent", policy: .never, child: "child-1", position: 2),
            capture: capture("let a = 1\n"), generate: generate("let a = 1\n", calls: Counter())))

        let settlementsBefore = try db.count("settlements")
        let objectsBefore = try db.count("is_objects")
        let calls = Counter()

        let outcome = try await Managed.run(
            db: db, config: config(anchor: "child-1", policy: .never, child: "child-2", position: 3),
            capture: capture("let a = 2\n"), generate: generate("let a = 2\n", calls: calls))

        let (refusal, persisted) = try refused(outcome)
        XCTAssertEqual(refusal.cause, .snapshotInconsistent)
        XCTAssertEqual(refusal.phase, .p1)
        XCTAssertTrue(persisted)
        XCTAssertEqual(calls.value, 0, "a refusal before G must not run the model")
        XCTAssertEqual(try db.count("settlements"), settlementsBefore)
        XCTAssertEqual(try db.count("is_objects"), objectsBefore + 1,
                       "P1 refuses before S: only the audit object is written")
        XCTAssertNil(try db.executionStatePosition("child-2"))

        let audit = try XCTUnwrap(db.failureAudit(executionID: "exec-child-2"))
        XCTAssertEqual(audit.phase, .p1)
        XCTAssertEqual(audit.modelCalls, 0)
        XCTAssertEqual(audit.settlementsWritten, 0)
        XCTAssertNotNil(first.settlementID)

        // The external mapping keeps this out of the request-format bucket.
        XCTAssertNil(Refusal.external(refusal, entry: .managedContinuation).reasonCode)
        XCTAssertEqual(Refusal.external(refusal, entry: .managedContinuation).status, 422)
    }

    func testAllowSafeRecomputeProceedsOnChangedInputs() async throws {
        let (db, _) = try makeDatabase("recompute")
        try seedParent(db)
        let first = try committed(try await Managed.run(
            db: db, config: config(anchor: "state-parent", policy: .allowSafeRecompute,
                                   child: "child-1", position: 2),
            capture: capture("let a = 1\n"),
            generate: generate("let a = 1\n", calls: Counter())))

        let calls = Counter()
        let commit = try committed(try await Managed.run(
            db: db, config: config(anchor: "child-1", policy: .allowSafeRecompute,
                                   child: "child-2", position: 3),
            capture: capture("let a = 2\n"),
            generate: generate("let a = 2\n", calls: calls)))

        XCTAssertTrue(commit.recomputed)
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(commit.settlementsWritten, 1)
        let final = try Snapshot.Final.decode(try db.readObject(commit.finalSnapshotID))
        XCTAssertEqual(final.declaredInputDigest.count, 64)
        XCTAssertEqual(final.recheck["policy"], "allow_safe_recompute")
        XCTAssertEqual(try db.settlementValidity(first.settlementID), "invalid",
                       "the prior result is invalidated by the changed file revision")
        XCTAssertEqual(try db.settlementValidity(commit.settlementID), "valid",
                       "a safe recompute is grounded in the new source and is not attached to the stale anchor")
        XCTAssertFalse(
            Set(try db.upstreamDependencyClosure(ofSettlement: commit.settlementID))
                .contains(first.settlementID),
            "safe recompute must not inherit the invalidated anchor settlement")
    }

    // MARK: - Post-generation violations

    func testUsedItemOutsideDeclaredIsRefusedAfterTheModelCall() async throws {
        let (db, _) = try makeDatabase("used")
        try seedParent(db)
        let settlementsBefore = try db.count("settlements")
        let objectsBefore = try db.count("is_objects")

        let stranger = try entry("not captured\n", path: "Sources/B.swift")
        let outcome = try await Managed.run(
            db: db, config: config(anchor: "state-parent", policy: .never, child: "child-1", position: 2),
            capture: capture("let a = 1\n"),
            generate: { _ in
                Managed.Generated(
                    used: [Snapshot.UsedItem.from(declared: stranger, injectedAs: "context[1]")],
                    settled: try self.settled("SECRET=NORTH>EAST"),
                    nextInput: "out")
            })

        let (refusal, persisted) = try refused(outcome)
        XCTAssertEqual(refusal.cause, .snapshotUsedUndeclared)
        XCTAssertEqual(refusal.phase, .p2)
        XCTAssertTrue(persisted)
        XCTAssertEqual(try db.count("settlements"), settlementsBefore,
                       "a post-generation violation must not settle")
        XCTAssertNil(try db.executionStatePosition("child-1"))
        XCTAssertEqual(try db.count("is_objects"), objectsBefore + 2,
                       "the S-phase declared snapshot is retained plus one audit object")

        let audit = try XCTUnwrap(db.failureAudit(executionID: "exec-child-1"))
        XCTAssertEqual(audit.modelCalls, 1)
        XCTAssertEqual(audit.settlementsWritten, 0)
        let external = Refusal.external(refusal, entry: .managedContinuation)
        XCTAssertEqual(external.status, 422)
        XCTAssertNil(external.reasonCode)
        XCTAssertNotEqual(external.errorKind, Refusal.invalidRequestEntryKind)
    }

    func testAnchorAdvancingDuringGenerationIsRefusedAtCommit() async throws {
        let (db, _) = try makeDatabase("advanced")
        try seedParent(db)
        let settlementsBefore = try db.count("settlements")
        let calls = Counter()

        let outcome = try await Managed.run(
            db: db, config: config(anchor: "state-parent", policy: .never, child: "child-1", position: 2),
            capture: capture("let a = 1\n"),
            generate: { declared in
                calls.value += 1
                _ = try db.recordNativeSettlement(
                    try self.settled("SECRET=NORTH>EAST"), stateID: "state-parent")
                return Managed.Generated(
                    used: [Snapshot.UsedItem.from(declared: declared.entries[0], injectedAs: "context[0]")],
                    settled: try self.settled("SECRET=NORTH>EAST"),
                    nextInput: "out")
            })

        let (refusal, persisted) = try refused(outcome)
        XCTAssertEqual(refusal.cause, .invalidAnchor)
        XCTAssertEqual(refusal.phase, .p2)
        XCTAssertTrue(persisted)
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(try db.count("settlements"), settlementsBefore + 1,
                       "only the externally written settlement exists")
        XCTAssertNil(try db.executionStatePosition("child-1"))
    }

    func testUnknownAnchorLifecycleFailsClosedBeforeGeneration() async throws {
        let (db, url) = try makeDatabase("unknown-anchor-lifecycle")
        try seedParent(db)
        try setUnknownLifecycle("state-parent", at: url)
        let before = try db.count("settlements")
        let calls = Counter()

        let outcome = try await Managed.run(
            db: db,
            config: config(anchor: "state-parent", policy: .never,
                           child: "child-unknown-lifecycle", position: 2),
            capture: capture("let a = 1\\n"),
            generate: generate("let a = 1\\n", calls: calls))

        let (refusal, persisted) = try refused(outcome)
        XCTAssertEqual(refusal.cause, .invalidAnchor)
        XCTAssertTrue(persisted)
        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(try db.count("settlements"), before)
        XCTAssertNil(try db.executionStatePosition("child-unknown-lifecycle"))
    }
    func testDiscardedAnchorRefusesBeforeGeneration() async throws {
        let (db, url) = try makeDatabase("discarded-anchor-p1")
        try seedParent(db)
        try setLifecycle("discarded", stateID: "state-parent", at: url)
        let settlementsBefore = try db.count("settlements")
        let calls = Counter()

        let outcome = try await Managed.run(
            db: db,
            config: config(anchor: "state-parent", policy: .never,
                           child: "child-discarded-p1", position: 2),
            capture: capture("let a = 1\n"),
            generate: generate("let a = 1\n", calls: calls))

        let (refusal, persisted) = try refused(outcome)
        XCTAssertEqual(refusal.cause, .invalidAnchor)
        XCTAssertEqual(refusal.phase, .p1)
        XCTAssertTrue(persisted)
        XCTAssertEqual(calls.value, 0, "a discarded anchor must refuse before G")
        XCTAssertEqual(try db.count("settlements"), settlementsBefore)
        XCTAssertNil(try db.executionStatePosition("child-discarded-p1"))
    }

    func testAnchorDiscardedDuringGenerationRefusesInsideP2() async throws {
        let (db, url) = try makeDatabase("discarded-anchor-p2")
        try seedParent(db)
        let settlementsBefore = try db.count("settlements")
        let calls = Counter()

        let outcome = try await Managed.run(
            db: db,
            config: config(anchor: "state-parent", policy: .never,
                           child: "child-discarded-p2", position: 2),
            capture: capture("let a = 1\n"),
            generate: { declared in
                calls.value += 1
                try self.setLifecycle("discarded", stateID: "state-parent", at: url)
                return Managed.Generated(
                    used: [Snapshot.UsedItem.from(
                        declared: declared.entries[0], injectedAs: "context[0]")],
                    settled: try self.settled("SECRET=NORTH>EAST"),
                    nextInput: "let a = 1\n")
            })

        let (refusal, persisted) = try refused(outcome)
        XCTAssertEqual(refusal.cause, .invalidAnchor)
        XCTAssertEqual(refusal.phase, .p2,
                       "the final transaction must recheck lifecycle after G")
        XCTAssertTrue(persisted)
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(try db.count("settlements"), settlementsBefore,
                       "P2 rollback must leave no child settlement")
        XCTAssertNil(try db.executionStatePosition("child-discarded-p2"),
                     "a discarded anchor cannot acquire a child ES")
    }

    func testManagedContinuationTracksAnchorSettlementInvalidation() async throws {
        let (db, _) = try makeDatabase("managed-anchor-dependency")
        try seedParent(db)
        let parentSettlementID = try XCTUnwrap(
            try db.latestSettlementID(forStateID: "state-parent"))
        let committed = try committed(try await Managed.run(
            db: db,
            config: config(anchor: "state-parent", policy: .never, child: "child-1", position: 2),
            capture: capture("let a = 1\n"),
            generate: generate("let a = 1\n", calls: Counter())))

        let upstream = Set(try db.upstreamDependencyClosure(ofSettlement: committed.settlementID))
        XCTAssertTrue(upstream.contains(parentSettlementID),
                      "the committed result must name the exact anchor settlement it continues")
        let invalidated = try db.invalidateSettlement(parentSettlementID)
        XCTAssertTrue(invalidated.contains(committed.settlementID),
                      "invalidating the anchor must cascade to its managed continuation")
        XCTAssertEqual(try db.settlementValidity(committed.settlementID), "invalid")
    }

    func testManagedContinuationTracksUsedFileRevisionInvalidation() async throws {
        let (db, _) = try makeDatabase("managed-file-dependency")
        try seedParent(db)
        let committed = try committed(try await Managed.run(
            db: db,
            config: config(anchor: "state-parent", policy: .never, child: "child-1", position: 2),
            capture: capture("let a = 1\n"),
            generate: generate("let a = 1\n", calls: Counter())))

        let changedDigest = Snapshot.sha256Hex(Data("let a = 2\n".utf8))
        _ = try db.reindexExternalFile(
            rootID: "root-1", relativePath: "Sources/A.swift", kind: "swift",
            size: 10, modifiedAt: nil, contentDigest: changedDigest)
        let invalidated = try db.invalidateSourceFile(
            rootID: "root-1", relativePath: "Sources/A.swift")
        XCTAssertTrue(invalidated.contains(committed.settlementID),
                      "a used file revision must invalidate the managed result")
        XCTAssertEqual(try db.settlementValidity(committed.settlementID), "invalid")
    }

    func testManagedContinuationRefusesInvalidatedAnchorBeforeGeneration() async throws {
        let (db, _) = try makeDatabase("managed-invalid-anchor")
        try seedParent(db)
        let parentSettlementID = try XCTUnwrap(
            try db.latestSettlementID(forStateID: "state-parent"))
        _ = try db.invalidateSettlement(parentSettlementID)
        let settlementsBefore = try db.count("settlements")
        let calls = Counter()

        let outcome = try await Managed.run(
            db: db,
            config: config(anchor: "state-parent", policy: .allowSafeRecompute,
                           child: "child-1", position: 2),
            capture: capture("let a = 1\n"),
            generate: generate("let a = 1\n", calls: calls))

        let (refusal, auditPersisted) = try refused(outcome)
        XCTAssertEqual(refusal.cause, .invalidAnchor)
        XCTAssertEqual(refusal.phase, .p1)
        XCTAssertTrue(auditPersisted)
        XCTAssertEqual(calls.value, 0,
                       "an invalidated anchor must not reach generation, even under recompute policy")
        XCTAssertEqual(try db.count("settlements"), settlementsBefore)
        XCTAssertNil(try db.executionStatePosition("child-1"))
    }

    // MARK: - Snapshot object integrity

    func testCorruptAnchorSnapshotObjectPropagatesBeforeGeneration() async throws {
        let (db, url) = try makeDatabase("corrupt-anchor-final")
        try seedParent(db)
        _ = try committed(try await Managed.run(
            db: db,
            config: config(anchor: "state-parent", policy: .never, child: "child-1", position: 2),
            capture: capture("let a = 1\n"),
            generate: generate("let a = 1\n", calls: Counter())))
        let anchorSettlement = try XCTUnwrap(try db.latestSettlementID(forStateID: "child-1"))
        let finalID = try XCTUnwrap(
            try db.settlementInputSnapshotObjectID(settlementID: anchorSettlement))
        try corruptObject(finalID, at: url)
        let settlementsBefore = try db.count("settlements")
        let calls = Counter()

        do {
            _ = try await Managed.run(
                db: db,
                config: config(anchor: "child-1", policy: .never, child: "child-2", position: 3),
                capture: capture("let a = 1\n"),
                generate: generate("let a = 1\n", calls: calls))
            XCTFail("a corrupt anchor snapshot must not be treated as absent prior evidence")
        } catch {
            XCTAssertTrue(String(describing: error).contains("readObject"))
        }
        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(try db.count("settlements"), settlementsBefore)
        XCTAssertNil(try db.executionStatePosition("child-2"))
    }

    func testCorruptCommittedDeclaredSnapshotPropagatesInsteadOfRegenerating() async throws {
        let (db, url) = try makeDatabase("corrupt-committed-declared")
        try seedParent(db)
        let firstCalls = Counter()
        let first = try committed(try await Managed.run(
            db: db,
            config: config(anchor: "state-parent", policy: .never, child: "child-1",
                           position: 2, key: "caller-key-1"),
            capture: capture("let a = 1\n"),
            generate: generate("let a = 1\n", calls: firstCalls)))
        let final = try Snapshot.Final.decode(try db.readObject(first.finalSnapshotID))
        try corruptObject(final.declaredSnapshotID, at: url)
        let settlementsBefore = try db.count("settlements")
        let retryCalls = Counter()

        do {
            _ = try await Managed.run(
                db: db,
                config: config(anchor: "state-parent", policy: .never, child: "child-2",
                               position: 2, key: "caller-key-1"),
                capture: capture("let a = 1\n"),
                generate: generate("let a = 1\n", calls: retryCalls))
            XCTFail("a corrupt committed snapshot must not be treated as a non-comparable owner")
        } catch {
            XCTAssertTrue(String(describing: error).contains("readObject"))
        }
        XCTAssertEqual(retryCalls.value, 0)
        XCTAssertEqual(try db.count("settlements"), settlementsBefore)
        XCTAssertNil(try db.executionStatePosition("child-2"))
    }

    func testInvalidCommittedOwnerIsNotReplayedOrRegenerated() async throws {
        let (db, url) = try makeDatabase("invalid-committed-owner")
        try seedParent(db)
        let firstCalls = Counter()
        let first = try committed(try await Managed.run(
            db: db,
            config: config(anchor: "state-parent", policy: .never, child: "child-1",
                           position: 2, key: "invalid-owner-key"),
            capture: capture("let a = 1\n"),
            generate: generate("let a = 1\n", calls: firstCalls)))
        XCTAssertEqual(firstCalls.value, 1)

        try invalidateSettlement(first.settlementID, at: url)
        let settlementsBefore = try db.count("settlements")
        let retryCalls = Counter()
        do {
            _ = try await Managed.run(
                db: db,
                config: config(anchor: "state-parent", policy: .never, child: "child-2",
                               position: 2, key: "invalid-owner-key"),
                capture: capture("let a = 1\n"),
                generate: generate("let a = 1\n", calls: retryCalls))
            XCTFail("an invalidated owner settlement must never be replayed")
        } catch {
            XCTAssertTrue(String(describing: error).contains("owner settlement is invalid"))
        }
        XCTAssertEqual(retryCalls.value, 0,
                       "invalid owner evidence must fail before model generation")
        XCTAssertEqual(try db.count("settlements"), settlementsBefore)
        XCTAssertNil(try db.executionStatePosition("child-2"))
    }

    // MARK: - Idempotency

    func testSecondRunReusesTheExistingExecutionWithoutCallingTheModel() async throws {
        let (db, _) = try makeDatabase("idempotent")
        try seedParent(db)
        let calls = Counter()

        let first = try committed(try await Managed.run(
            db: db, config: config(anchor: "state-parent", policy: .never, child: "child-1", position: 2),
            capture: capture("let a = 1\n"), generate: generate("let a = 1\n", calls: calls)))

        let settlementsAfterFirst = try db.count("settlements")
        let second = try committed(try await Managed.run(
            db: db, config: config(anchor: "state-parent", policy: .never, child: "child-1", position: 2),
            capture: capture("let a = 1\n"), generate: generate("let a = 1\n", calls: calls)))

        XCTAssertTrue(second.reusedExecution)
        XCTAssertEqual(second.modelCalls, 0)
        XCTAssertEqual(second.settlementID, first.settlementID)
        XCTAssertEqual(calls.value, 1, "the model runs exactly once per fingerprint")
        XCTAssertEqual(try db.count("settlements"), settlementsAfterFirst)
        XCTAssertEqual(try db.failureAuditHistory(executionID: "exec-child-1").count, 0)
    }

    func testCallerKeyReplaysOnlyWhenTheFingerprintMatches() async throws {
        let (db, _) = try makeDatabase("caller-key")
        try seedParent(db)
        let calls = Counter()

        let first = try committed(try await Managed.run(
            db: db,
            config: config(anchor: "state-parent", policy: .never, child: "child-1",
                           position: 2, key: "caller-key-1"),
            capture: capture("let a = 1\n"), generate: generate("let a = 1\n", calls: calls)))

        let second = try committed(try await Managed.run(
            db: db,
            config: config(anchor: "state-parent", policy: .never, child: "child-2",
                           position: 2, key: "caller-key-1"),
            capture: capture("let a = 1\n"), generate: generate("let a = 1\n", calls: calls)))

        XCTAssertTrue(second.reusedExecution, "same key + same fingerprint is a replay")
        XCTAssertEqual(second.childStateID, first.childStateID)
        XCTAssertEqual(second.settlementID, first.settlementID)
        XCTAssertEqual(calls.value, 1)
        XCTAssertNil(try db.executionStatePosition("child-2"))
    }

    func testCallerKeyWithDifferentInputsConflictsInsteadOfReplaying() async throws {
        let (db, _) = try makeDatabase("caller-key-conflict")
        try seedParent(db)
        let calls = Counter()

        let first = try committed(try await Managed.run(
            db: db,
            config: config(anchor: "state-parent", policy: .never, child: "child-1",
                           position: 2, key: "caller-key-1"),
            capture: capture("let a = 1\n"), generate: generate("let a = 1\n", calls: calls)))
        let settlementsAfterFirst = try db.count("settlements")

        let outcome = try await Managed.run(
            db: db,
            config: config(anchor: "state-parent", policy: .never, child: "child-2",
                           position: 2, key: "caller-key-1"),
            capture: capture("let a = 2\n"), generate: generate("let a = 2\n", calls: calls))

        let (refusal, persisted) = try refused(outcome)
        XCTAssertEqual(refusal.cause, .idempotencyConflict)
        XCTAssertEqual(refusal.phase, .p2)
        XCTAssertTrue(persisted)
        XCTAssertEqual(calls.value, 2, "a reused key with new inputs still ran the model")
        XCTAssertEqual(try db.count("settlements"), settlementsAfterFirst,
                       "the losing attempt wrote no settlement")
        XCTAssertNil(try db.executionStatePosition("child-2"))
        XCTAssertEqual(try db.executionStateIdempotencyKey("child-1"), "caller-key-1")
        XCTAssertEqual(try db.latestSettlementID(forStateID: "child-1"), first.settlementID)

        let audit = try XCTUnwrap(db.failureAudit(executionID: "exec-child-2"))
        XCTAssertEqual(audit.modelCalls, 1)
        XCTAssertEqual(audit.settlementsWritten, 0)
    }

    func testCaptureCancellationPropagatesWithoutRefusalOrGeneration() async throws {
        let (db, _) = try makeDatabase("capture-cancelled")
        try seedParent(db)
        let settlementsBefore = try db.count("settlements")
        let calls = Counter()

        do {
            _ = try await Managed.run(
                db: db,
                config: config(anchor: "state-parent", policy: .never,
                               child: "child-cancelled", position: 2),
                capture: { _ in throw CancellationError() },
                generate: generate("let a = 1\n", calls: calls))
            XCTFail("capture cancellation must propagate to the caller")
        } catch is CancellationError {
            // Expected: cancellation is not a source-read refusal.
        }

        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(try db.count("settlements"), settlementsBefore)
        XCTAssertNil(try db.executionStatePosition("child-cancelled"))
    }
}
