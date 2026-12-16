import Foundation
import LOCALBCore
import VeriCarryRuntimeContract

/// One-time adoption of the pre-rename (SimiGo) local profile.
///
/// The brand rename moved the managed root, the authoritative database file
/// name, the environment override, the Application Support container and the
/// Keychain service names. A machine that ran the pre-rename build keeps its
/// history under the old names, so a renamed build would otherwise start from
/// an empty profile.
///
/// The adoption runs once per launch, before anything opens the authoritative
/// database, and is safe to call from every entry point (menu bar app, headless
/// host, portable server):
///
/// ① the managed root is adopted (the database is renamed, the rest of the
///   profile follows);
/// ② the LOCALB service names are re-pointed, so the transport identity and
///   the record-signing key stay the SAME bytes;
/// ③ the cloud API credentials are copied under the current service name;
/// ④ the Application Support container (the legacy JSON reference graph)
///   follows.
///
/// Every step is fail-closed: nothing is overwritten, nothing is deleted, and
/// a step that fails leaves the source where it is.
public enum LegacyProfileAdoptionRunner {

    /// The trace log lives in the app target; the portable host has no such
    /// file logger, so it reports on stdout instead. The receipt under the
    /// managed root is the durable audit trail in both cases.
    private static func trace(_ message: String) {
        #if VERICARRY_CORE_PACKAGE
        print("[LEGACY_PROFILE] \(message)")
        #else
        RuntimeTraceLogger.shared.trace("[LEGACY_PROFILE] \(message)")
        #endif
    }

    private static let lock = NSLock()
    private static var didRun = false

    /// The current Keychain service names, and the pre-rename ones they
    /// replace. The legacy names are only ever read from.
    private static let legacyCloudAPIService = "com.simigo.cloud-api"
    private static let legacyTransportIdentityService = "com.simigo.localb-transport-identity"
    private static let legacyProductionSignerService = "com.simigo.localb-production-signer"

    /// Runs the adoption once per process.
    @discardableResult
    public static func runIfNeeded() -> LegacyProfileAdoptionReport? {
        lock.lock()
        defer { lock.unlock() }
        guard !didRun else { return nil }
        didRun = true
        return run()
    }

    /// Runs the adoption. Exposed for the operator path that wants the report
    /// without the once-per-process guard.
    @discardableResult
    public static func run() -> LegacyProfileAdoptionReport? {
        let managedRoot = ManagedPaths.managedRoot()
        // An isolated root (VERICARRY_HOME) has no legacy sibling and must
        // never reach into the operator's real profile.
        guard let legacyRoot = LegacyProfileAdoption.legacyRoot() else { return nil }

        let report = LegacyProfileAdoption.adopt(
            managedRoot: managedRoot,
            legacyRoot: legacyRoot,
            currentDatabaseName: ManagedPaths.databaseURL.lastPathComponent)
        switch report.decision {
        case .adopted:
            trace("adopted legacy=\(legacyRoot.lastPathComponent)"
                + " db=\(report.renamedDatabase ?? "-")"
                + " moved=\(report.movedItems.count)"
                + " receipt=\(report.receiptPath ?? "-")")
        case .skipped:
            break
        case .failed:
            trace("adoption failed reason=\(report.reason)"
                + " failures=\(report.failures.count)")
        }

        // The Keychain items and the Application Support container do not
        // depend on the root adoption: they are adopted whenever they still
        // carry the pre-rename names.
        adoptKeychainServices()
        adoptApplicationSupportContainer()
        return report
    }

    // MARK: - Keychain

    /// Re-points the LOCALB items and the cloud API credentials that still
    /// carry a pre-rename service name.
    private static func adoptKeychainServices() {
        do {
            let transport = try LOCALBTransportIdentityStore().adoptLegacyIdentity(
                fromLegacyService: legacyTransportIdentityService)
            if transport {
                trace("adopted transport identity service")
            }
        } catch {
            trace("transport identity not adopted: \(error)")
        }
        do {
            let signer = try LOCALBKeychainSignerStore().adoptLegacyItem(
                fromLegacyService: legacyProductionSignerService)
            if signer {
                trace("adopted production signer service")
            }
        } catch {
            trace("production signer not adopted: \(error)")
        }
        let credentials = CloudAPIKeychainStore.adoptLegacyCredentials(
            fromLegacyService: legacyCloudAPIService)
        if !credentials.isEmpty {
            trace("adopted \(credentials.count) cloud credential(s)")
        }
    }

    // MARK: - Application Support

    /// The container follows the app name, so a renamed app looks in a
    /// different directory than the one holding the legacy JSON graph.
    private static func adoptApplicationSupportContainer() {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return }
        let current = base.appendingPathComponent("VeriCarry", isDirectory: true)
        let legacy = base.appendingPathComponent(
            LegacyProfile.legacyApplicationSupportDirectoryName, isDirectory: true)
        let moved = LegacyProfileAdoption.adoptApplicationSupport(
            currentDirectory: current, legacyDirectory: legacy)
        if !moved.isEmpty {
            trace("adopted application support item(s): \(moved.joined(separator: ", "))")
        }
    }
}
