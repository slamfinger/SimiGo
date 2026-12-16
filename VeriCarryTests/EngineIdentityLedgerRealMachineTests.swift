import Foundation
import XCTest
import VeriCarryRuntimeContract

@testable import VeriCarry

/// Real-machine arm of the engine identity ledger. Split from
/// `EngineIdentityLedgerTests` so the model-free class can run under the P0/P1
/// gate (which requires skipped==0): this arm is gated on a real GGUF engine
/// and skipped whenever `VERICARRY_GGUF_E2E_MODEL` / `VERICARRY_GGUF_E2E_BIN` are
/// not injected.
///
/// Runs only with the isolated roots injected (`VERICARRY_HOME`,
/// `VERICARRY_CACHE_ROOT`, `VERICARRY_STATE_GRAPH_STORE`); otherwise XCTSkip.
final class EngineIdentityLedgerRealMachineTests: XCTestCase {

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["VERICARRY_HOME"], !home.isEmpty, home.hasPrefix("/"),
            env["VERICARRY_STATE_GRAPH_STORE"]?.isEmpty == false,
            env["VERICARRY_CACHE_ROOT"]?.isEmpty == false
        else {
            throw XCTSkip(
                "isolated roots not injected: run through tools/make_isolated_xctestrun.py "
                    + "so no real user state is touched")
        }
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: EngineIdentityLedger.ledgerURL)
        super.tearDown()
    }

    private func readRows() throws -> [EngineIdentityLedger.Row] {
        let url = EngineIdentityLedger.ledgerURL
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let text = try String(contentsOf: url, encoding: .utf8)
        return try text.split(separator: "\n").filter { !$0.isEmpty }.map {
            try JSONDecoder().decode(
                EngineIdentityLedger.Row.self, from: Data($0.utf8))
        }
    }

    /// The ledger describes the binary that ACTUALLY launched. Gated on a real
    /// engine and real weights, like the other real-machine arms.
    @MainActor
    func testRealEngineLaunchWritesOneRowWhoseLibrarySetOutweighsTheEntry()
        async throws
    {
        let env = ProcessInfo.processInfo.environment
        guard let model = env["VERICARRY_GGUF_E2E_MODEL"],
            FileManager.default.fileExists(atPath: model)
        else {
            throw XCTSkip("VERICARRY_GGUF_E2E_MODEL not injected")
        }
        guard let binary = env["VERICARRY_GGUF_E2E_BIN"],
            FileManager.default.isExecutableFile(atPath: binary)
        else {
            throw XCTSkip("VERICARRY_GGUF_E2E_BIN not injected")
        }

        let before = try readRows().count

        var config = ModelConfig()
        config.ctxSize = 4096
        config.maxTokens = 128
        let backend = BackendConfig(
            name: "llama.cpp",
            customExecutable: binary,
            args: BackendConfig.llama.args,
            healthEndpoint: "/health",
            startupTimeout: 600,
            kind: .gguf)
        let runtime = ManagedGGUFRuntime(config: config, backendConfig: backend)
        let port = Int(try GGUFRestFixture.freePort())
        try await runtime.start(ModelInfo(path: model, kind: .gguf), port: port)
        addTeardownBlock { await runtime.stop() }

        let rows = try readRows()
        XCTAssertEqual(rows.count, before + 1, "one launch, one row")
        let row = try XCTUnwrap(rows.last)
        // Record the reading: `tearDown` deletes the ledger; isolation root is cleaned after, so
        // the real-machine line is logged verbatim (kept in the evidence dir log). Otherwise "what
        // that line looks like" evaporates after the run, leaving only a pass and nothing to check.
        let rawLast = try XCTUnwrap(
            try String(contentsOf: EngineIdentityLedger.ledgerURL, encoding: .utf8)
                .split(separator: "\n").filter { !$0.isEmpty }.last.map(String.init))
        print("ENGINE_LEDGER_ROW \(rawLast)")
        XCTAssertEqual(row.reason, "launch")
        XCTAssertEqual(
            row.resolver, "custom", "customExecutable is the first of the four levels")
        XCTAssertEqual(row.path, binary)
        XCTAssertNotNil(row.versionRaw, "the real engine answers --version")
        XCTAssertNotNil(row.launchArgsSha256)

        // Core claim: the entry point is not the engine. A 49,984 B shell cannot implement /slots,
        // so the largest binary in the library must exceed it; else the ledger records a launcher.
        let entry = try XCTUnwrap(row.entry)
        XCTAssertFalse(row.libs.isEmpty, "a thin-shell engine must record its library set")
        let largest = try XCTUnwrap(row.libs.map(\.size).max())
        XCTAssertGreaterThan(
            largest, entry.size,
            "the engine's code lives in the libraries, not in the entry file")
    }
}