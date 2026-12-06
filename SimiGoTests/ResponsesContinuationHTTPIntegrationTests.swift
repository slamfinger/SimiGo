import Foundation
import Network
import XCTest
import SQLite3
import LOCALBCore
import SimiGoRuntimeContract

@testable import SimiGo

/// Second-step, model-free HTTP INTEGRATION proof for the ES/IS continuation +
/// settlement contract. Unlike the stub-driven gate tests
/// (`ResponsesContinuationSettlementContractTests`, which hard-code a fake
/// `settle-1`) and the adapter tests (which drive the settlement closure
/// directly), every assertion here goes through the SAME real product dispatch
/// a live client hits:
///
///   real signed HTTPS POST /v1/responses (LOCALB TLS + V2 proof)
///     -> HTTPServer.route (protected-route gate)
///     -> handleResponsesNonStreaming / handleResponsesStreaming
///     -> continuationGate -> the REAL admission authority
///        (`ProducerIdentity.recoverForContinuation`, exactly the closure
///        NativeMLX wires at the HTTPServer construction site)
///     -> generateHandler  (a TEXT stand-in, no model load — this is the ONLY
///        substituted component)
///     -> settlementStep  -> the REAL settlement adapter
///        (`makeNativeMLXContinuationSettlementHandler` -> native gate +
///        authoritative SQLite atomic commit + identity-binding publication)
///     -> completed response / structured error terminal
///
/// Because admission + settlement + the authoritative SQLite are the real
/// product code, this proves what the stub tests cannot: that the `settlement_id`
/// the HTTP response reports is the SAME id the authoritative store committed in
/// this request's atomic transaction, and that a lower-layer write failure fails
/// closed end-to-end with no partial commit.
///
/// NO REAL MODEL IS STARTED and NO REAL USER STATE IS WRITTEN: the runtime never
/// loads weights (the snapshot is a disk directory whose identity is re-derived
/// without a load), and the whole class XCTSkips unless the three isolated roots
/// (`SIMIGO_HOME`, `SIMIGO_CACHE_ROOT`, `SIMIGO_STATE_GRAPH_STORE`) are injected,
/// so the authoritative store the server opens is inside the isolation root.
///
/// The LOCALB transport identity + registry + client pairing come from the
/// test-only `LOCALBAuthorizedE2E` fixture, which is independent of the model and
/// leaves production defaults untouched.
final class ResponsesContinuationHTTPIntegrationTests: XCTestCase {

    private var isolationRoot: URL!
    private var modelPath: String!
    private var host: LOCALBAuthorizedE2E.Host!
    private var allocatedPorts = Set<Int>()

    /// This target runs alongside other HTTP suites and may be sharded by
    /// XCTest. A fixed port is not a test-isolation boundary. Allocate a fresh
    /// high port per dispatch and avoid reuse within this test case.
    @MainActor
    private func nextListenerPort() -> Int {
        for _ in 0..<128 {
            let candidate = Int.random(in: 49_152...65_535)
            if allocatedPorts.insert(candidate).inserted { return candidate }
        }
        XCTFail("could not allocate a unique loopback test port")
        return Int.random(in: 49_152...65_535)
    }

    // MARK: - Generation stand-in + authority-call counters

    /// Records how many times each stage actually ran, and holds the fixed text
    /// the "generation" emits (so settlement runs over a deterministic value).
    private final class Stub: @unchecked Sendable {
        private let lock = NSLock()
        private var _generate = 0
        private var _admission = 0
        private var _settlement = 0
        private var _generateBranches: [String] = []
        private var _forkTargets: [String] = []
        nonisolated(unsafe) var text: String = ""

        func bumpGenerate(branch: String) {
            lock.withLock { _generate += 1; _generateBranches.append(branch) }
        }
        func bumpAdmission() { lock.withLock { _admission += 1 } }
        func bumpSettlement() { lock.withLock { _settlement += 1 } }
        func bumpFork(target: String) { lock.withLock { _forkTargets.append(target) } }
        var generate: Int { lock.withLock { _generate } }
        var admission: Int { lock.withLock { _admission } }
        var settlement: Int { lock.withLock { _settlement } }
        var lastGenerateBranch: String? { lock.withLock { _generateBranches.last } }
        var forkTargets: [String] { lock.withLock { _forkTargets } }
    }

    private struct Outcome {
        let status: Int
        let body: [String: Any]
        let raw: Data
        let generate: Int
        let admission: Int
        let settlement: Int
        let generateBranch: String?
        let forkTargets: [String]
    }

    // MARK: - Setup / teardown

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["SIMIGO_HOME"], !home.isEmpty,
              let graphStore = env["SIMIGO_STATE_GRAPH_STORE"], !graphStore.isEmpty,
              let cache = env["SIMIGO_CACHE_ROOT"], !cache.isEmpty,
              home.hasPrefix("/"), graphStore.hasPrefix("/"), cache.hasPrefix("/") else {
            throw XCTSkip(
                "isolated roots not injected: run through tools/make_isolated_xctestrun.py "
                + "(SIMIGO_HOME / SIMIGO_CACHE_ROOT / SIMIGO_STATE_GRAPH_STORE) so no real "
                + "model or user state is touched")
        }
        isolationRoot = URL(fileURLWithPath: (home as NSString).standardizingPath, isDirectory: true)
        // Guard the claim: the authority the server opens must live inside the isolation root.
        XCTAssertTrue(
            ManagedPaths.databaseURL.path.hasPrefix(isolationRoot.path),
            "authoritative store resolves outside the isolation root: \(ManagedPaths.databaseURL.path)")
        XCTAssertTrue(
            ExecutionStateGraphStore.defaultStoreURL().path.hasPrefix(
                (graphStore as NSString).standardizingPath),
            "reference graph resolves outside the isolated state-graph root")

        // Model-free snapshot DIRECTORY (never a weight load): identity is pure
        // disk re-derivation, so this is a legitimate stand-in for the runtime's
        // own model path on both the admission and settlement sides.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SimiGoHTTPIntegrationModelFree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"model_type":"http-integration-model-free-stand-in"}"#.utf8).write(
            to: dir.appendingPathComponent("tokenizer.adapter.json"))
        modelPath = dir.path

        // Real transport identity + registry + paired client (test-only fixture,
        // independent of the model).
        host = try LOCALBAuthorizedE2E.makeHost()
    }

    override func tearDown() {
        if let modelPath {
            try? FileManager.default.removeItem(atPath: modelPath)
        }
        host = nil
        super.tearDown()
    }

    // MARK: - Real-store helpers

    /// Stage a live, SETTLED, identity-matched ES anchor in the product's
    /// authoritative store — exactly the precondition a real continuation needs:
    /// admission reads this settlement's value back under the SAME model snapshot
    /// the runtime would present as consumer. Returns the state id to send as
    /// `previous_es_state_id`.
    @MainActor
    private func stageSettledAnchor(value: String) throws -> String {
        let store = ExecutionStateGraphStore()
        let producer = ProducerIdentity.identity(fromPath: modelPath)
        let root = try store.create()
        try store.continueState(root, input: value)
        let state = try XCTUnwrap(store.state(root.id))
        _ = try store.settleProducerResult(
            generatedText: "RESULT=\(value)",
            boundToState: state,
            producerIdentity: producer
        )
        return state.id
    }

    @MainActor
    private func freshStore() -> ExecutionStateGraphStore { ExecutionStateGraphStore() }

    @MainActor
    private func totalSettlements() throws -> Int {
        try XCTUnwrap(freshStore().esis).readSettlementReceipts().count
    }

    // MARK: - Binding instruments, scoped to the object they belong to

    /// `settlement_bindings` holds two disjoint classes, and only one of them is
    /// this contract's subject:
    ///
    /// * a UUID-keyed **answer settlement** carries its identity/constraint
    ///   bindings (`producer.model_identity`, `producer.tokenizer_identity`,
    ///   `next_input`, …). A refusal or a failed commit must add none of these.
    /// * an **IS retrieval settlement** (`is-retrieval:<demand>`) carries one
    ///   `content` row per source file a resolved demand hit — written by the
    ///   existing `linkSettlementToExternalFile` path, once per resolve. It is an
    ///   ordinary read-side side effect of information retrieval, not a
    ///   continuation settlement.
    ///
    /// Counting the table as one number substitutes a global row count for the
    /// criterion, so a refusal that wrote nothing about *its own* answer still
    /// reads as a write. The three readers below name the classes; the
    /// unattributed reader is what keeps this a narrower measurement rather than
    /// a weaker one — a binding row outside both classes is a finding, not noise.
    private func answerBindings() throws -> Int {
        try countIsolatedSQLite("""
        SELECT COUNT(*) FROM settlement_bindings
        WHERE settlement_id NOT LIKE 'is-retrieval:%'
          AND length(settlement_id) = 36;
        """)
    }

    private func retrievalBindings() throws -> Int {
        try countIsolatedSQLite("""
        SELECT COUNT(*) FROM settlement_bindings
        WHERE settlement_id LIKE 'is-retrieval:%';
        """)
    }

    private func unattributedBindings() throws -> Int {
        try countIsolatedSQLite("""
        SELECT COUNT(*) FROM settlement_bindings
        WHERE settlement_id NOT LIKE 'is-retrieval:%'
          AND length(settlement_id) <> 36;
        """)
    }

    /// Read-only scalar over the same isolated database the trigger injection
    /// already opens. The IS class is excluded from the pass/fail criterion but
    /// reported in the failure message, so its before/after difference survives
    /// as evidence instead of being reclassified as harmless.
    private func countIsolatedSQLite(_ sql: String) throws -> Int {
        var handle: OpaquePointer?
        let openRC = sqlite3_open(ManagedPaths.databaseURL.path, &handle)
        guard openRC == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw NSError(
                domain: "ResponsesContinuationHTTPIntegrationTests.SQLite",
                code: Int(openRC),
                userInfo: [NSLocalizedDescriptionKey: "could not open isolated test database"])
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 5_000)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            sqlite3_finalize(stmt)
            throw NSError(
                domain: "ResponsesContinuationHTTPIntegrationTests.SQLite",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "count prepare failed"])
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Read-only rows over the same isolated database the binding instruments
    /// already open. `NULL` is returned as the literal text so a parentless row is
    /// distinguishable from a missing one.
    private func rowsIsolatedSQLite(_ sql: String, columns: Int) throws -> [[String]] {
        var handle: OpaquePointer?
        let openRC = sqlite3_open(ManagedPaths.databaseURL.path, &handle)
        guard openRC == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw NSError(
                domain: "ResponsesContinuationHTTPIntegrationTests.SQLite",
                code: Int(openRC),
                userInfo: [NSLocalizedDescriptionKey: "could not open isolated test database"])
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 5_000)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            sqlite3_finalize(stmt)
            throw NSError(
                domain: "ResponsesContinuationHTTPIntegrationTests.SQLite",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "row query prepare failed"])
        }
        defer { sqlite3_finalize(stmt) }
        var rows: [[String]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [String] = []
            for column in 0..<Int32(columns) {
                guard let text = sqlite3_column_text(stmt, column) else {
                    row.append("NULL")
                    continue
                }
                let length = Int(sqlite3_column_bytes(stmt, column))
                row.append(String(decoding: UnsafeBufferPointer(start: text, count: length),
                                  as: UTF8.self))
            }
            rows.append(row)
        }
        return rows
    }

    // MARK: - Execution-state instrument, scoped to the lineage a row belongs to

    /// `execution_states` holds two disjoint lineages and only one is this
    /// contract's subject:
    ///
    /// * the **continuation lineage** — the anchor the client named as
    ///   `previous_es_state_id`, plus the child ES a managed settle mints for its
    ///   settlement. An admission-only request must not extend it.
    /// * the **information lineage** — every completed turn settles its own answer
    ///   into a parentless `chat-<uuid>` root state so a later identical demand can
    ///   be served with zero model calls (`settleResponsesInformationTurn` →
    ///   `settleTurn`; committed in `c68b64ba` 2026-10-27, two days after these
    ///   continuation tests were written, and written whether or not reuse reads
    ///   are enabled). It is another feature's durable record, not a continuation
    ///   child.
    ///
    /// `count("execution_states")` substitutes a global row count for the
    /// criterion, so the information lineage's own write reads as an admission
    /// write. Attributing each new row keeps this a narrower measurement rather
    /// than a weaker one: a new row outside the information lineage still fails.
    private func executionStatesByParent() throws -> [String: String] {
        var parents: [String: String] = [:]
        for row in try rowsIsolatedSQLite(
            "SELECT state_id, parent_id FROM execution_states;", columns: 2) {
            parents[row[0]] = row[1]
        }
        return parents
    }

    /// The information lineage's own rows: the parentless `chat-*` ES roots a
    /// settled turn writes for its answer. `parent_id IS NULL` is part of the
    /// definition, not the `chat-` prefix alone — this same table also holds
    /// `chat-*` rows that name an ES parent, so a prefix by itself does not
    /// identify the lineage. A path that never reaches the settle must not grow
    /// this class either: ③-A gives a completed round its own root row, and a
    /// refusal has no completed round to borrow that semantics from.
    private func informationLineageRows() throws -> Set<String> {
        try Set(rowsIsolatedSQLite(
            "SELECT state_id FROM execution_states WHERE state_id LIKE 'chat-%' AND parent_id IS NULL;",
            columns: 1).map { $0[0] })
    }

    /// Renders ES rows with their parent, so a failure names the class that grew
    /// instead of leaving a row count to be argued about.
    private func describe(_ ids: Set<String>, in states: [String: String]) -> String {
        ids.sorted().map { "\($0) parent=\(states[$0] ?? "?")" }.joined(separator: ", ")
    }

    @MainActor
    private func projectionReceiptCount(stateID: String) -> Int {
        (freshStore().document.settlements ?? []).filter { $0.stateID == stateID }.count
    }

    /// Narrowly scoped SQL against the isolated DB, used ONLY to inject a real
    /// lower-layer write fault exactly when a producer identity binding is written.
    private func executeIsolatedSQLite(_ sql: String) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open(ManagedPaths.databaseURL.path, &handle)
        guard openRC == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw NSError(
                domain: "ResponsesContinuationHTTPIntegrationTests.SQLite",
                code: Int(openRC),
                userInfo: [NSLocalizedDescriptionKey: "could not open isolated test database"])
        }
        defer { sqlite3_close(handle) }
        var message: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &message)
        if rc != SQLITE_OK {
            let detail = message.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let message { sqlite3_free(message) }
            throw NSError(
                domain: "ResponsesContinuationHTTPIntegrationTests.SQLite",
                code: Int(rc),
                userInfo: [NSLocalizedDescriptionKey: detail])
        }
        if let message { sqlite3_free(message) }
    }

    // MARK: - Server construction (real product wiring, text-only generation)

    private func makeServer(
        port: Int,
        stub: Stub,
        wireAdmission: Bool,
        wireSettlement: Bool,
        faultAdmissionRawError: Bool,
        forkFails: Bool = false
    ) -> HTTPServer {
        let mp = modelPath!
        var admission: ContinuationAdmissionHandler?
        if faultAdmissionRawError {
            // A raw, NON-typed error straight from the handler, proving the ROUTE
            // maps an unknown admission-stage error to 500 (never a 422 business
            // refusal). `testAdmissionInternalFaultThroughRealClosureIs500` below
            // proves the REAL production closure now preserves that distinction
            // rather than swallowing internal faults into a 422.
            admission = { _, _ in
                stub.bumpAdmission()
                throw NSError(
                    domain: "ResponsesContinuationHTTPIntegrationTests.EngineFault",
                    code: 500,
                    userInfo: [NSLocalizedDescriptionKey: "injected admission engine fault"])
            }
        } else if wireAdmission {
            // The REAL admission authority, mirroring the NativeMLX wiring.
            admission = { esStateID, acceptInvalidatedDependency in
                stub.bumpAdmission()
                let admitted = try await MainActor.run {
                    try ProducerIdentity.recoverForContinuation(
                        stateID: esStateID, modelPath: mp,
                        acceptInvalidatedDependency: acceptInvalidatedDependency)
                }
                return ContinuationAdmissionOutcome(
                    esStateID: esStateID,
                    settlementID: admitted.settlementID,
                    recoveredValue: admitted.recoveredValue,
                    verifiedBindings: admitted.verifiedBindings,
                    kvBindings: admitted.kvBindings,
                    producerBindings: admitted.producerBindings,
                    riskNotices: admitted.riskNotices)
            }
        }

        var settlement: ContinuationSettlementHandler?
        if wireSettlement {
            // The REAL production settlement adapter.
            let inner = makeNativeMLXContinuationSettlementHandler(modelPath: mp)
            settlement = { request in
                stub.bumpSettlement()
                return try await inner(request)
            }
        }

        return HTTPServer(
            port: port,
            modelId: "http-integration-test",
            generateHandler: { _, _, _, branch, _, _, _, onChunk, _, _ in
                // The ONLY substituted component: a text stand-in, no model.
                stub.bumpGenerate(branch: branch)
                onChunk(stub.text)
                return GenerationResult(text: stub.text, usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, target in
                stub.bumpFork(target: target)
                if forkFails {
                    // No live parent session in this process (e.g. after a
                    // restart): lineage cannot be forked right now. Same error
                    // the real fork path raises (NativeMLX.swift "no live
                    // source session ... cannot fork").
                    throw RuntError.generationFailed(
                        "no live source session for t/\(target); cannot fork")
                }
                return SessionCacheMetadata(
                    storageKey: "t/\(target)", modelId: "http-integration-test",
                    savedAt: Date(), history: [])
            },
            deleteBranchHandler: { _, _, _, _ in
                BranchDeletionOutcome(
                    deletedBranch: "", hadLiveSession: false,
                    hadCheckpointFile: false, generation: 1,
                    remainingLiveBranches: [],
                    remainingCheckpointBranches: [])
            },
            listBranchesHandler: { _, _ in (live: [], checkpoints: []) },
            checkHealthHandler: { true },
            continuationAdmission: admission,
            continuationSettlement: settlement
        )
    }

    /// Start a real LOCALB-TLS server on the product route, send ONE authorized
    /// request over a real socket, and stop the server. Returns the actual HTTP
    /// status + decoded body + the stage counters.
    @MainActor
    private func dispatch(
        body: [String: Any],
        emit text: String,
        wireAdmission: Bool = true,
        wireSettlement: Bool = true,
        faultAdmissionRawError: Bool = false,
        forkFails: Bool = false
    ) async throws -> Outcome {
        let stub = Stub()
        stub.text = text
        let port = nextListenerPort()
        let server = makeServer(
            port: port,
            stub: stub,
            wireAdmission: wireAdmission,
            wireSettlement: wireSettlement,
            faultAdmissionRawError: faultAdmissionRawError,
            forkFails: forkFails)
        server.configureLOCALBTransport(identity: host.identity)
        server.configureLOCALBRequestAuthorization(
            coordinator: host.coordinator,
            trustedCheckpoint: host.checkpointProvider)
        try server.start()
        try? await Task.sleep(nanoseconds: 200_000_000)  // let the listener reach ready
        defer { server.stop() }

        let payload = try JSONSerialization.data(withJSONObject: body)
        var lastError: Error?
        var responseData: Data?
        var httpResponse: HTTPURLResponse?
        // Retry until the deadline after failure, instead of only 3 attempts.
        //
        // Before: fixed 200 ms warmup + 3 ×250 ms retries = under 1 s budget. On CI
        // that budget gets eaten: run 1790's testContinuationSurvivesUnforkableChildBranch
        // got ECONNREFUSED (error code 61) all three times, reporting "authorized request never
        // reached the server". How long the listener takes to be ready is a runtime reading, not
        // a constant to fix in advance. Raise the cap to 10 s: the normal path connects
        // on the first try (0.68 s measured here, same order as 0.71 s before),
        //
        // Keep the 200 ms warmup: removing it is worse — measured first connect hangs about
        // 10 s before the listener accepts (same case 0.71 s → 10.1 s), trading a race for another.
        let deadline = ContinuousClock.now + .seconds(10)
        while httpResponse == nil {
            do {
                let result = try await LOCALBAuthorizedE2E.send(
                    host: host, port: port, method: "POST",
                    path: "/v1/responses",
                    contentType: "application/json", body: payload)
                responseData = result.0
                httpResponse = result.1
            } catch let error as URLError
            where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
                lastError = error
                guard ContinuousClock.now < deadline else { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        let sent = try XCTUnwrap(httpResponse, "authorized request never reached the server: \(String(describing: lastError))")
        let data = responseData ?? Data()
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return Outcome(
            status: sent.statusCode,
            body: json,
            raw: data,
            generate: stub.generate,
            admission: stub.admission,
            settlement: stub.settlement,
            generateBranch: stub.lastGenerateBranch,
            forkTargets: stub.forkTargets)
    }

    private func baseJSON(_ extra: [String: Any] = [:]) -> [String: Any] {
        var json: [String: Any] = [
            "model": "http-integration-test",
            "input": "continue",
        ]
        for (k, v) in extra { json[k] = v }
        return json
    }

    private func errorInfo(_ o: Outcome) -> [String: Any]? { o.body["error"] as? [String: Any] }
    private func errorKind(_ o: Outcome) -> String? { errorInfo(o)?["error_kind"] as? String }
    private func reasonCode(_ o: Outcome) -> String? { errorInfo(o)?["reason_code"] as? String }
    private func settlementPayload(_ o: Outcome) -> [String: Any]? {
        o.body["continuation_settlement"] as? [String: Any]
    }

    // MARK: - 1) Valid continuation settles over the real HTTP entry

    @MainActor
    func testValidContinuationSettlesAndReportsAuthoritativeID() async throws {
        let value = "HTTP-SETTLE-7101"
        let anchor = try stageSettledAnchor(value: value)
        let own = ProducerIdentity.identity(fromPath: modelPath)

        // The real settlement will run over the ACTUAL generated text, so the
        // stand-in must satisfy the declared result contract for this anchor.
        let o = try await dispatch(
            body: baseJSON([
                "previous_es_state_id": anchor,
                "continuation_settle": true,
            ]),
            emit: "RESULT=\(value)")

        XCTAssertEqual(o.status, 200, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(o.admission, 1, "real admission invoked once")
        XCTAssertEqual(o.generate, 1, "generation ran exactly once")
        XCTAssertEqual(o.settlement, 1, "real settlement invoked once")

        let payload = try XCTUnwrap(settlementPayload(o), "200 must carry a settlement payload")
        XCTAssertEqual(payload["identity_binding_published"] as? Bool, true)
        let responseID = try XCTUnwrap(payload["settlement_id"] as? String)
        XCTAssertFalse(responseID.isEmpty)

        // THE decisive claim: the id the HTTP response reports is a settlement
        // the AUTHORITATIVE store actually committed in this request's atomic
        // transaction, published WITH the re-derived producer identity binding.
        let bindings = try XCTUnwrap(freshStore().esis)
            .settlementBindings(settlementID: responseID)
        XCTAssertEqual(bindings[SettlementIdentityBinding.modelKey],
                       SettlementIdentityBinding.digest(own.model),
                       "the reported settlement_id must exist in the DB bound to THIS runtime identity")
        XCTAssertEqual(bindings[SettlementIdentityBinding.tokenizerKey],
                       SettlementIdentityBinding.digest(own.tokenizer))

        // The settlement belongs to a NEW child Execution State, not the anchor,
        // and the child id is returned so the next continuation can chain.
        let childID = try XCTUnwrap(payload["child_es_state_id"] as? String)
        XCTAssertNotEqual(childID, anchor, "the settlement must belong to a new child ES")
        XCTAssertEqual(projectionReceiptCount(stateID: anchor), 1,
                       "the staged parent settlement is the anchor's only receipt")
        XCTAssertEqual(projectionReceiptCount(stateID: childID), 1,
                       "THIS request's settlement projects on the child ES")
        let rows = try XCTUnwrap(freshStore().esis).readSettlementReceipts()
        XCTAssertTrue(
            rows.contains { $0.id.uuidString == responseID && $0.stateID == childID },
            "the authoritative settlement row must belong to the child ES")

        // Chainability through the real admission authority.
        let chained = try freshStore().admitContinuation(stateID: childID, consumer: own)
        XCTAssertEqual(chained.recoveredValue, value)
        XCTAssertEqual(chained.settlementID, responseID)

        // The child ES identity reached the REAL generation dispatch as its
        // execution/cache branch, forked from the request's branch.
        XCTAssertEqual(o.generateBranch, childID,
                       "generation must run under the child ES identity, not the client branch")
        XCTAssertEqual(o.forkTargets, [childID],
                       "the child branch must be forked once from the request branch")
    }

    /// A continuation whose child branch cannot be forked (no live parent
    /// session) still runs under the child ES identity and still settles: the
    /// KV lineage is cold, correctness is not. The degradation is traced, never
    /// reported as a warm reuse.
    @MainActor
    func testContinuationSurvivesUnforkableChildBranch() async throws {
        let value = "HTTP-FORKDEGRADE-7102"
        let anchor = try stageSettledAnchor(value: value)

        let o = try await dispatch(
            body: baseJSON([
                "previous_es_state_id": anchor,
                "continuation_settle": true,
            ]),
            emit: "RESULT=\(value)",
            forkFails: true)

        XCTAssertEqual(o.status, 200, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(o.forkTargets.count, 1, "a fork was attempted exactly once")
        let payload = try XCTUnwrap(settlementPayload(o))
        let childID = try XCTUnwrap(payload["child_es_state_id"] as? String)
        XCTAssertEqual(o.generateBranch, childID,
                       "a cold child branch still carries the child ES identity")
        XCTAssertEqual(o.settlement, 1, "settlement is unaffected by a cold lineage")
        XCTAssertEqual(o.generate, 1)
    }

    /// An anchor WITHOUT a settle request is admission-only: the recovered value
    /// is still injected (unchanged product semantics) but no child ES is
    /// created, so generation must stay on the client's branch instead of
    /// inventing an identity that no ES row will ever carry. The turn's own
    /// completed answer is still settled into the information lineage, which is a
    /// different feature's row and is attributed as such below rather than counted
    /// as a continuation write.
    @MainActor
    func testAdmissionWithoutSettleStaysOnTheClientBranch() async throws {
        let value = "HTTP-ADMITONLY-7103"
        let anchor = try stageSettledAnchor(value: value)
        let statesBefore = try executionStatesByParent()

        let o = try await dispatch(
            body: baseJSON([
                "previous_es_state_id": anchor,
            ]),
            emit: "plain answer, no contract")

        XCTAssertEqual(o.status, 200, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(o.admission, 1, "the real admission authority still runs")
        XCTAssertEqual(o.settlement, 0, "no settlement was requested")
        XCTAssertEqual(o.generate, 1)
        XCTAssertEqual(o.generateBranch, "main",
                       "an admission-only continuation keeps the client's branch")
        XCTAssertTrue(o.forkTargets.isEmpty,
                      "no child identity exists, so no branch may be forked")
        let statesAfter = try executionStatesByParent()
        let newStates = Set(statesAfter.keys).subtracting(statesBefore.keys)
        XCTAssertEqual(newStates.filter { statesAfter[$0] == anchor }, [],
                       "admission alone must not create an ES child of the anchor; new rows: "
                           + describe(newStates, in: statesAfter))
        XCTAssertEqual(newStates.count, 1,
                       "the only ES write this turn may make is its own settled answer; new rows: "
                           + describe(newStates, in: statesAfter))
        XCTAssertTrue(newStates.allSatisfy { $0.hasPrefix("chat-") && statesAfter[$0] == "NULL" },
                      "a new row that is not a parentless information-lineage root is unattributed: "
                          + describe(newStates, in: statesAfter))
    }

    /// THE decisive regression for the gap this slice closes, driven end-to-end
    /// over the real route: the parent IS settled `A`, then a real product
    /// `continueState` moves the SAME ES `nextInput` to `B`. Settlement must bind
    /// the value THIS request's admission verified (`A`), never the mutated ES
    /// field — the pre-fix gate rebuilt its bindings from `nextInput` and would
    /// have accepted `B` while refusing `A`.
    @MainActor
    func testContinuationBindsAdmittedValueNotMutatedESState() async throws {
        let anchor = try stageSettledAnchor(value: "A")
        let own = ProducerIdentity.identity(fromPath: modelPath)

        // Durable product mutation of the same ES: nextInput A -> B.
        let mutator = freshStore()
        let parent = try XCTUnwrap(mutator.state(anchor))
        _ = try mutator.continueState(parent, input: "B")
        XCTAssertEqual(freshStore().state(anchor)?.nextInput, "B",
                       "precondition: the authoritative ES field disagrees with the IS")

        // 1) The output matching the ADMITTED value is accepted.
        let accepted = try await dispatch(
            body: baseJSON([
                "previous_es_state_id": anchor,
                "continuation_settle": true,
            ]),
            emit: "RESULT=A")

        XCTAssertEqual(accepted.status, 200,
                       String(decoding: accepted.raw, as: UTF8.self))
        XCTAssertEqual(accepted.settlement, 1)
        let payload = try XCTUnwrap(settlementPayload(accepted))
        let childID = try XCTUnwrap(payload["child_es_state_id"] as? String)
        let settled = try freshStore().admitContinuation(stateID: childID, consumer: own)
        XCTAssertEqual(settled.recoveredValue, "A",
                       "the child settlement must carry the ADMITTED value, not the mutated ES field")

        // 2) The output matching the MUTATED ES field is refused, with no write.
        let settlementsBefore = try totalSettlements()
        let answerBindingsBefore = try answerBindings()
        let retrievalBindingsBefore = try retrievalBindings()
        let statesBefore = try executionStatesByParent()
        let infoRootsBefore = try informationLineageRows()
        XCTAssertEqual(try unattributedBindings(), 0,
                       "every binding row must belong to a named class before the request")

        let refused = try await dispatch(
            body: baseJSON([
                "previous_es_state_id": anchor,
                "continuation_settle": true,
            ]),
            emit: "RESULT=B")

        XCTAssertEqual(refused.status, 422, String(decoding: refused.raw, as: UTF8.self))
        XCTAssertEqual(errorKind(refused), "NATIVE_RESULT_CONTRACT_REJECTED")
        XCTAssertNil(settlementPayload(refused), "a refused contract yields no settlement")
        let answerBindingsAfter = try answerBindings()
        let retrievalBindingsAfter = try retrievalBindings()
        XCTAssertEqual(try totalSettlements(), settlementsBefore,
                       "a refusal must add no settlement row")
        XCTAssertEqual(
            answerBindingsAfter, answerBindingsBefore,
            "a refusal must add no binding under an answer settlement. "
                + "IS retrieval content bindings (read-side side effect, kept as evidence, "
                + "not part of this criterion): before=\(retrievalBindingsBefore) "
                + "after=\(retrievalBindingsAfter)")
        XCTAssertEqual(try unattributedBindings(), 0,
                       "a refused continuation must not leave a binding row outside the two classes")
        // This request returned 422 before any settle: it has no completed-round
        // semantics to borrow, so no ES row of ANY lineage may appear — not only
        // no child of the anchor.
        let statesAfter = try executionStatesByParent()
        let newStates = Set(statesAfter.keys).subtracting(statesBefore.keys)
        XCTAssertEqual(newStates.filter { statesAfter[$0] == anchor }, [],
                       "a refusal must add no ES child of the anchor; new rows: "
                           + describe(newStates, in: statesAfter))
        XCTAssertEqual(try informationLineageRows(), infoRootsBefore,
                       "a refusal must add no information-lineage root: this turn never "
                           + "settled an answer, so it may not borrow the completed-round write")
        XCTAssertEqual(newStates, [],
                       "a refusal writes nothing: no ES row of any lineage may appear; new rows: "
                           + describe(newStates, in: statesAfter))
    }

    // MARK: - 2) Legacy request keeps the original contract untouched

    @MainActor
    func testLegacyRequestKeepsOriginalContract() async throws {
        // Requests without a session all land in one default session, and `baseJSON()`'s input is
        // the constant `continue`; the plain case that ran first already settled "continue" in this
        // session, so this one would be reused as an exact repeat (generate=0), not testing legacy.
        // It must prove "plain request without continuation fields still generates" — a fresh case.
        let o = try await dispatch(
            body: baseJSON(["input": "continue-\(UUID().uuidString)"]),
            emit: "just a normal answer")

        XCTAssertEqual(o.status, 200, String(decoding: o.raw, as: UTF8.self))
        XCTAssertNotNil(o.body["output"], "legacy Responses shape preserved")
        // No new continuation keys leak into a non-opt-in response.
        XCTAssertNil(o.body["continuation_settlement"],
                     "a request that never opts in must gain no settlement payload")
        XCTAssertNil(errorInfo(o))
        // No authority touched; ordinary generation still runs exactly once,
        // under the client's own branch (no continuation identity, no fork).
        XCTAssertEqual(o.admission, 0)
        XCTAssertEqual(o.settlement, 0)
        XCTAssertEqual(o.generate, 1)
        XCTAssertEqual(o.generateBranch, "main")
        XCTAssertTrue(o.forkTargets.isEmpty,
                      "a plain chat request must not fork any branch")
    }

    // MARK: - 3) Settlement asked WITHOUT an anchor -> 400, no generation

    @MainActor
    func testSettlementWithoutAnchorFailsClosed400() async throws {
        let o = try await dispatch(
            body: baseJSON(["continuation_settle": true]),
            emit: "RESULT=unused")

        XCTAssertEqual(o.status, 400)
        XCTAssertEqual(errorKind(o), "SETTLEMENT_WITHOUT_ANCHOR")
        XCTAssertEqual(o.generate, 0, "must fail closed before generation")
        XCTAssertEqual(o.admission, 0)
        XCTAssertEqual(o.settlement, 0)
    }

    // MARK: - 4) Settlement authority NOT wired -> 503 before admission and generation

    @MainActor
    func testMissingSettlementAuthorityFailsClosed503BeforeAdmission() async throws {
        let anchor = try stageSettledAnchor(value: "HTTP-NOSTL-7104")
        let o = try await dispatch(
            body: baseJSON([
                "previous_es_state_id": anchor,
                "continuation_settle": true,
            ]),
            emit: "RESULT=HTTP-NOSTL-7104",
            wireSettlement: false)

        XCTAssertEqual(o.status, 503)
        XCTAssertEqual(errorKind(o), "SETTLEMENT_AUTHORITY_UNAVAILABLE")
        XCTAssertEqual(o.admission, 0, "missing settlement authority must not even reach admission")
        XCTAssertEqual(o.generate, 0)
    }

    // MARK: - 5) Admission authority NOT wired -> 503, no generation

    @MainActor
    func testMissingAdmissionAuthorityFailsClosed503() async throws {
        let anchor = try stageSettledAnchor(value: "HTTP-NOADM-7105")
        let o = try await dispatch(
            body: baseJSON(["previous_es_state_id": anchor]),
            emit: "anything",
            wireAdmission: false)

        XCTAssertEqual(o.status, 503)
        XCTAssertEqual(errorKind(o), "ADMISSION_AUTHORITY_UNAVAILABLE")
        XCTAssertEqual(o.generate, 0, "an unwired continuation must fail closed, never fall back")
    }

    // MARK: - 6) Real admission refuses an un-settleable anchor -> 422, no generation

    @MainActor
    func testAdmissionRefusalIs422NotSilentFallback() async throws {
        // A phantom anchor: real recoverForContinuation -> admitContinuation
        // refuses (no settled, identity-verifiable IS record) as a typed refusal.
        let ghost = "es-state-no-such-anchor-\(UUID().uuidString)"
        let o = try await dispatch(
            body: baseJSON([
                "previous_es_state_id": ghost,
                "continuation_settle": true,
            ]),
            emit: "RESULT=ghost")

        XCTAssertEqual(o.status, 422)
        XCTAssertEqual(errorKind(o), "INPUT_ADMISSION_REFUSED")
        XCTAssertEqual(o.generate, 0, "a real admission refusal is terminal, not a fallback to generation")
        XCTAssertEqual(o.settlement, 0)
    }

    // MARK: - 7) Blank anchor -> 422 invalid_anchor BEFORE the authority

    @MainActor
    func testBlankAnchorFailsClosed422InvalidAnchor() async throws {
        let o = try await dispatch(
            body: baseJSON(["previous_es_state_id": "   "]),
            emit: "anything")

        XCTAssertEqual(o.status, 422)
        XCTAssertEqual(errorKind(o), "INPUT_ADMISSION_REFUSED")
        XCTAssertEqual(reasonCode(o), "invalid_anchor")
        XCTAssertEqual(o.admission, 0, "blank anchor must fail closed before the authority")
        XCTAssertEqual(o.generate, 0)
    }

    // MARK: - 8) Admission engine fault (raw, non-typed) -> 500, never 422

    @MainActor
    func testAdmissionEngineFaultMapsTo500() async throws {
        let anchor = try stageSettledAnchor(value: "HTTP-ADMF-7108")
        let o = try await dispatch(
            body: baseJSON(["previous_es_state_id": anchor, "continuation_settle": true]),
            emit: "RESULT=HTTP-ADMF-7108",
            faultAdmissionRawError: true)

        XCTAssertEqual(o.status, 500, "an unknown admission error must not masquerade as a refusal")
        XCTAssertEqual(errorKind(o), "ADMISSION_ENGINE_ERROR")
        XCTAssertNotEqual(errorKind(o), "INPUT_ADMISSION_REFUSED")
        XCTAssertEqual(o.generate, 0)
    }

    // MARK: - 9) Native result-contract rejection -> 422, no settlement written

    @MainActor
    func testNativeContractRejectionIs422AndWritesNothing() async throws {
        let anchor = try stageSettledAnchor(value: "HTTP-CONTRACT-7109")
        let settlementsBefore = try totalSettlements()
        let answerBindingsBefore = try answerBindings()
        let retrievalBindingsBefore = try retrievalBindings()
        let statesBefore = try executionStatesByParent()
        let infoRootsBefore = try informationLineageRows()
        XCTAssertEqual(try unattributedBindings(), 0,
                       "every binding row must belong to a named class before the request")

        // Admission recovers the anchor's value; generation returns text that
        // VIOLATES the declared contract, so only the later settlement refuses.
        let o = try await dispatch(
            body: baseJSON([
                "previous_es_state_id": anchor,
                "continuation_settle": true,
            ]),
            emit: "NOISE-OFF-CONTRACT")

        XCTAssertEqual(o.status, 422, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(errorKind(o), "NATIVE_RESULT_CONTRACT_REJECTED")
        XCTAssertNotEqual(errorKind(o), "INPUT_ADMISSION_REFUSED",
                          "post-generation contract rejection is its own class")
        XCTAssertNil(settlementPayload(o), "a refused contract never yields a settlement payload")
        XCTAssertEqual(o.generate, 1, "generation ran; only the later contract refused")
        XCTAssertEqual(o.settlement, 1, "the real settlement authority ran once and refused")
        // The native gate throws BEFORE any store write: nothing was committed.
        let answerBindingsAfter = try answerBindings()
        let retrievalBindingsAfter = try retrievalBindings()
        XCTAssertEqual(try totalSettlements(), settlementsBefore,
                       "a contract rejection must add no settlement row")
        XCTAssertEqual(
            answerBindingsAfter, answerBindingsBefore,
            "a contract rejection must add no binding under an answer settlement. "
                + "IS retrieval content bindings (read-side side effect, kept as evidence, "
                + "not part of this criterion): before=\(retrievalBindingsBefore) "
                + "after=\(retrievalBindingsAfter)")
        XCTAssertEqual(try unattributedBindings(), 0,
                       "a rejected continuation must not leave a binding row outside the two classes")
        // The native gate threw before the settle transaction, so the contract is
        // "writes NOTHING": checked per lineage — no child of the anchor, no
        // information-lineage root, no other row — instead of one table count.
        let statesAfter = try executionStatesByParent()
        let newStates = Set(statesAfter.keys).subtracting(statesBefore.keys)
        XCTAssertEqual(newStates.filter { statesAfter[$0] == anchor }, [],
                       "a contract rejection must add no ES child of the anchor; new rows: "
                           + describe(newStates, in: statesAfter))
        XCTAssertEqual(try informationLineageRows(), infoRootsBefore,
                       "a contract rejection must add no information-lineage root: nothing "
                           + "was settled, so no completed-round row is owed to this turn")
        XCTAssertEqual(newStates, [],
                       "a contract rejection must add no ES row of any lineage; new rows: "
                           + describe(newStates, in: statesAfter))
    }

    // MARK: - 10) Settlement / identity-binding write failure -> 500, no partial commit

    @MainActor
    func testSettlementWriteFailureIs500WithNoPartialCommit() async throws {
        let value = "HTTP-ATOMIC-7110"
        let anchor = try stageSettledAnchor(value: value)
        let settlementsBefore = try totalSettlements()
        let answerBindingsBefore = try answerBindings()
        let retrievalBindingsBefore = try retrievalBindings()
        let statesBefore = try executionStatesByParent()
        let infoRootsBefore = try informationLineageRows()
        let projectionBefore = projectionReceiptCount(stateID: anchor)

        let trigger = "fail_http_identity_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        try executeIsolatedSQLite("""
        CREATE TRIGGER \(trigger)
        BEFORE INSERT ON settlement_bindings
        WHEN NEW.name = 'producer.model_identity'
        BEGIN
            SELECT RAISE(ABORT, 'injected producer identity write failure');
        END;
        """)
        defer { try? executeIsolatedSQLite("DROP TRIGGER IF EXISTS \(trigger)") }

        let o = try await dispatch(
            body: baseJSON([
                "previous_es_state_id": anchor,
                "continuation_settle": true,
            ]),
            emit: "RESULT=\(value)")

        XCTAssertEqual(o.status, 500, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(errorKind(o), "SETTLEMENT_ENGINE_ERROR")
        XCTAssertNil(settlementPayload(o), "a failed settlement must never return a success payload")
        XCTAssertEqual(o.generate, 1, "generation happened; only the authoritative write failed")

        // Nothing partial survived: settlement rows, binding rows and the in-memory
        // projection are all unchanged from before the request.
        let answerBindingsAfter = try answerBindings()
        let retrievalBindingsAfter = try retrievalBindings()
        XCTAssertEqual(try totalSettlements(), settlementsBefore,
                       "settlement insert must roll back when the identity insert fails")
        XCTAssertEqual(
            answerBindingsAfter, answerBindingsBefore,
            "identity + constraint bindings must all roll back with the settlement. "
                + "IS retrieval content bindings (unrelated write path, kept as evidence): "
                + "before=\(retrievalBindingsBefore) after=\(retrievalBindingsAfter)")
        XCTAssertEqual(try unattributedBindings(), 0,
                       "a failed commit must not leave a binding row outside the two classes")
        XCTAssertEqual(projectionReceiptCount(stateID: anchor), projectionBefore,
                       "the graph projection must not gain a receipt before commit")
        // The injected abort fires inside the settle transaction, so the child ES
        // insert must roll back with it. Checked by lineage: no child of this
        // anchor, no information-lineage root, no row of any other class.
        let statesAfter = try executionStatesByParent()
        let newRows = Set(statesAfter.keys).subtracting(statesBefore.keys)
        XCTAssertEqual(newRows.filter { statesAfter[$0] == anchor }, [],
                       "the child ES insert must roll back with the settlement: no orphan "
                           + "child of the anchor; new rows: " + describe(newRows, in: statesAfter))
        XCTAssertEqual(try informationLineageRows(), infoRootsBefore,
                       "a failed commit must add no information-lineage root: nothing settled")
        XCTAssertEqual(newRows, [],
                       "a failed commit must add no ES row of any lineage; new rows: "
                           + describe(newRows, in: statesAfter))
    }

    // MARK: - 11) Anchored stream admission must finish before SSE headers

    /// An invalid ES/IS anchor is a transport-level 422, not an error event
    /// appended after the stream has already committed HTTP 200.
    @MainActor
    func testStreamingAdmissionRefusalIs422BeforeSSEHeaders() async throws {
        let ghost = "es-stream-no-such-anchor-\(UUID().uuidString)"
        let o = try await dispatch(
            body: baseJSON([
                "stream": true,
                "previous_es_state_id": ghost,
            ]),
            emit: "must-not-generate")

        XCTAssertEqual(o.status, 422, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(errorKind(o), "INPUT_ADMISSION_REFUSED")
        XCTAssertEqual(o.admission, 1, "the real admission authority must run once")
        XCTAssertEqual(o.generate, 0, "a refused stream must not reach generation")
        XCTAssertEqual(o.settlement, 0)
    }

    /// Missing admission wiring must also be refused before the SSE 200 head.
    @MainActor
    func testStreamingMissingAdmissionAuthorityFails503BeforeSSEHeaders() async throws {
        let o = try await dispatch(
            body: baseJSON([
                "stream": true,
                "previous_es_state_id": "es-stream-authority-unwired",
            ]),
            emit: "must-not-generate",
            wireAdmission: false)

        XCTAssertEqual(o.status, 503, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(errorKind(o), "ADMISSION_AUTHORITY_UNAVAILABLE")
        XCTAssertEqual(o.admission, 0)
        XCTAssertEqual(o.generate, 0)
        XCTAssertEqual(o.settlement, 0)
    }

    /// Unknown admission-engine failures retain their 500 classification on
    /// the stream path; they must never be converted into a post-200 SSE error.
    @MainActor
    func testStreamingAdmissionEngineFaultMaps500BeforeSSEHeaders() async throws {
        let o = try await dispatch(
            body: baseJSON([
                "stream": true,
                "previous_es_state_id": "es-stream-injected-engine-fault",
            ]),
            emit: "must-not-generate",
            wireAdmission: false,
            faultAdmissionRawError: true)

        XCTAssertEqual(o.status, 500, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(errorKind(o), "ADMISSION_ENGINE_ERROR")
        XCTAssertEqual(o.admission, 1)
        XCTAssertEqual(o.generate, 0)
        XCTAssertEqual(o.settlement, 0)
    }

    /// A valid anchored stream still follows the normal SSE generation path
    /// after its admission has been hoisted ahead of the response head.
    @MainActor
    func testStreamingValidAnchorAdmitsAndGenerates() async throws {
        let value = "HTTP-STREAM-VALID-\(UUID().uuidString)"
        let anchor = try stageSettledAnchor(value: value)
        let o = try await dispatch(
            body: baseJSON([
                "stream": true,
                "input": "stream-valid-\(UUID().uuidString)",
                "previous_es_state_id": anchor,
            ]),
            emit: "streamed-valid-continuation")

        XCTAssertEqual(o.status, 200, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(o.admission, 1)
        XCTAssertEqual(o.generate, 1)
        XCTAssertEqual(o.settlement, 0)
    }

    // MARK: - 12) Stream + settle -> HTTP 501 at the TRANSPORT level (fix A)

    /// Contract fix A regression: a streaming Responses request that asks for
    /// post-generation settlement must be refused with HTTP 501 on the STATUS
    /// LINE — before the SSE `200` header is committed — never as a `200` that
    /// carries a mid-stream `501`. It refuses before generation, before the
    /// admission authority, and never produces a settlement.
    @MainActor
    func testStreamWithSettleIsRejected501BeforeSSEHeaders() async throws {
        let value = "HTTP-STREAM-7111"
        let anchor = try stageSettledAnchor(value: value)

        let o = try await dispatch(
            body: baseJSON([
                "model": "http-integration-test",
                "input": "continue",
                "stream": true,
                "previous_es_state_id": anchor,
                "continuation_settle": true,
            ]),
            emit: "RESULT=\(value)")

        // The decisive transport-level claim: the STATUS LINE is 501, not 200.
        XCTAssertEqual(o.status, 501, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(errorKind(o), "SETTLEMENT_UNSUPPORTED_ON_STREAM")
        // A structured JSON error terminal — NOT a committed SSE body.
        XCTAssertNotNil(errorInfo(o), "501 must carry the structured error object")
        XCTAssertNil(o.body["output"], "no completed response body on the rejected stream")
        XCTAssertNil(settlementPayload(o),
                     "stream + settle must never silently produce a settlement")
        // Fail-closed ordering: rejected before the authority and before generation.
        XCTAssertEqual(o.admission, 0, "the unsupported combination is refused before admission")
        XCTAssertEqual(o.generate, 0, "settle-on-stream refuses before generation")
        XCTAssertEqual(o.settlement, 0, "the settlement authority must not run on the stream path")
    }

    // MARK: - 13) Real admission closure internal fault -> 500, never 422 (fix B)

    /// Contract fix B regression, driven through the SAME closure NativeMLX wires
    /// (not a stub). When the authoritative store itself faults — SQLite cannot
    /// open its database file, so `ensureESIS()` fails, `admitContinuation` throws
    /// `ExecutionGraphError.storeUnavailable`, a NON-`ISAdmission.Refusal`
    /// error — the real `recoverForContinuation` must surface it so the route
    /// returns 500 ADMISSION_ENGINE_ERROR. The pre-fix behaviour swallowed it into
    /// a 422 INPUT_ADMISSION_REFUSED. Contrast test 8 (route mapping via an
    /// injected stub) and test 6 (a genuine semantic refusal still 422).
    @MainActor
    func testAdmissionInternalFaultThroughRealClosureIs500() async throws {
        let dbURL = ManagedPaths.databaseURL
        // Make the authority genuinely UNOPENABLE. A short garbage file is NOT
        // enough: an existing WAL/SHM pair lets SQLite rebuild a valid image and
        // admission then returns a legitimate empty-store refusal (422). Occupy
        // the database path with a DIRECTORY (after clearing every sidecar) so
        // `sqlite3_open_v2` fails with SQLITE_CANTOPEN regardless of WAL state.
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
        }
        try FileManager.default.createDirectory(at: dbURL, withIntermediateDirectories: true)
        // Restore isolation for sibling tests: drop the directory + sidecars so
        // the next store open recreates a clean database (an absent path yields a
        // valid empty store — i.e. a 422 noSettlement, the neighbour distinction).
        defer {
            for suffix in ["", "-wal", "-shm", "-journal"] {
                try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
            }
        }

        let o = try await dispatch(
            body: baseJSON([
                "previous_es_state_id": "es-anchor-irrelevant",
                "continuation_settle": true,
            ]),
            emit: "RESULT=never-generated")

        XCTAssertEqual(o.status, 500, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(errorKind(o), "ADMISSION_ENGINE_ERROR",
                       "a real store fault must not masquerade as a 422 business refusal")
        XCTAssertNotEqual(errorKind(o), "INPUT_ADMISSION_REFUSED")
        XCTAssertEqual(o.generate, 0, "an admission fault must fail closed before generation")
        XCTAssertEqual(o.settlement, 0)
    }
}
