import Foundation
import LOCALBCore
import VeriCarryRuntimeContract

// VERICARRY_ENV_BOOTSTRAP=1 — one-shot provisioning of the full generation
// environment, so a fresh install (or a clean root) reaches the state where
// Execution State and Information Space can actually run:
//
//   1. managed directory tree        (`<root>/{bin,sources,build,manifests,logs,staging,config}`)
//   2. llama.cpp toolchain           (version-locked source build -> `bin/llama-server`,
//                                     build caches pruned to binaries only)
//   3. hf CLI                        (self-bootstrap: pinned uv -> managed CPython ->
//                                     `huggingface_hub` -> `bin/hf`; no Homebrew)
//   4. authoritative ES/IS database  (blank on first run, never reset after)
//   5. work-root registration        (`VERICARRY_WORKROOT=<abs path>` -> `roots` table,
//                                     category `work`, locator `path`)
//
// `VERICARRY_HOME` selects the managed root exactly like the rest of the product,
// so the entry is testable against an isolated root and, unset, provisions the
// real `<home>/.vericarry`. The JSON report goes to stdout and, when
// `VERICARRY_ENV_BOOTSTRAP_REPORT` is set, to that path as well.
//
// It never starts a model, opens a listener, or touches pairing state: it only
// provisions. Exit 0 when every step reports a non-failed status, else 1.

enum EnvBootstrapEntry {

    static let environmentKey = "VERICARRY_ENV_BOOTSTRAP"

    struct Decision {
        let requested: Bool
        let valid: Bool
        let error: String?
    }

    static func evaluate(env: [String: String] = ProcessInfo.processInfo.environment) -> Decision {
        guard let raw = env[environmentKey], raw == "1" else {
            return Decision(requested: false, valid: false, error: nil)
        }
        if let workRoot = env["VERICARRY_WORKROOT"], !workRoot.isEmpty,
            !workRoot.hasPrefix("/")
        {
            return Decision(requested: true, valid: false,
                error: "VERICARRY_WORKROOT must be an absolute path")
        }
        return Decision(requested: true, valid: true, error: nil)
    }

    /// Opt-in first-run LOCALB ceremony (VERICARRY_ENV_BOOTSTRAP_LOCALB=1): runs
    /// prepare → activate in-process (the checkpoint the ceremony demands is
    /// produced and consumed by the same explicit operator command) and then
    /// re-resolves. Idempotent in the sense that an already-operational host is
    /// left untouched; a half-initialized registry is reported, never cleared.
    @MainActor
    static func bootstrapLOCALBCeremony(optIn: Bool) -> [String: Any] {
        let hostDirectory = LOCALBHostRuntime.defaultHostDirectory()
        func resolve() -> (String, String?) {
            switch try? LOCALBHostRuntime.resolveOperational(hostDirectory: hostDirectory) {
            case .operational: return ("operational", nil)
            case .notInitialized: return ("not_initialized", nil)
            default: return ("unresolvable", nil)
            }
        }
        let before = resolve().0
        guard optIn, before != "operational" else {
            var out: [String: Any] = ["status": before]
            if before != "operational" {
                out["recovery"] = "set VERICARRY_ENV_BOOTSTRAP_LOCALB=1 to run the "
                    + "first-run ceremony against the managed root (or run "
                    + "VERICARRY_LOCALB_MGMT=prepare/activate manually)"
            }
            return out
        }
        do {
            let registryRoot = LOCALBHostRuntime.registryRoot(in: hostDirectory)
            let pending = try LOCALBHostBootstrap.prepareFirstRun(rootURL: registryRoot)
            let checkpoint = pending.checkpoint
            _ = try LOCALBHostBootstrap.activateInitialSetup(
                rootURL: registryRoot, operatorRecordedCheckpoint: checkpoint)
            try LOCALBHostRuntime.persistTrustedCheckpoint(checkpoint, in: hostDirectory)
            let after = resolve().0
            return [
                "status": after,
                "ceremony": "completed",
                "lineage_id": pending.lineageID,
                "transport_spki_sha256": pending.transportSPKIHashHex,
            ]
        } catch {
            return ["status": resolve().0, "ceremony": "failed",
                    "detail": "\(error)"]
        }
    }

    @MainActor
    static func run() async -> Int32 {
        let env = ProcessInfo.processInfo.environment
        let workRoot = env["VERICARRY_WORKROOT"].flatMap { $0.isEmpty ? nil : $0 }
        var report = await EnvManager.shared.bootstrapGenerationEnvironment(workRoot: workRoot)
        // LOCALB first-run ceremony (explicit opt-in only). The ceremony
        // re-resolves, so its status supersedes the pre-ceremony `localb`
        // snapshot in the report.
        let ceremony = bootstrapLOCALBCeremony(
            optIn: env["VERICARRY_ENV_BOOTSTRAP_LOCALB"] == "1")
        report["localb_ceremony"] = ceremony
        if (ceremony["status"] as? String) == "operational" {
            report["localb"] = ["status": "operational"]
        }

        let encoder = JSONSerialization.jsonSerializerCompatDictionary(report)
        let data = (try? JSONSerialization.data(
            withJSONObject: encoder, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        let text = String(data: data, encoding: .utf8) ?? "{}"
        FileHandle.standardError.write(Data((text + "\n").utf8))
        if let outPath = env["VERICARRY_ENV_BOOTSTRAP_REPORT"], !outPath.isEmpty {
            try? text.write(toFile: outPath, atomically: true, encoding: .utf8)
        }
        // Every provisioning step reports its own status; the entry fails only
        // when a step outright failed (a `manual_required` hf without Homebrew
        // is guidance, not a failure).
        func stepFailed(_ step: [String: Any]) -> Bool {
            (step["status"] as? String).map { ["failed", "install_failed", "install_bin_missing", "构建失败", "构建中断"].contains($0) } ?? false
        }
        var failed = false
        if let llama = report["llama_cpp"] as? [String: Any] { failed = failed || stepFailed(llama) }
        if let hf = report["hf"] as? [String: Any] { failed = failed || (hf["status"] as? String) == "install_failed" }
        if let db = report["database"] as? [String: Any] { failed = failed || stepFailed(db) }
        if let ceremony = report["localb_ceremony"] as? [String: Any],
            (ceremony["ceremony"] as? String) == "failed"
        {
            failed = true
        }
        return failed ? 1 : 0
    }
}

private extension JSONSerialization {
    /// Force-cast the report tree into JSON-serializable containers, dropping
    /// nothing: the bootstrap report is built exclusively from dictionaries,
    /// arrays and strings/numbers, so a non-conforming value is a programming
    /// error best surfaced by the serialization try? above.
    static func jsonSerializerCompatDictionary(_ value: Any) -> [String: Any] {
        value as? [String: Any] ?? ["unserializable": String(describing: type(of: value))]
    }
}
