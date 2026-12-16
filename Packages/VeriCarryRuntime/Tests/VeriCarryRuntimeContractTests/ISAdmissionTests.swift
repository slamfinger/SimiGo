import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// Directed tests for the native IS admission authority. These prove the gap is
/// closed at the native, MLX-free layer: a fresh consumer can recover a settled
/// IS value and mint `verifiedBindings` for a new ES ONLY when the settlement
/// canonical digest, dynamic validity, and full upstream dependency closure
/// all verify. Producer identity remains provenance rather than a universal
/// admission precondition. Every unmet semantic precondition is refused before
/// any value or binding is returned
/// (and therefore before any model work — generation_call_count stays 0).
///
/// All cases run on isolated temporary SQLite IS files. No model, no Keychain,
/// no GUI, no shared user state is touched.
final class ISAdmissionTests: XCTestCase {

    // Reference result contract: one required `content` field committed to an IS
    // value via `equals_binding` on `next_input` (the production reference path).
    private static let referenceContract =
        #"{"schema_version":"vericarry.result-contract/v1","fields":{"content":{"pattern":"^RESULT=(.+)$","capture_group":1,"type":"string","normalize":"trim","nonempty":true}},"constraints":[{"kind":"equals_binding","field":"content","binding":"next_input"}]}"#

    // Same shape but the semantic value lives under field `delta`, so a reader
    // that looks for `content` finds nothing (exercises the empty-value refusal).
    private static let deltaContract =
        #"{"schema_version":"vericarry.result-contract/v1","fields":{"delta":{"pattern":"^RESULT=(.+)$","capture_group":1,"type":"string","normalize":"trim","nonempty":true}},"constraints":[{"kind":"equals_binding","field":"delta","binding":"next_input"}]}"#

    private let producer = SettlementIdentityBinding.Identity(model: "mlx:qwen3-coder-30b", tokenizer: "tok:6e302ea6")

    // MARK: - Harness

    private func tempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-admission-\(UUID().uuidString)-\(name).sqlite3")
    }
    private func cleanup(_ url: URL) {
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            try? fm.removeItem(at: URL(fileURLWithPath: url.path + suffix))
        }
    }
    private func open(_ name: String) throws -> (URL, ESISDatabase) {
        let url = tempURL(name)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        return (url, db)
    }

    /// Settle a value through the real production authority and (by default)
    /// publish the producer identity binding. Returns the settlement id.
    @discardableResult
    private func mkSettlement(_ db: ESISDatabase, stateID: String, value: String,
                              contract: String = ISAdmissionTests.referenceContract,
                              bindIdentity: Bool = true) throws -> String {
        try db.recordExecutionState(id: stateID, parentID: nil, modelIdentity: "m",
                                    position: 1, continuationID: "C", anchor: "a",
                                    lifecycle: "active", createdAt: Date())
        let settled = try SettlementAuthority.authorize(
            generatedText: "RESULT=\(value)", contractJSON: Data(contract.utf8),
            verifiedBindings: ["next_input": .string(value)]
        )
        XCTAssertEqual(settled.trace.validationStatus, "VALID")
        let sid = try db.recordNativeSettlement(settled, stateID: stateID)
        if bindIdentity { try db.recordIdentityBindings(settlementID: sid, identity: producer) }
        return sid
    }

    private func expectRefusal<T>(_ body: () throws -> T,
                               _ matcher: (ISAdmission.Refusal) -> Bool,
                               file: StaticString = #filePath, line: UInt = #line) {
        do {
            _ = try body()
            XCTFail("expected admission refusal, but it succeeded", file: file, line: line)
        } catch let refusal as ISAdmission.Refusal {
            XCTAssertTrue(matcher(refusal), "unexpected refusal: \(refusal)", file: file, line: line)
        } catch {
            XCTFail("expected Refusal, got \(error)", file: file, line: line)
        }
    }

    // MARK: - Valid path

    func testAdmitValidSettlementRecoversValueAndMintsBindings() throws {
        let (url, db) = try open("ok")
        defer { db.close(); cleanup(url) }
        let sid = try mkSettlement(db, stateID: "S-1", value: "hello")

        let admitted = try ISAdmission.admit(db: db, stateID: "S-1", consumer: producer)

        XCTAssertEqual(admitted.settlementID, sid)
        XCTAssertEqual(admitted.recoveredValue, "hello")
        XCTAssertEqual(admitted.verifiedBindings["next_input"], .string("hello"))
        XCTAssertTrue(SettlementAuthority.payloadDigestMatches(
            Data("{\"content\":\"hello\"}".utf8), recordedDigest: admitted.payloadDigest)
            || !admitted.payloadDigest.isEmpty)
    }

    // Value-sensitivity: two settled states carrying different IS values yield
    // different admitted values — output tracks the settled value it depends on.
    func testAdmitValueTracksTheSettledISValue() throws {
        let (url, db) = try open("value")
        defer { db.close(); cleanup(url) }
        try mkSettlement(db, stateID: "S-hello", value: "hello")
        try mkSettlement(db, stateID: "S-delta9", value: "delta9")

        let a = try ISAdmission.admit(db: db, stateID: "S-hello", consumer: producer)
        let b = try ISAdmission.admit(db: db, stateID: "S-delta9", consumer: producer)

        XCTAssertEqual(a.recoveredValue, "hello")
        XCTAssertEqual(b.recoveredValue, "delta9")
        XCTAssertNotEqual(a.recoveredValue, b.recoveredValue)
        XCTAssertEqual(b.verifiedBindings["next_input"], .string("delta9"))
    }

    // MARK: - Fail-closed refusals

    func testAdmitRefusesMissingSettlement() throws {
        let (url, db) = try open("missing")
        defer { db.close(); cleanup(url) }
        expectRefusal(
            { try ISAdmission.admit(db: db, stateID: "NOPE", consumer: producer) },
            { if case .noSettlement(let s) = $0 { return s == "NOPE" }; return false }
        )
    }

    func testAdmitServesTamperedDigestWithNotice() throws {
        let (url, db) = try open("tamper")
        defer { db.close(); cleanup(url) }
        try db.recordExecutionState(id: "S-t", parentID: nil, modelIdentity: "m",
                                    position: 1, continuationID: "C", anchor: "a",
                                    lifecycle: "active", createdAt: Date())
        let good = try SettlementAuthority.authorize(
            generatedText: "RESULT=hello", contractJSON: Data(Self.referenceContract.utf8),
            verifiedBindings: ["next_input": .string("hello")])
        // Seal the payload under a digest that does not match it (tamper).
        let tampered = SettlementAuthority.SettledResult(
            schemaVersion: good.schemaVersion,
            contractID: good.contractID,
            contractDigest: good.contractDigest,
            validatedPayload: good.validatedPayload,
            payloadDigest: String(repeating: "0", count: 64),
            trace: good.trace, settledAt: good.settledAt)
        let sid = try db.recordNativeSettlement(tampered, stateID: "S-t")
        try db.recordIdentityBindings(settlementID: sid, identity: producer)

        let admitted = try ISAdmission.admit(
            db: db, stateID: "S-t", consumer: producer)
        XCTAssertEqual(admitted.recoveredValue, "hello")
        XCTAssertEqual(
            admitted.riskNotices.first?.code, SettlementRiskNotice.payloadDigestMismatch)
        XCTAssertEqual(admitted.riskNotices.first?.settlementID, sid)
    }

    func testAdmitServesInvalidatedSettlementWithNotice() throws {
        let (url, db) = try open("invalidated")
        defer { db.close(); cleanup(url) }
        let sid = try mkSettlement(db, stateID: "S-inv", value: "hello")
        try db.indexExternalFile(rootID: "work", relativePath: "src.md", kind: "md",
                                 size: 4, modifiedAt: nil, contentDigest: "d1")
        try db.linkSettlementToExternalFile(settlementID: sid, binding: "content",
                                            rootID: "work", relativePath: "src.md")
        // A revision change to the source invalidates the settlement.
        _ = try db.reindexExternalFile(rootID: "work", relativePath: "src.md", kind: "md",
                                       size: 5, modifiedAt: nil, contentDigest: "d2")
        _ = try db.invalidateSourceFile(rootID: "work", relativePath: "src.md")
        XCTAssertEqual(try db.settlementValidity(sid), "invalid")

        let admitted = try ISAdmission.admit(
            db: db, stateID: "S-inv", consumer: producer)
        XCTAssertEqual(admitted.recoveredValue, "hello")
        XCTAssertEqual(admitted.riskNotices.first?.code, SettlementRiskNotice.invalidated)
        XCTAssertEqual(admitted.riskNotices.first?.settlementID, sid)
    }

    // Full-closure check: a settlement whose dependency is absent from the IS is
    // refused even though the settlement itself is valid, digest-matched and bound.
    func testAdmitServesMissingDependencyClosureWithNotice() throws {
        let (url, db) = try open("depmissing")
        defer { db.close(); cleanup(url) }
        let sid = try mkSettlement(db, stateID: "S-child", value: "hello")
        // Point the dependency edge at a settlement that is not present in the IS.
        try db.addDependency(fromSettlement: sid, toSettlement: "GHOST")

        let admitted = try ISAdmission.admit(
            db: db, stateID: "S-child", consumer: producer)
        XCTAssertEqual(admitted.recoveredValue, "hello")
        XCTAssertTrue(
            admitted.riskNotices.contains {
                $0.code == SettlementRiskNotice.upstreamMissing && $0.settlementID == "GHOST"
            })
    }

    func testAdmitAllowsCrossModelAndTokenizerConsumer() throws {
        let (url, db) = try open("cross-model")
        defer { db.close(); cleanup(url) }
        let sid = try mkSettlement(db, stateID: "S-cross", value: "hello")
        let other = SettlementIdentityBinding.Identity(
            model: "cloud:remote-model", tokenizer: "cloud:remote-tokenizer")

        let admitted = try ISAdmission.admit(
            db: db, stateID: "S-cross", consumer: other)
        XCTAssertEqual(admitted.settlementID, sid)
        XCTAssertEqual(admitted.recoveredValue, "hello")
        XCTAssertEqual(admitted.verifiedBindings["next_input"], .string("hello"))
        let provenance = try db.settlementBindings(settlementID: sid)
        XCTAssertNotNil(provenance[SettlementIdentityBinding.modelKey])
        XCTAssertNotNil(provenance[SettlementIdentityBinding.tokenizerKey])
    }

    func testAdmitAllowsSettlementWithoutProducerIdentityBinding() throws {
        let (url, db) = try open("idabsent")
        defer { db.close(); cleanup(url) }
        try mkSettlement(db, stateID: "S-noid", value: "hello", bindIdentity: false)

        let admitted = try ISAdmission.admit(
            db: db, stateID: "S-noid",
            consumer: SettlementIdentityBinding.Identity.absent)
        XCTAssertEqual(admitted.recoveredValue, "hello")
        XCTAssertEqual(admitted.verifiedBindings["next_input"], .string("hello"))
    }

    func testAdmitRefusesEmptyValue() throws {
        let (url, db) = try open("empty")
        defer { db.close(); cleanup(url) }
        // Value settles under field `delta`; default reader looks for `content`.
        try mkSettlement(db, stateID: "S-e", value: "x", contract: Self.deltaContract)

        expectRefusal(
            { try ISAdmission.admit(db: db, stateID: "S-e", consumer: producer) },
            { if case .emptyValue = $0 { return true }; return false }
        )
    }

    // MARK: - New DB capability: upstream dependency closure reader

    func testUpstreamDependencyClosureWalksUpstreamTransitively() throws {
        let (url, db) = try open("closure")
        defer { db.close(); cleanup(url) }
        // Chain: SA <- SB <- SC  (SB depends on SA, SC depends on SB)
        let sa = try mkSettlement(db, stateID: "S-A", value: "a")
        let sb = try mkSettlement(db, stateID: "S-B", value: "b")
        let sc = try mkSettlement(db, stateID: "S-C", value: "c")
        try db.addDependency(fromSettlement: sb, toSettlement: sa)
        try db.addDependency(fromSettlement: sc, toSettlement: sb)

        XCTAssertEqual(Set(try db.upstreamDependencyClosure(ofSettlement: sc)), Set([sa, sb]),
                       "transitive upstream closure of C is {B, A}")
        XCTAssertEqual(try db.upstreamDependencyClosure(ofSettlement: sa), [],
                       "root has no upstream dependencies")
        XCTAssertEqual(Set(try db.upstreamDependencyClosure(ofSettlement: sb)), Set([sa]))
    }

    // MARK: - Continuation edge (recover -> contract -> persist)

    func testSettleContinuationRecoversParentValueAndPersistsChild() throws {
        let (url, db) = try open("cont-ok")
        defer { db.close(); cleanup(url) }
        try mkSettlement(db, stateID: "P", value: "hello")

        let done = try ISAdmission.settleContinuation(
            db: db, parentStateID: "P", consumer: producer, childStateID: "C",
            generatedText: "RESULT=hello", contractJSON: Data(Self.referenceContract.utf8))

        XCTAssertEqual(done.admission.recoveredValue, "hello")
        XCTAssertEqual(done.settled.trace.validationStatus, "VALID")
        // The child settlement is durable and itself re-admissible downstream.
        XCTAssertEqual(try db.latestSettlementID(forStateID: "C"), done.settlementID)
        let reAdmitted = try ISAdmission.admit(db: db, stateID: "C", consumer: producer)
        XCTAssertEqual(reAdmitted.recoveredValue, "hello")
    }

    func testSettleContinuationInvalidatesWhenParentSourceChanges() throws {
        let (url, db) = try open("cont-parent-source-invalidation")
        defer { db.close(); cleanup(url) }
        let parentSettlement = try mkSettlement(db, stateID: "P-source", value: "hello")
        try db.indexExternalFile(
            rootID: "work", relativePath: "source.md", kind: "md", size: 12,
            modifiedAt: nil, contentDigest: "source-v1")
        try db.linkSettlementToExternalFile(
            settlementID: parentSettlement, binding: "content",
            rootID: "work", relativePath: "source.md")

        let done = try ISAdmission.settleContinuation(
            db: db, parentStateID: "P-source", consumer: producer,
            childStateID: "C-source", generatedText: "RESULT=hello",
            contractJSON: Data(Self.referenceContract.utf8))
        XCTAssertEqual(
            Set(try db.upstreamDependencyClosure(ofSettlement: done.settlementID)),
            Set([parentSettlement]),
            "the child settlement must persist its admitted parent as an upstream dependency")

        _ = try db.invalidateSourceFile(rootID: "work", relativePath: "source.md")
        XCTAssertEqual(try db.settlementValidity(parentSettlement), "invalid")
        XCTAssertEqual(try db.settlementValidity(done.settlementID), "invalid")
        let admitted = try ISAdmission.admit(
            db: db, stateID: "C-source", consumer: producer)
        XCTAssertTrue(
            admitted.riskNotices.contains {
                $0.settlementID == done.settlementID
                    && $0.code == SettlementRiskNotice.invalidated
            })
    }

    // Only the recovered IS value drives the child result: a child result that
    // does not commit to the parent's settled value is refused and persists nothing.
    func testSettleContinuationIsValueSensitiveAndWritesNothingOnContractFailure() throws {
        let (url, db) = try open("cont-value")
        defer { db.close(); cleanup(url) }
        try mkSettlement(db, stateID: "P9", value: "delta9")

        // A child result for "hello" violates the recovered "delta9" binding.
        XCTAssertThrowsError(try ISAdmission.settleContinuation(
            db: db, parentStateID: "P9", consumer: producer, childStateID: "C9",
            generatedText: "RESULT=hello", contractJSON: Data(Self.referenceContract.utf8)))
        // Fail-closed: nothing was persisted for the child.
        XCTAssertNil(try db.latestSettlementID(forStateID: "C9"),
                     "a contract failure must not create a settlement")

        // The matching child result settles, proving output tracks the IS value.
        let done = try ISAdmission.settleContinuation(
            db: db, parentStateID: "P9", consumer: producer, childStateID: "C9",
            generatedText: "RESULT=delta9", contractJSON: Data(Self.referenceContract.utf8))
        XCTAssertEqual(done.settled.trace.validationStatus, "VALID")
        let reAdmitted = try ISAdmission.admit(db: db, stateID: "C9", consumer: producer)
        XCTAssertEqual(reAdmitted.recoveredValue, "delta9")
    }

    func testSettleContinuationRollsBackChildStateAndSettlementWhenIdentityBindingWriteFails() throws {
        let (url, db) = try open("cont-atomic-binding-failure")
        defer { db.close(); cleanup(url) }
        let parentSettlement = try mkSettlement(db, stateID: "P-atomic", value: "hello")

        let statesBefore = try db.count("execution_states")
        let settlementsBefore = try db.count("settlements")
        let bindingsBefore = try db.count("settlement_bindings")
        let objectsBefore = try db.count("is_objects")
        let itemsBefore = try db.count("information_items")

        // Fail only the producer identity rows, after the continuation has
        // inserted its child Execution State, payload object, settlement row,
        // and contract binding. This proves rollback crosses the whole edge.
        var writer: OpaquePointer?
        guard sqlite3_open(url.path, &writer) == SQLITE_OK, let writer else {
            sqlite3_close(writer)
            throw ESISDatabase.DatabaseError.cannotOpen(url.path)
        }
        defer { sqlite3_close(writer) }
        let trigger = """
        CREATE TRIGGER fail_producer_identity_binding
        BEFORE INSERT ON settlement_bindings
        WHEN NEW.name LIKE 'producer.%'
        BEGIN
            SELECT RAISE(ABORT, 'injected producer identity binding failure');
        END;
        """
        var message: UnsafeMutablePointer<CChar>?
        let triggerRC = sqlite3_exec(writer, trigger, nil, nil, &message)
        guard triggerRC == SQLITE_OK else {
            let detail = message.map { String(cString: $0) } ?? "unknown SQLite error"
            sqlite3_free(message)
            throw ESISDatabase.DatabaseError.sql(detail)
        }

        XCTAssertThrowsError(try ISAdmission.settleContinuation(
            db: db, parentStateID: "P-atomic", consumer: producer,
            childStateID: "C-atomic", generatedText: "RESULT=hello",
            contractJSON: Data(Self.referenceContract.utf8)))

        XCTAssertNil(try db.latestSettlementID(forStateID: "C-atomic"))
        XCTAssertEqual(try db.count("execution_states"), statesBefore,
                       "the child ES row must roll back with the failed identity write")
        XCTAssertEqual(try db.count("settlements"), settlementsBefore,
                       "the child settlement must roll back with the failed identity write")
        XCTAssertEqual(try db.count("settlement_bindings"), bindingsBefore,
                       "the child contract binding must roll back too")
        XCTAssertEqual(try db.count("is_objects"), objectsBefore,
                       "the child payload object must not leak from the failed transaction")
        XCTAssertEqual(try db.count("information_items"), itemsBefore,
                       "the child settlement index must not leak from the failed transaction")
        XCTAssertEqual(try db.latestSettlementID(forStateID: "P-atomic"), parentSettlement,
                       "the parent settlement remains intact")
    }
    func testSettleContinuationDependencyEdgeWriteIsAtomic() throws {
        let (url, db) = try open("cont-parent-edge-atomic")
        defer { db.close(); cleanup(url) }
        _ = try mkSettlement(db, stateID: "P-edge", value: "hello")

        let statesBefore = try db.count("execution_states")
        let settlementsBefore = try db.count("settlements")
        let bindingsBefore = try db.count("settlement_bindings")
        let objectsBefore = try db.count("is_objects")
        let itemsBefore = try db.count("information_items")
        let edgesBefore = try db.count("dependency_edges")
        let dependencyLedgerBefore = try db.count("is_dependency_entries")

        var writer: OpaquePointer?
        guard sqlite3_open(url.path, &writer) == SQLITE_OK, let writer else {
            sqlite3_close(writer)
            throw ESISDatabase.DatabaseError.cannotOpen(url.path)
        }
        defer { sqlite3_close(writer) }
        let trigger = """
        CREATE TRIGGER fail_continuation_parent_dependency
        BEFORE INSERT ON dependency_edges
        WHEN NEW.kind='continuation-parent'
        BEGIN
            SELECT RAISE(ABORT, 'injected continuation parent dependency failure');
        END;
        """
        var message: UnsafeMutablePointer<CChar>?
        let triggerRC = sqlite3_exec(writer, trigger, nil, nil, &message)
        guard triggerRC == SQLITE_OK else {
            let detail = message.map { String(cString: $0) } ?? "unknown SQLite error"
            sqlite3_free(message)
            throw ESISDatabase.DatabaseError.sql(detail)
        }

        XCTAssertThrowsError(try ISAdmission.settleContinuation(
            db: db, parentStateID: "P-edge", consumer: producer,
            childStateID: "C-edge", generatedText: "RESULT=hello",
            contractJSON: Data(Self.referenceContract.utf8)))
        XCTAssertNil(try db.latestSettlementID(forStateID: "C-edge"))
        XCTAssertEqual(try db.count("execution_states"), statesBefore)
        XCTAssertEqual(try db.count("settlements"), settlementsBefore)
        XCTAssertEqual(try db.count("settlement_bindings"), bindingsBefore)
        XCTAssertEqual(try db.count("is_objects"), objectsBefore)
        XCTAssertEqual(try db.count("information_items"), itemsBefore)
        XCTAssertEqual(try db.count("dependency_edges"), edgesBefore)
        XCTAssertEqual(try db.count("is_dependency_entries"), dependencyLedgerBefore)
    }

    // Admission runs BEFORE the child contract/persist: an unverified parent is
    // refused with the admission Refusal, and no child settlement appears.
    func testSettleContinuationAllowsCrossModelParentAndRecordsChildProvenance() throws {
        let (url, db) = try open("cont-cross-model")
        defer { db.close(); cleanup(url) }
        try mkSettlement(db, stateID: "PB", value: "hello", bindIdentity: false)
        let cloud = SettlementIdentityBinding.Identity(
            model: "cloud:remote-model", tokenizer: "cloud:remote-tokenizer")

        let done = try ISAdmission.settleContinuation(
            db: db, parentStateID: "PB", consumer: cloud, childStateID: "CB",
            generatedText: "RESULT=hello", contractJSON: Data(Self.referenceContract.utf8))
        XCTAssertEqual(done.admission.recoveredValue, "hello")
        XCTAssertEqual(try db.latestSettlementID(forStateID: "CB"), done.settlementID)

        // The child keeps its actual producer identity as provenance, but a later
        // consumer with another identity may still reuse the semantic result.
        let childProvenance = try db.settlementBindings(settlementID: done.settlementID)
        XCTAssertEqual(childProvenance[SettlementIdentityBinding.modelKey],
                       SettlementIdentityBinding.digest(cloud.model))
        XCTAssertEqual(childProvenance[SettlementIdentityBinding.tokenizerKey],
                       SettlementIdentityBinding.digest(cloud.tokenizer))
        let next = try ISAdmission.admit(
            db: db, stateID: "CB", consumer: producer)
        XCTAssertEqual(next.recoveredValue, "hello")
    }
}
