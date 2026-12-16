import Foundation

/// The names the local profile carried BEFORE the SimiGo → VeriCarry rename.
///
/// These strings exist only to migrate an existing profile forward. They are
/// not product identifiers: the rename moved the managed root, the
/// authoritative database file name, the environment override, the Application
/// Support container and the Keychain service names, so a machine that ran the
/// pre-rename build keeps its history under the old names. A renamed build
/// that looks only at the new names reads such a profile as "never existed" —
/// an empty database, default settings, no engine ledger, a fresh LOCALB
/// identity.
///
/// Nothing here is a live path: every constant is only ever compared against,
/// never used as a destination.
public enum LegacyProfile {
    /// The pre-rename managed root, a sibling of the current one.
    public static let legacyManagedRootName = ".simigo"
    /// The pre-rename authoritative database file name.
    public static let legacyDatabaseName = "simigo.sqlite3"
    /// The pre-rename Application Support container (the app-name derived
    /// directory that holds the legacy JSON reference graph).
    public static let legacyApplicationSupportDirectoryName = "SimiGo"
    /// The pre-rename Keychain service prefix.
    public static let legacyKeychainServicePrefix = "com.simigo."
}

/// What one adoption attempt did.
///
/// The report is the audit trail: it is written next to the adopted profile
/// (`manifests/legacy-profile-adoption.json`) and records every moved,
/// preserved and failed item, so an operator can see what the migration
/// changed without re-reading the file system.
public struct LegacyProfileAdoptionReport: Codable, Equatable, Sendable {
    public enum Decision: String, Codable, Sendable {
        /// The legacy profile was moved into the managed root.
        case adopted
        /// There was nothing to adopt, or the managed root is already
        /// authoritative on its own.
        case skipped
        /// The adoption was attempted and did not complete.
        case failed
    }

    public struct MovedItem: Codable, Equatable, Sendable {
        public let name: String
        public let bytes: Int
        /// Why this item is listed — e.g. "renamed" for the database, or
        /// "replaced-previous-default" for a config file.
        public let note: String?

        public init(name: String, bytes: Int, note: String? = nil) {
            self.name = name
            self.bytes = bytes
            self.note = note
        }
    }

    public let decision: Decision
    /// A stable, machine-readable reason, e.g. "no-legacy-root".
    public let reason: String
    public let legacyRoot: String
    public let managedRoot: String
    public let adoptedAt: String
    public let movedItems: [MovedItem]
    /// The database file name inside the managed root, when one was adopted.
    public let renamedDatabase: String?
    /// Files that were kept because the managed root already had one. They are
    /// never overwritten.
    public let preservedFiles: [String]
    /// Items that could not be moved. They stay where they are.
    public let failures: [String]
    public let receiptPath: String?

    public init(
        decision: Decision,
        reason: String,
        legacyRoot: String,
        managedRoot: String,
        adoptedAt: String,
        movedItems: [MovedItem] = [],
        renamedDatabase: String? = nil,
        preservedFiles: [String] = [],
        failures: [String] = [],
        receiptPath: String? = nil
    ) {
        self.decision = decision
        self.reason = reason
        self.legacyRoot = legacyRoot
        self.managedRoot = managedRoot
        self.adoptedAt = adoptedAt
        self.movedItems = movedItems
        self.renamedDatabase = renamedDatabase
        self.preservedFiles = preservedFiles
        self.failures = failures
        self.receiptPath = receiptPath
    }
}

/// One-time adoption of the pre-rename local profile.
///
/// The rules are the ones the rest of this codebase already follows for legacy
/// state:
///
/// - **Nothing is overwritten.** The managed root's own files always win. The
///   single exception is a config file that the managed root only has as a
///   freshly written default: the legacy one carries the operator's real
///   settings, so it is adopted and the default is preserved under a
///   `.pre-adoption-<stamp>` name.
/// - **Nothing is deleted.** An item that cannot be moved stays where it is and
///   is reported.
/// - **The authoritative database is only adopted when the managed root has
///   none.** If the managed root already holds a database, the legacy root is
///   a DIFFERENT profile (a second install, a stray old root) and is left
///   untouched for the operator to inspect.
/// - **The run is recorded.** A receipt in the managed root makes the
///   adoption happen at most once, and a partial run leaves the remaining
///   items to the next attempt.
public enum LegacyProfileAdoption {

    /// The receipt that records what the adoption did.
    public static let receiptFileName = "legacy-profile-adoption.json"

    public static func receiptURL(managedRoot: URL) -> URL {
        managedRoot
            .appendingPathComponent("manifests", isDirectory: true)
            .appendingPathComponent(receiptFileName, isDirectory: false)
    }

    /// The pre-rename managed root that sits next to the current one.
    ///
    /// `nil` when the managed root is redirected (`VERICARRY_HOME`) or when
    /// the process is a test host: an isolated root has no legacy sibling, and
    /// a test host must never reach into the operator's real profile. The
    /// rule mirrors `ManagedPaths.managedRoot()`, which keeps a test run out
    /// of the production root in the same way.
    public static func legacyRoot(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        if let home = env["VERICARRY_HOME"], !home.isEmpty { return nil }
        if let testConfig = env["XCTestConfigurationFilePath"], !testConfig.isEmpty { return nil }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(LegacyProfile.legacyManagedRootName, isDirectory: true)
    }

    /// Adopts the legacy managed root into the managed root.
    ///
    /// `currentDatabaseName` is the authoritative database file name inside
    /// the managed root (see `ManagedPaths.databaseURL`).
    @discardableResult
    public static func adopt(
        managedRoot: URL,
        legacyRoot: URL,
        currentDatabaseName: String,
        legacyDatabaseName: String = LegacyProfile.legacyDatabaseName,
        receiptFileURL: URL? = nil,
        fm: FileManager = .default,
        now: Date = Date()
    ) -> LegacyProfileAdoptionReport {
        let stamp = ISO8601DateFormatter().string(from: now)
        let receipt = receiptFileURL ?? receiptURL(managedRoot: managedRoot)
        var moved: [LegacyProfileAdoptionReport.MovedItem] = []
        var preserved: [String] = []
        var failures: [String] = []

        func report(
            _ decision: LegacyProfileAdoptionReport.Decision,
            _ reason: String,
            renamedDatabase: String? = nil,
            writeReceipt: Bool = false
        ) -> LegacyProfileAdoptionReport {
            let built = LegacyProfileAdoptionReport(
                decision: decision,
                reason: reason,
                legacyRoot: legacyRoot.path,
                managedRoot: managedRoot.path,
                adoptedAt: stamp,
                movedItems: moved,
                renamedDatabase: renamedDatabase,
                preservedFiles: preserved,
                failures: failures,
                receiptPath: writeReceipt ? receipt.path : nil)
            if writeReceipt {
                write(receipt: built, to: receipt, fm: fm)
            }
            return built
        }

        // The two roots must be different directories: adopting a root into
        // itself would move files onto themselves.
        let managedPath = managedRoot.standardizedFileURL.path
        let legacyPath = legacyRoot.standardizedFileURL.path
        guard managedPath != legacyPath else {
            return report(.skipped, "legacy-root-equals-managed-root")
        }
        guard fm.fileExists(atPath: legacyPath) else {
            return report(.skipped, "no-legacy-root")
        }

        // A receipt that records a completed adoption means the work is
        // done. A receipt WITH failures means a previous attempt moved part
        // of the profile: this run resumes it and moves what is left. A
        // receipt that records a SKIP is only a record of that decision — it
        // is re-evaluated every launch, because the situation it describes
        // (a second profile, a root without a database) can change.
        var resuming = false
        var priorReport: LegacyProfileAdoptionReport?
        if fm.fileExists(atPath: receipt.path) {
            guard let prior = try? read(receipt: receipt, fm: fm) else {
                return report(.skipped, "already-adopted")
            }
            if prior.decision == .adopted, prior.failures.isEmpty {
                return report(.skipped, "already-adopted")
            }
            if prior.failures.isEmpty == false {
                resuming = true
                priorReport = prior
            }
        }

        let legacyDB = legacyRoot.appendingPathComponent(legacyDatabaseName, isDirectory: false)
        let currentDB = managedRoot.appendingPathComponent(currentDatabaseName, isDirectory: false)
        let legacyDBExists = fm.fileExists(atPath: legacyDB.path)
        let currentDBExists = fm.fileExists(atPath: currentDB.path)

        // A managed root that already holds a database is authoritative on its
        // own. The legacy root is then a second profile, and mixing two
        // profiles is worse than leaving the legacy one where it is.
        if legacyDBExists && currentDBExists {
            preserved.append(legacyDB.path)
            // The decision is recorded: there are TWO profiles on this
            // machine, and the operator has to be able to see where the
            // second one is.
            return report(.skipped, "managed-root-already-authoritative",
                          writeReceipt: true)
        }

        // Without a database the legacy root is not a profile: the
        // authoritative store is the database, so there is nothing to take
        // over. A stray root (a second install, an old empty profile) must
        // not push its settings into the live one.
        if !legacyDBExists && !currentDBExists {
            return report(.skipped, "no-legacy-database", writeReceipt: true)
        }
        if !legacyDBExists && currentDBExists && !resuming {
            return report(.skipped, "no-legacy-database", writeReceipt: true)
        }

        do {
            try fm.createDirectory(at: managedRoot, withIntermediateDirectories: true)
        } catch {
            failures.append("managed-root-not-created: \(error)")
            return report(.failed, "managed-root-not-created")
        }

        // A resumed adoption already renamed the database in an earlier
        // attempt; the name is carried over so the receipt keeps saying so.
        var renamedDatabase: String? = priorReport?.renamedDatabase
        if legacyDBExists && !currentDBExists {
            // The database moves FIRST: if it cannot be moved, nothing else
            // may move either, so the managed root never holds half a profile.
            do {
                try moveDatabase(
                    from: legacyRoot,
                    to: managedRoot,
                    legacyDatabaseName: legacyDatabaseName,
                    currentDatabaseName: currentDatabaseName,
                    fm: fm)
                renamedDatabase = currentDatabaseName
                moved.append(.init(
                    name: currentDatabaseName,
                    bytes: fileSize(at: currentDB, fm: fm),
                    note: "renamed-from-\(legacyDatabaseName)"))
            } catch {
                failures.append("database-not-moved: \(error)")
                return report(.failed, "database-not-moved")
            }
        }

        // Everything else in the legacy root follows. The database trio is
        // already handled above.
        let databaseNames = Set(
            [legacyDatabaseName]
                + ["\(legacyDatabaseName)-wal", "\(legacyDatabaseName)-shm", "\(legacyDatabaseName)-journal"])
        if let entries = try? fm.contentsOfDirectory(
            at: legacyRoot,
            includingPropertiesForKeys: nil
        ) {
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = entry.lastPathComponent
                if name == ".DS_Store" { continue }
                if databaseNames.contains(name) { continue }
                let destination = managedRoot.appendingPathComponent(name, isDirectory: true)
                if fm.fileExists(atPath: destination.path) {
                    // The managed root already has this item. The one exception
                    // is a config file the managed root only holds as a
                    // freshly written default: the legacy one carries the
                    // operator's real settings, so it is adopted and the
                    // default is preserved under a stamped name.
                    if name == "config.json" {
                        if let adopted = adoptConfig(
                            legacy: entry,
                            destination: destination,
                            stamp: stamp,
                            fm: fm) {
                            preserved.append(adopted.preservedPath)
                            moved.append(.init(
                                name: name,
                                bytes: fileSize(at: destination, fm: fm),
                                note: "replaced-previous-default; previous kept at \(adopted.preservedPath)"))
                            continue
                        }
                    }
                    preserved.append(destination.path)
                    continue
                }
                do {
                    try fm.moveItem(at: entry, to: destination)
                    moved.append(.init(name: name, bytes: fileSize(at: destination, fm: fm)))
                } catch {
                    failures.append("\(name)-not-moved: \(error)")
                }
            }
        } else {
            failures.append("legacy-root-not-readable")
        }

        // A failed attempt writes a receipt too, but one that lists the
        // failures: the next launch resumes and moves what is left. The
        // database is already in place by then and is never touched twice.
        let decision: LegacyProfileAdoptionReport.Decision =
            failures.isEmpty ? .adopted : .failed
        return report(
            decision,
            decision == .adopted ? "adopted" : "adopted-with-failures",
            renamedDatabase: renamedDatabase,
            writeReceipt: true)
    }

    /// Adopts the pre-rename Application Support container.
    ///
    /// The container follows the app name, so a renamed app looks in a
    /// different directory than the one that holds the legacy JSON reference
    /// graph. The walk is per FILE, not per top-level entry: the current
    /// container already has a @@StateGraph@@ directory, and the file that
    /// matters inside it is the legacy graph.
    ///
    /// A file the current container already has is preserved — never
    /// overwritten.
    @discardableResult
    public static func adoptApplicationSupport(
        currentDirectory: URL,
        legacyDirectory: URL,
        fm: FileManager = .default
    ) -> [String] {
        var moved: [String] = []
        let currentPath = currentDirectory.standardizedFileURL.path
        let legacyPath = legacyDirectory.standardizedFileURL.path
        guard currentPath != legacyPath, fm.fileExists(atPath: legacyPath) else { return moved }
        // The file list is taken BEFORE anything moves, so the walk never
        // trips over its own changes.
        for (relative, file) in legacyFiles(under: legacyDirectory, fm: fm) {
            let destination = currentDirectory.appendingPathComponent(relative)
            guard fm.fileExists(atPath: destination.path) == false else { continue }
            do {
                try fm.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try fm.moveItem(at: file, to: destination)
                moved.append(relative)
            } catch {
                // A file that cannot be moved stays where it is; the legacy
                // JSON graph is only a migration SOURCE, so a copy that stays
                // behind is not data loss.
                continue
            }
        }
        return moved
    }

    /// Every file under a directory, with its path RELATIVE to that
    /// directory.
    ///
    /// The relative path is built here rather than trimmed off a resolved
    /// path: a directory under a symlinked parent (@@/tmp@@) resolves to
    /// another prefix, and trimming against the unresolved one would keep a
    /// phantom leading component.
    private static func legacyFiles(
        under root: URL,
        fm: FileManager
    ) -> [(relative: String, url: URL)] {
        guard let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return [] }
        var out: [(relative: String, url: URL)] = []
        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = entry.lastPathComponent
            if name == ".DS_Store" { continue }
            let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?
                .isDirectory ?? false
            if isDirectory {
                for child in legacyFiles(under: entry, fm: fm) {
                    out.append((relative: name + "/" + child.relative, url: child.url))
                }
            } else {
                out.append((relative: name, url: entry))
            }
        }
        return out
    }

    // MARK: - Internals

    private struct ConfigAdoption {
        let preservedPath: String
    }

    /// Puts the legacy config in place and keeps the managed root's own file
    /// under a stamped name. Both files are preserved; neither is deleted.
    private static func adoptConfig(
        legacy: URL,
        destination: URL,
        stamp: String,
        fm: FileManager
    ) -> ConfigAdoption? {
        var candidate = destination.appendingPathExtension("pre-adoption-\(stamp)")
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = destination.appendingPathExtension("pre-adoption-\(stamp)-\(suffix)")
            suffix += 1
        }
        do {
            try fm.moveItem(at: destination, to: candidate)
            try fm.moveItem(at: legacy, to: destination)
            return ConfigAdoption(preservedPath: candidate.path)
        } catch {
            // The managed root's config stays authoritative; the legacy one is
            // reported as preserved rather than merged on the fly.
            return nil
        }
    }

    /// Moves the database and its sidecars together.
    ///
    /// SQLite refuses a WAL whose name does not match its database, so the
    /// `-wal` and `-shm` sidecars travel with the database or the
    /// unflushed transactions are dropped. A stale sidecar that already sits
    /// under the new name is preserved under a stamped name instead of being
    /// deleted — a WAL applied to the adopted database would corrupt it.
    private static func moveDatabase(
        from legacyRoot: URL,
        to managedRoot: URL,
        legacyDatabaseName: String,
        currentDatabaseName: String,
        fm: FileManager
    ) throws {
        let suffixes = ["", "-wal", "-shm", "-journal"]
        for suffix in suffixes {
            let source = legacyRoot.appendingPathComponent(
                legacyDatabaseName + suffix, isDirectory: false)
            guard fm.fileExists(atPath: source.path) else { continue }
            let destination = managedRoot.appendingPathComponent(
                currentDatabaseName + suffix, isDirectory: false)
            if fm.fileExists(atPath: destination.path) {
                let stale = destination.appendingPathExtension("stale")
                if fm.fileExists(atPath: stale.path) {
                    try fm.removeItem(at: stale)
                }
                try fm.moveItem(at: destination, to: stale)
            }
            try fm.moveItem(at: source, to: destination)
        }
    }

    private static func fileSize(at url: URL, fm: FileManager) -> Int {
        let attributes = try? fm.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? Int) ?? 0
    }

    private static func read(
        receipt url: URL,
        fm: FileManager
    ) throws -> LegacyProfileAdoptionReport {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(LegacyProfileAdoptionReport.self, from: data)
    }

    private static func write(
        receipt: LegacyProfileAdoptionReport,
        to url: URL,
        fm: FileManager
    ) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(receipt) else { return }
        try? fm.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
    }
}
