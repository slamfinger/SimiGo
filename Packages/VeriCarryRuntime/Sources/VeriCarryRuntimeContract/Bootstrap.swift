import Foundation

public enum BootstrapStepStatus: String, Codable, Sendable { case ok, skipped, failed }

public struct BootstrapStepResult: Codable, Equatable, Sendable {
    public let id: String
    public let status: BootstrapStepStatus
    public let detail: String
}

/// Machine-readable first-run deployment report. Written to disk as JSON so an
/// external verifier / the acceptance matrix can read it. `issueCount` counts
/// failed steps; a run with `issueCount == 0` is fully healthy.
public struct BootstrapReport: Codable, Equatable, Sendable {
    public var startedAt: String
    public var finishedAt: String
    public var schemaVersion: Int
    public var steps: [BootstrapStepResult]
    public var modelsDiscovered: Int
    public var workFilesIndexed: Int
    public var legacyMigrated: Bool
    public var issueCount: Int
    public var ok: Bool { issueCount == 0 }
}

/// Autonomous, repeatable VeriCarry initialization.
///
/// Every step inspects current durable state before acting, so a re-run changes
/// nothing (idempotent) and an interrupted run resumes correctly: completed steps
/// stay completed, the failed one is simply retried. It NEVER destroys prior data,
/// NEVER creates `work`/`models` under the managed root, and NEVER duplicates
/// external files on disk. Work-root text is carried in the content-addressed
/// object store (one copy per distinct byte sequence) and indexed by
/// (root_id, relative_path); model weights stay external references only.
public enum Bootstrap {
    /// Persist a machine-readable report when preflight fails before run() can
    /// assemble its normal step report. This replaces any prior run's report.
    @discardableResult
    public static func writePreflightFailureReport(
        stepID: String,
        error: Error,
        schemaVersion: Int = 0,
        reportURL: URL = ManagedPaths.manifests.appendingPathComponent("bootstrap-report.json"),
        startedAt: Date = Date()
    ) throws -> BootstrapReport {
        let formatter = ISO8601DateFormatter()
        let report = BootstrapReport(
            startedAt: formatter.string(from: startedAt),
            finishedAt: formatter.string(from: Date()),
            schemaVersion: schemaVersion,
            steps: [
                BootstrapStepResult(
                    id: stepID, status: .failed, detail: String(describing: error))
            ],
            modelsDiscovered: 0,
            workFilesIndexed: 0,
            legacyMigrated: false,
            issueCount: 1)

        let data = try makeEncoder().encode(report)
        try FileManager.default.createDirectory(
            at: reportURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try data.write(to: reportURL, options: [.atomic])
        return report
    }

    public static func run(
        db: ESISDatabase,
        env: [String: String] = ProcessInfo.processInfo.environment,
        fm: FileManager = .default,
        legacyJSON: Data? = nil,
        workRoots: [(rootID: String, url: URL, category: String)] = [],
        managedRoot: URL? = nil,
        modelHubs: [URL]? = nil,
        reportURL: URL = ManagedPaths.manifests.appendingPathComponent("bootstrap-report.json"),
        maxIndexDepth: Int = 4,
        // Launch-time scan budget per root, same ceiling the reconcile path uses.
        maxRootReadBytes: Int = ESISDatabase.rootScanReadBudget,
        launchedAt: Date = Date()
    ) -> BootstrapReport {
        let fmt = ISO8601DateFormatter()
        let started = fmt.string(from: Date())
        var steps: [BootstrapStepResult] = []
        var models = 0
        var workIndexed = 0
        var legacyMigrated = false

        func step(_ id: String, _ body: () throws -> (BootstrapStepStatus, String)) {
            do { let (st, d) = try body(); steps.append(.init(id: id, status: st, detail: d)) }
            catch { steps.append(.init(id: id, status: .failed, detail: "\(error)")) }
        }

        // 1. Managed runtime directories — explicitly excluding work / models.
        let effectiveRoot = managedRoot ?? ManagedPaths.managedRoot()
        step("ensure-dirs") {
            for name in ManagedPaths.creatableSubdirectoryNames where !ManagedPaths.forbiddenSubdirectories.contains(name) {
                try fm.createDirectory(at: effectiveRoot.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: true)
            }
            return (.ok, "created managed runtime directories under \(effectiveRoot.lastPathComponent)")
        }

        // 2. Schema migrations (idempotent).
        step("migrate-schema") {
            try db.runMigrations()
            let v = try db.schemaVersion()
            return (v >= 1 ? .ok : .failed, "schemaVersion=\(v)")
        }

        // 3. Close local turns whose process ended while they were in flight. A
        //    row older than this launch belongs to a request no handler of this
        //    process can finish; left alone it would keep saying "in flight"
        //    forever and a same-text retry would adopt it.
        step("close-stranded-turns") {
            let closed = try db.closeStrandedPendingTurns(launchedAt: launchedAt)
            return (.ok, "closed=\(closed)")
        }

        // 4. Legacy JSON migration — only if a graph was supplied AND the DB is
        //    still empty, so re-runs never double-import (resumable, idempotent).
        step("import-legacy") {
            if let legacy = legacyJSON, try db.count("execution_states") == 0 {
                let outcome = try db.importLegacyGraph(jsonData: legacy, sourceLabel: "bootstrap-legacy")
                legacyMigrated = true
                return (.ok, "states=\(outcome.statesImported) settlements=\(outcome.settlementsImported)")
            }
            return (.skipped, legacyJSON == nil ? "no legacy graph supplied" : "authority already populated")
        }

        // 5. Discover models from the external HF cache and index them (root_id +
        //    relative path only — no weights are copied).
        step("discover-models") {
            let found = ModelDiscovery.discover(env: env, fm: fm, hubs: modelHubs)
            models = found.count
            for m in found {
                try db.indexExternalFile(rootID: m.rootID, category: "model",
                                         relativePath: m.relativePath, kind: m.repoID,
                                         size: m.sizeBytes, modifiedAt: nil, contentDigest: nil)
            }
            return (.ok, "discovered \(found.count) model file(s)")
        }

        // 6. Settle declared external work roots as a PHYSICAL INDEX: locator +
        //    digest + size per file, no entity bytes copied into the store, so a
        //    later execution period verifies and reuses the on-disk file itself.
        step("index-work") {
            for entry in workRoots {
                let settled = try db.settleWorkRootContents(
                    rootID: entry.rootID, rootURL: entry.url,
                    category: entry.category, maxDepth: maxIndexDepth,
                    maxTotalBytesRead: maxRootReadBytes,
                    carryText: false)
                workIndexed += settled.scanned
            }
            return (workRoots.isEmpty ? .skipped : .ok,
                    "indexed \(workIndexed) work file(s)")
        }

        // 7. Re-derive validity for roots registered in earlier runs, so content
        //    changed while the app was closed is caught at launch. Roots scanned
        //    in the last ten minutes (including the ones settled just above) are
        //    skipped, which bounds launch-time work; a missing directory only
        //    marks the root missing and never clears its carried content.
        step("reconcile-roots") {
            let result = try db.reconcileRegisteredRoots(
                category: "work", minAgeSeconds: 600,
                maxTotalBytesRead: maxRootReadBytes)
            guard result.rootCount > 0 else {
                return (.skipped, "no registered work roots")
            }
            let detail = """
            roots=\(result.rootCount) settled=\(result.settledRoots) \
            fresh=\(result.freshRoots) missing=\(result.missingRoots) \
            unlocatable=\(result.unlocatableRoots) \
            scanned=\(result.scanned) changed=\(result.changed) \
            removed=\(result.removed) invalidated=\(result.invalidatedSettlements)
            """
            return (result.failedRoots > 0 ? .failed : .ok, detail)
        }

        let issues = steps.filter { $0.status == .failed }.count
        var report = BootstrapReport(
            startedAt: started, finishedAt: fmt.string(from: Date()),
            schemaVersion: (try? db.schemaVersion()) ?? 0,
            steps: steps, modelsDiscovered: models,
            workFilesIndexed: workIndexed, legacyMigrated: legacyMigrated,
            issueCount: issues)

        // 7. Emit the machine-readable report.
        step("write-report") {
            let data = try makeEncoder().encode(report)
            try fm.createDirectory(at: reportURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: reportURL, options: [.atomic])
            report.steps.append(.init(id: "write-report", status: .ok, detail: reportURL.lastPathComponent))
            return (.ok, reportURL.path)
        }
        return report
    }

    private static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }
}
