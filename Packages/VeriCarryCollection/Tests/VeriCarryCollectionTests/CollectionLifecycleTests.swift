import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import XCTest
@testable import VeriCarryCollection

/// P2: the collector lifecycle that was previously walked by hand.
///
/// Lease ownership is exercised against a real second process, so the kernel
/// release path - a descriptor that goes away because the process does - is
/// covered and not only the in-process release. The holder is `/usr/bin/python3`
/// taking the same `flock` on the same lock file; it stands in for a SIGKILLed
/// collector because it performs no unlock and no cleanup. Collector code stays
/// the thing under test.
///
/// No test here reads a live Qoder transcript: the scan root is a static copy
/// written by `Fixture` into a throwaway directory, and the only writes are
/// inside a throwaway state directory. The zero-information-space claim is
/// checked on the filesystem against the product's known IS store names, so it
/// is a check rather than an inference from intent.
final class CollectionLifecycleTests: XCTestCase {
    private var root: URL!
    private var project: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "qoder-lifecycle-\(UUID().uuidString)", isDirectory: true)
        project = root.appendingPathComponent(Fixture.projectID, isDirectory: true)
        try FileManager.default.createDirectory(
            at: project, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func mainFile() -> URL {
        project.appendingPathComponent("\(Fixture.sessionID).jsonl")
    }

    private func configuration() -> CollectionConfiguration {
        CollectionConfiguration(
            scanRoot: root,
            stateDirectory: root.appendingPathComponent("state", isDirectory: true),
            pollInterval: 30)
    }

    private func lockFile(_ configuration: CollectionConfiguration) -> URL {
        configuration.stateDirectory.appendingPathComponent(
            CollectionLease.lockFileName)
    }

    /// The pid written by whichever process currently owns the lock.
    private func leaseHolderPID(_ configuration: CollectionConfiguration) throws
        -> Int32
    {
        let data = try XCTUnwrap(
            try? Data(contentsOf: lockFile(configuration)),
            "no lease file at \(lockFile(configuration).path)")
        let text = try XCTUnwrap(
            String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            "the lease file is not UTF-8 text")
        return try XCTUnwrap(Int32(text), "the lease file holds no pid: \(text)")
    }

    private func waitFor(
        _ predicate: () -> Bool, timeout: TimeInterval = 10
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return predicate()
    }

    /// A kill with no cleanup of any kind, which is the point of the test: the
    /// operating system, not the holder, must release the lock.
    private static func hardKill(_ process: Process) {
        #if os(Windows)
        process.terminate()
        #else
        _ = kill(process.processIdentifier, SIGKILL)
        #endif
    }

    private static var currentProcessID: Int32 {
        #if os(Windows)
        return Int32(ProcessInfo.processInfo.processIdentifier)
        #else
        return getpid()
        #endif
    }

    private static func pythonExecutable() -> String? {
        #if os(Windows)
        // The Windows runner image ships python on PATH as `python.exe`.
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for directory in path.split(separator: ";") {
            let candidate = String(directory) + "\\python.exe"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
        #else
        return FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")
            ? "/usr/bin/python3" : nil
        #endif
    }

    /// (bytes, mtime, content hash) keyed by path, for every regular file under
    /// `directory`.
    private func fingerprintTree(_ directory: URL) throws -> [String: String] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return [:] }
        var result: [String: String] = [:]
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [
                .isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
            ])
            guard values.isRegularFile == true else { continue }
            let data = try Data(contentsOf: url)
            let modified = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            result[url.path] = "\((values.fileSize ?? 0))@\(modified)"
                + "@\(SourceDigest.sha256Hex(data))"
        }
        return result
    }

    private func secondTurnLines() -> [String] {
        Fixture.turnLines(
            anchor: "u-2", answerUUID: "a-2", messageID: "m-2",
            prompt: "second", answer: "answer two", nextAnchor: "u-3",
            parent: "a-1")
    }

    func testLeaseRejectsSymlinkAndLeavesTargetUntouched() throws {
        let state = root.appendingPathComponent("symlink-state", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let target = root.appendingPathComponent("lease-target")
        let sentinel = Data("outside-state".utf8)
        try sentinel.write(to: target)
        let lock = state.appendingPathComponent(CollectionLease.lockFileName)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: target)

        XCTAssertThrowsError(try CollectionLease.acquire(directoryURL: state))
        XCTAssertEqual(try Data(contentsOf: target), sentinel)
    }

    func testLeaseRejectsHardLinkedLockWithoutTouchingTarget() throws {
        let state = root.appendingPathComponent("hardlink-state", isDirectory: true)
        try FileManager.default.createDirectory(
            at: state, withIntermediateDirectories: true)
        let target = root.appendingPathComponent("lease-target")
        let sentinel = Data("do-not-truncate".utf8)
        try sentinel.write(to: target)
        try PlatformFixture.hardLink(
            target, to: state.appendingPathComponent(CollectionLease.lockFileName))

        XCTAssertThrowsError(try CollectionLease.acquire(directoryURL: state))
        XCTAssertEqual(try Data(contentsOf: target), sentinel)
    }

    func testLeaseRejectsGroupOrWorldWritableLockFile() throws {
        let state = root.appendingPathComponent("writable-lock-state", isDirectory: true)
        try FileManager.default.createDirectory(
            at: state, withIntermediateDirectories: true)
        let lock = state.appendingPathComponent(CollectionLease.lockFileName)
        try Data("pid".utf8).write(to: lock)
        #if os(Windows)
        // Windows has no mode bits to widen. The file inherits the profile ACL,
        // which is already owner-only, so the lease must accept this entry.
        XCTAssertNoThrow(try CollectionLease.acquire(directoryURL: state))
        #else
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o666], ofItemAtPath: lock.path)

        XCTAssertThrowsError(try CollectionLease.acquire(directoryURL: state))
        #endif
    }

    func testLeaseRejectsGroupOrWorldWritableStateDirectory() throws {
        let state = root.appendingPathComponent("writable-state", isDirectory: true)
        try FileManager.default.createDirectory(
            at: state, withIntermediateDirectories: true)
        #if os(Windows)
        // Same platform difference as the lock above: the inherited profile ACL
        // is the guarantee, so there is no wider mode to refuse.
        XCTAssertNoThrow(try CollectionLease.acquire(directoryURL: state))
        #else
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o777], ofItemAtPath: state.path)

        XCTAssertThrowsError(try CollectionLease.acquire(directoryURL: state))
        #endif
    }

    func testLeaseRejectsSymlinkedStateDirectory() throws {
        let outside = root.appendingPathComponent("outside-state", isDirectory: true)
        try FileManager.default.createDirectory(
            at: outside, withIntermediateDirectories: true)
        let target = outside.appendingPathComponent(CollectionLease.lockFileName)
        let sentinel = Data("outside-directory-lock".utf8)
        try sentinel.write(to: target)
        let link = root.appendingPathComponent("state-directory-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        XCTAssertThrowsError(try CollectionLease.acquire(directoryURL: link))
        XCTAssertEqual(try Data(contentsOf: target), sentinel)
    }

    // MARK: - start -> lease -> second instance refused -> stop -> resume

    func testStartTakesTheLeaseAndStopLetsANewInstanceResume() throws {
        let file = mainFile()
        try Fixture.writeLines(Fixture.turnLines(), to: file)
        let configuration = self.configuration()

        let first = CollectionRunner(configuration: configuration) { _ in }
        first.start()
        XCTAssertTrue(first.isRunning)

        // start() schedules an immediate asynchronous poll; do not assume the
        // timer callback has committed the first-sight baseline before stop().
        // A synchronous poll on the runner's serial queue joins that first scan.
        let initial = first.pollOnce()
        XCTAssertTrue(initial.errors.isEmpty, "\(initial.errors)")
        // A lease that could not be taken is reported here, not in `errors`:
        // without this line the next failure is only "no lease file".
        XCTAssertNil(
            first.unavailableReason, "\(first.unavailableReason ?? "nil")")
        XCTAssertEqual(try leaseHolderPID(configuration), Self.currentProcessID)

        // While that instance is alive, a second one must be refused rather than
        // sharing - or overwriting - the state directory.
        var fromContender: [CandidateDelivery] = []
        let contender = CollectionRunner(configuration: configuration) {
            fromContender.append(contentsOf: $0)
        }
        let blocked = contender.pollOnce()
        XCTAssertTrue(
            blocked.errors.contains { $0.contains("already owned") },
            "a second runner was not refused: \(blocked.errors)")
        XCTAssertNotNil(contender.unavailableReason)
        XCTAssertTrue(fromContender.isEmpty)

        // Normal termination gives the lease up, and the next instance resumes at
        // the stored position: nothing re-baselined, and it still reads what was
        // appended while the first one was stopped.
        first.stop()
        XCTAssertFalse(first.isRunning)
        try Fixture.writeLines(secondTurnLines(), to: file, append: true)

        var fromNext: [CandidateDelivery] = []
        let next = CollectionRunner(configuration: configuration) {
            fromNext.append(contentsOf: $0)
        }
        let report = next.pollOnce()
        XCTAssertTrue(report.errors.isEmpty, "\(report.errors)")
        XCTAssertEqual(report.baselinedFiles, 0)
        XCTAssertEqual(report.persistedCandidates, 1)
        XCTAssertEqual(
            Fixture.turns(fromNext.map(\.event)).map(\.answerText), ["answer two"])
        XCTAssertEqual(try leaseHolderPID(configuration), Self.currentProcessID)
        XCTAssertNotNil(next.statusSnapshot.pendingCount)
        next.stop()
    }

    // MARK: - SIGKILL of the holder -> kernel releases the flock -> recovery

    func testSIGKILLOfTheLeaseHolderReleasesTheLockAndCollectionResumes() throws {
        guard let python = Self.pythonExecutable() else {
            throw XCTSkip("the cross-process holder needs a python interpreter")
        }
        let file = mainFile()
        try Fixture.writeLines(Fixture.turnLines(), to: file)
        let configuration = self.configuration()

        // Seed a durable cursor plus accepted-and-marked candidates, then stop
        // normally, so the holder below takes over a directory that a live
        // collector had already used. A first-sight baseline is itself a durable
        // candidate, so the two polls leave [baseline, turn] delivered.
        var seeded: [CandidateDelivery] = []
        let first = CollectionRunner(configuration: configuration) {
            seeded.append(contentsOf: $0)
        }
        _ = first.pollOnce()
        try Fixture.writeLines(secondTurnLines(), to: file, append: true)
        XCTAssertEqual(first.pollOnce().persistedCandidates, 1)
        XCTAssertEqual(seeded.map(\.kind), [.baseline, .turn])
        first.stop()

        let state = configuration.stateDirectory.path
        let lock = lockFile(configuration).path
        let script = """
            import os, sys, time
            fd = os.open(sys.argv[2], os.O_CREAT | os.O_RDWR, 0o600)
            if os.name == "nt":
                import msvcrt
                # One byte at the same offset the collector locks (see
                # PlatformFile.leaseLockOffset), so either side refuses the
                # other. The pid at offset 0 stays readable meanwhile.
                os.lseek(fd, 1 << 20, os.SEEK_SET)
                msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)
            else:
                import fcntl
                fcntl.flock(fd, fcntl.LOCK_EX)
            report = os.path.join(sys.argv[1], "holder.pid")
            staging = report + ".tmp"
            with open(staging, "w") as handle:
                handle.write("%d\\n" % os.getpid())
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(staging, report)
            time.sleep(120)
            """
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: python)
        holder.arguments = ["-c", script, state, lock]
        holder.standardOutput = Pipe()
        holder.standardError = Pipe()
        try holder.run()
        defer {
            if holder.isRunning {
                Self.hardKill(holder)
            }
        }
        let pidFile = configuration.stateDirectory.appendingPathComponent("holder.pid")
        XCTAssertTrue(
            waitFor { FileManager.default.fileExists(atPath: pidFile.path) },
            "the helper process never reported owning the lock")
        let holderText = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let holderPID = try XCTUnwrap(
            Int32(holderText), "the helper reported no pid: \(holderText)")
        XCTAssertNotEqual(holderPID, Self.currentProcessID)

        let refused = CollectionRunner(configuration: configuration) { _ in }
        let refusedReport = refused.pollOnce()
        XCTAssertTrue(
            refusedReport.errors.contains { $0.contains("already owned") },
            "collection ran while another process owned the lock: "
                + "\(refusedReport.errors)")
        XCTAssertNotNil(refused.unavailableReason)
        refused.start()
        XCTAssertFalse(refused.isRunning)

        // SIGKILL: no unlock call, no deinit, no cleanup of any kind.
        Self.hardKill(holder)
        holder.waitUntilExit()

        // A new instance recovers, and recovers *at the stored position*: nothing
        // re-baselined, nothing re-collected, nothing delivered twice.
        var afterRecovery: [CandidateDelivery] = []
        let recovered = CollectionRunner(configuration: configuration) {
            afterRecovery.append(contentsOf: $0)
        }
        let report = recovered.pollOnce()
        XCTAssertTrue(report.errors.isEmpty, "\(report.errors)")
        XCTAssertEqual(report.baselinedFiles, 0)
        XCTAssertEqual(report.persistedCandidates, 0)
        XCTAssertEqual(report.duplicateCandidates, 0)
        XCTAssertTrue(afterRecovery.isEmpty)
        let owner = try leaseHolderPID(configuration)
        XCTAssertEqual(owner, Self.currentProcessID)
        XCTAssertNotEqual(owner, holderPID)
        XCTAssertEqual(recovered.statusSnapshot.pendingCount, 0)
        recovered.stop()
    }

    // MARK: - read-only source, isolated state, zero information space

    func testInboxRejectsSymlinkedStateDirectory() throws {
        let external = root.appendingPathComponent("external-state", isDirectory: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let linked = root.appendingPathComponent("linked-state", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: external)
        XCTAssertThrowsError(try CandidateInbox(directoryURL: linked).loadCursorState())
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: external.appendingPathComponent(CandidateInbox.databaseFileName).path))
    }

    func testInboxRejectsSymlinkedLegacyCursorWithoutChangingTarget() throws {
        let externalState = root.appendingPathComponent(
            "external-legacy-state", isDirectory: true)
        let externalCursor = externalState.appendingPathComponent("cursor.json")
        try FileCursorStore(directoryURL: externalState).save(
            CursorState(initializedAt: Date(timeIntervalSinceNow: -3600)))
        let original = try Data(contentsOf: externalCursor)

        let linkedState = root.appendingPathComponent(
            "linked-legacy-state", isDirectory: true)
        try FileManager.default.createDirectory(
            at: linkedState, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: linkedState.appendingPathComponent("cursor.json"),
            withDestinationURL: externalCursor)

        let inbox = CandidateInbox(directoryURL: linkedState)
        XCTAssertThrowsError(
            try inbox.loadCursorState(),
            "legacy migration must fail closed on a symlinked cursor")
        XCTAssertEqual(try Data(contentsOf: externalCursor), original)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: inbox.databaseURL.path),
            "a rejected legacy cursor must not create an empty authoritative inbox")
    }

    func testInboxRejectsSymlinkedSQLiteFileWithoutChangingTarget() throws {
        let external = root.appendingPathComponent("external-state", isDirectory: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let target = CandidateInbox(directoryURL: external)
        _ = try target.loadCursorState()
        // Keeping the source inbox open is intentional: reading the database
        // bytes must not require a test-only close API.
        let before = try Data(contentsOf: target.databaseURL)
        let linked = root.appendingPathComponent("linked-state", isDirectory: true)
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: linked.appendingPathComponent(CandidateInbox.databaseFileName),
            withDestinationURL: target.databaseURL)
        XCTAssertThrowsError(
            try CandidateInbox(directoryURL: linked).loadCursorState())
        XCTAssertEqual(try Data(contentsOf: target.databaseURL), before)
    }

    func testLeaseRejectsSymlinkedLockFileWithoutChangingTarget() throws {
        let state = root.appendingPathComponent("lock-state", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let external = root.appendingPathComponent("external-lock")
        let original = Data("do-not-change".utf8)
        try original.write(to: external)
        try FileManager.default.createSymbolicLink(
            at: state.appendingPathComponent(CollectionLease.lockFileName),
            withDestinationURL: external)
        XCTAssertThrowsError(try CollectionLease.acquire(directoryURL: state))
        XCTAssertEqual(try Data(contentsOf: external), original)
    }

    /// A non-regular entry planted at the lock name must be rejected by the
    /// no-follow open plus the post-open regular-file check — never block the
    /// runner, never write a pid line into it.
    ///
    /// A directory, not a FIFO: `mkfifo` does not exist on Windows, and the
    /// property under test (an entry that is not a regular file) is the same
    /// shape on every platform.
    func testLeaseRejectsANonRegularEntryWithoutWritingToIt() throws {
        let state = root.appendingPathComponent("nonregular-state", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let lock = state.appendingPathComponent(CollectionLease.lockFileName)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        let before = try FileManager.default.contentsOfDirectory(atPath: lock.path)

        XCTAssertThrowsError(
            try CollectionLease.acquire(directoryURL: state),
            "a directory at the lock name must be rejected after the open")

        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: lock.path), before,
            "nothing may be written into the entry that was refused")
    }

    func testCollectionReadsAStaticCopyAndWritesOnlyInsideItsOwnStateDirectory()
        throws {
        let configuration = self.configuration()
        var deliveries: [CandidateDelivery] = []
        let runner = CollectionRunner(configuration: configuration) {
            deliveries.append(contentsOf: $0)
        }
        // Freeze the initialization instant with no transcript present, then drop
        // the static copy in, so the collector is proven to read a file created
        // after it started instead of skipping it.
        XCTAssertTrue(runner.pollOnce().errors.isEmpty)
        let file = mainFile()
        try Fixture.writeLines(Fixture.turnLines(), to: file)
        let firstRead = runner.pollOnce()
        XCTAssertEqual(firstRead.newFilesFromStart, 1)
        // A brand-new file yields two durable candidates: the first-sight
        // baseline record and the completed turn.
        XCTAssertEqual(firstRead.persistedCandidates, 2)
        XCTAssertEqual(deliveries.map(\.kind), [.baseline, .turn])

        try Fixture.writeLines(secondTurnLines(), to: file, append: true)
        let writtenLines = Fixture.turnLines() + secondTurnLines()
        let expectedData = Data((writtenLines.map { $0 + "\n" }.joined()).utf8)
        let before = try fingerprintTree(project)

        let secondRead = runner.pollOnce()
        XCTAssertEqual(secondRead.persistedCandidates, 1)
        XCTAssertEqual(deliveries.count, 3)
        XCTAssertEqual(
            try fingerprintTree(project), before,
            "the collector changed the transcript copy")
        XCTAssertEqual(try Data(contentsOf: file), expectedData)
        runner.stop()

        // Paired control for the read-only claim: the same fingerprint must be
        // able to see a write, so the equality above is evidence and not an
        // assertion that can never fail.
        try Fixture.writeLines([Fixture.userLine(uuid: "u-9", text: "control")], to: file)
        XCTAssertNotEqual(try fingerprintTree(project), before)

        // Only these exact names may exist in the state directory; the check is a
        // plain listing against an allow-list, not a prefix match.
        let database = CandidateInbox.databaseFileName
        let unexpected = try unexpectedStateEntries(
            in: configuration.stateDirectory,
            allowed: [
                database, "\(database)-wal", "\(database)-shm", "\(database)-journal",
                CollectionLease.lockFileName,
            ])
        XCTAssertEqual(
            unexpected, [], "unexpected files in the collector state directory: "
                + "\(unexpected)")

        // Paired control: a file that hides behind the database name's prefix must
        // still be reported, which is why the allow-list is exact.
        let lookalike = configuration.stateDirectory
            .appendingPathComponent("\(database)-lookalike")
        try Data("control".utf8).write(to: lookalike)
        XCTAssertEqual(
            try unexpectedStateEntries(
                in: configuration.stateDirectory,
                allowed: [
                    database, "\(database)-wal", "\(database)-shm", "\(database)-journal",
                    CollectionLease.lockFileName,
                ]),
            ["\(database)-lookalike"])
        try FileManager.default.removeItem(at: lookalike)

        // And no information-space store appears anywhere under the test root.
        // This package has no IS dependency; the claim is checked against the
        // known IS store names, not assumed.
        let strays = informationSpaceStores(under: root)
        XCTAssertEqual(strays, [], "information-space writes appeared: \(strays)")

        // Paired control for that claim too: a planted store and its sidecar must
        // both be visible to the same scan.
        let planted = [
            root.appendingPathComponent("vericarry.sqlite3"),
            root.appendingPathComponent("vericarry.sqlite3-wal"),
        ]
        for url in planted { try Data("control".utf8).write(to: url) }
        XCTAssertEqual(
            informationSpaceStores(under: root).map {
                URL(fileURLWithPath: $0).lastPathComponent
            }.sorted(),
            ["vericarry.sqlite3", "vericarry.sqlite3-wal"])
        for url in planted { try FileManager.default.removeItem(at: url) }
        XCTAssertEqual(informationSpaceStores(under: root), [])
    }

    /// Entries of `directory` that the collector is not allowed to leave behind.
    private func unexpectedStateEntries(
        in directory: URL, allowed: Set<String>
    ) throws -> [String] {
        try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ).map(\.lastPathComponent).filter { !allowed.contains($0) }.sorted()
    }

    /// Paths under `directory` matching the names the product uses for its
    /// authoritative ES/IS database (plus its SQLite sidecars) and the older
    /// `information-space` naming. This is a known-name scan, not a general
    /// classifier: it can only show that no store named like this was written.
    private func informationSpaceStores(under directory: URL) -> [String] {
        let names: Set<String> = [
            "vericarry.sqlite3", "vericarry.sqlite3-wal",
            "vericarry.sqlite3-shm", "vericarry.sqlite3-journal",
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: nil
        ) else { return [] }
        return enumerator.compactMap { item in
            guard let url = item as? URL else { return nil }
            guard names.contains(url.lastPathComponent)
                || url.path.contains("information-space") else { return nil }
            return url.path
        }.sorted()
    }

    func testQuarantineRejectsSymlinkedQuarantineDirectoryWithoutMovingState() throws {
        let state = root.appendingPathComponent("quarantine-symlink-state", isDirectory: true)
        let outside = root.appendingPathComponent("quarantine-outside", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        let database = state.appendingPathComponent(CandidateInbox.databaseFileName)
        let databaseBytes = Data("state-must-stay-in-place".utf8)
        try databaseBytes.write(to: database)
        let externalSentinel = outside.appendingPathComponent("sentinel")
        let externalBytes = Data("external-target-must-not-change".utf8)
        try externalBytes.write(to: externalSentinel)
        try FileManager.default.createSymbolicLink(
            at: state.appendingPathComponent("quarantine", isDirectory: true),
            withDestinationURL: outside)

        XCTAssertThrowsError(try CandidateInbox(directoryURL: state).quarantine())
        XCTAssertEqual(try Data(contentsOf: database), databaseBytes)
        XCTAssertEqual(try Data(contentsOf: externalSentinel), externalBytes)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: state.appendingPathComponent(".quarantine-intent").path))
    }

    func testFreshInboxCompletesInterruptedQuarantineBeforeLegacyDiscoveryOrSQLiteOpen() throws {
        let state = root.appendingPathComponent("quarantine-recovery-state", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let names = [
            CandidateInbox.databaseFileName,
            "\(CandidateInbox.databaseFileName)-wal",
            "\(CandidateInbox.databaseFileName)-shm",
            "\(CandidateInbox.databaseFileName)-journal",
            CandidateInbox.legacyCursorFileName,
        ]
        var expected: [String: Data] = [:]
        for name in names {
            let bytes = Data("quarantine-payload-\(name)".utf8)
            expected[name] = bytes
            try bytes.write(to: state.appendingPathComponent(name))
        }

        let first = CandidateInbox(directoryURL: state)
        do {
            try first.quarantine(afterMove: { name in
                if name == CandidateInbox.databaseFileName {
                    throw NSError(
                        domain: "CollectionLifecycleTests",
                        code: 91,
                        userInfo: [NSLocalizedDescriptionKey: "injected interruption after first move"])
                }
            })
            XCTFail("the injected interruption must abort the quarantine")
        } catch {
            // The failure has to be the injected one: any other error means the
            // quarantine stopped before its first rename, and the assertions
            // below would then be reading a state the test never produced.
            XCTAssertEqual(
                (error as NSError).code, 91,
                "quarantine stopped before the injected interruption: \(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: state.appendingPathComponent(CandidateInbox.databaseFileName).path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: state.appendingPathComponent("\(CandidateInbox.databaseFileName)-wal").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: state.appendingPathComponent(".quarantine-intent").path))

        let fresh = CandidateInbox(directoryURL: state)
        XCTAssertNil(
            try fresh.loadCursorState(),
            "recovery must move the remaining legacy state before creating a fresh inbox")
        let quarantineRoot = state.appendingPathComponent("quarantine", isDirectory: true)
        let destinations = try FileManager.default.contentsOfDirectory(
            at: quarantineRoot, includingPropertiesForKeys: nil)
        XCTAssertEqual(destinations.count, 1)
        let destination = try XCTUnwrap(destinations.first)
        for name in names {
            XCTAssertEqual(
                try Data(contentsOf: destination.appendingPathComponent(name)),
                expected[name],
                "the interrupted quarantine must retain the exact \(name) bytes")
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: state.appendingPathComponent(".quarantine-intent").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: state.appendingPathComponent(CandidateInbox.databaseFileName).path),
            "only after recovery may a fresh authoritative SQLite inbox be created")
    }


}
