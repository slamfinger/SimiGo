import XCTest
import SimiGoRuntimeContract
@testable import SimiGo

/// Unit tests for the env-bootstrap entry and the database interface:
/// - fail-closed semantics of evaluate (env gating, absolute workroot requirement);
/// - blank DB creation + work-root registration round-trip (new DB → upsertRoot → reopen);
/// - stableRootID is stable across runs.
final class EnvBootstrapEntryTests: XCTestCase {

    // MARK: - evaluate

    func testEvaluateGating() {
        XCTAssertFalse(EnvBootstrapEntry.evaluate(env: [:]).requested)
        XCTAssertFalse(
            EnvBootstrapEntry
                .evaluate(env: ["SIMIGO_ENV_BOOTSTRAP": ""]).requested)
        let ok = EnvBootstrapEntry.evaluate(env: ["SIMIGO_ENV_BOOTSTRAP": "1"])
        XCTAssertTrue(ok.requested)
        XCTAssertTrue(ok.valid)
        XCTAssertNil(ok.error)

        let relative = EnvBootstrapEntry.evaluate(
            env: ["SIMIGO_ENV_BOOTSTRAP": "1", "SIMIGO_WORKROOT": "relative/path"])
        XCTAssertTrue(relative.requested)
        XCTAssertFalse(relative.valid)
        XCTAssertNotNil(relative.error)

        let absolute = EnvBootstrapEntry.evaluate(
            env: ["SIMIGO_ENV_BOOTSTRAP": "1", "SIMIGO_WORKROOT": "/tmp/somewhere"])
        XCTAssertTrue(absolute.valid)
    }

    // MARK: - Database interface round-trip

    func testFreshDatabaseCreationAndWorkRootRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("envboot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("simigo.sqlite3")

        // Blank creation.
        XCTAssertFalse(FileManager.default.fileExists(atPath: dbURL.path))
        let db = try ESISDatabase(url: dbURL, createIfNeeded: true)
        try db.runMigrations()
        XCTAssertTrue(FileManager.default.fileExists(atPath: dbURL.path))
        let schema = try db.schemaVersion()
        XCTAssertGreaterThanOrEqual(schema, 3)

        // Work-root registration, then read back from a fresh handle.
        let workPath = "/tmp/simigo-work-\(UUID().uuidString)"
        let rootID = "work-" + EnvManager.stableRootID(forPath: workPath)
        try db.upsertRoot(
            rootID: rootID, category: "work",
            displayName: workPath, locatorType: "path", status: "registered")
        let reopened = try ESISDatabase(url: dbURL, createIfNeeded: false)
        let roots = try reopened.listRoots()
        XCTAssertTrue(roots.contains { $0.rootID == rootID && $0.category == "work" },
                      "registered work root must survive a reopen: \(roots)")

        // Existing databases are never blanked by createIfNeeded.
        _ = try ESISDatabase(url: dbURL, createIfNeeded: true)
        let after = try ESISDatabase(url: dbURL, createIfNeeded: false)
        XCTAssertTrue(try after.listRoots().contains { $0.rootID == rootID })
    }

    /// Reinstall: an existing database can only be opened, never replaced with an empty one.
    @MainActor
    func testReinstallOpensTheExistingDatabaseInsteadOfReplacingIt() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("envboot-reinstall-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("simigo.sqlite3")

        // First build an "old install": one registered work root.
        do {
            let seed = try ESISDatabase(url: dbURL, createIfNeeded: true)
            try seed.runMigrations()
            try seed.upsertRoot(
                rootID: "work-seeded", category: "work",
                displayName: "/tmp/seeded", locatorType: "path", status: "registered")
            seed.close()
        }
        let inodeBefore = try XCTUnwrap(
            (try FileManager.default.attributesOfItem(atPath: dbURL.path))[.systemFileNumber]
                as? NSNumber)

        // The reinstall path (first-run wizard step 3) bootstraps again at the same path.
        let report = EnvManager.shared.bootstrapFreshDatabase(workRoot: nil, url: dbURL)
        XCTAssertEqual(report["status"] as? String, "existing", "\(report)")
        XCTAssertEqual(report["database_replaced"] as? Bool, false, "\(report)")

        let inodeAfter = try XCTUnwrap(
            (try FileManager.default.attributesOfItem(atPath: dbURL.path))[.systemFileNumber]
                as? NSNumber)
        XCTAssertEqual(inodeAfter, inodeBefore, "重装不得替换数据库文件本身")

        let reopened = try ESISDatabase(url: dbURL, createIfNeeded: false)
        XCTAssertTrue(try reopened.listRoots().contains { $0.rootID == "work-seeded" },
                      "重装前写入的行必须活过重装")
    }

    func testBinaryDownloaderRejectsOversizedDownloadedFile() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("binary-download-limit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.bin")
        let destination = directory.appendingPathComponent("staged.bin")
        try Data(repeating: 0x41, count: 9).write(to: source)

        let downloader = BinaryDownloader(
            destination: destination, maximumBytes: 8,
            configuration: Self.stallingDownloadConfiguration(), progress: { _, _ in })
        let transfer = Task {
            try await downloader.run(url: URL(string: "https://127.0.0.1/unused")!)
        }
        let started = expectation(
            forNotification: BinaryDownloadStallingURLProtocol.didStart,
            object: nil)
        await fulfillment(of: [started], timeout: 2)
        downloader.finishDownloadedFile(at: source, statusCode: 200)

        do {
            _ = try await transfer.value
            XCTFail("expected the 9-byte file to exceed the 8-byte limit")
        } catch let error as BinaryDownloaderError {
            guard case .maximumSizeExceeded(let limit, let actual) = error else {
                return XCTFail("unexpected downloader error: \(error)")
            }
            XCTAssertEqual(limit, 8)
            XCTAssertEqual(actual, 9)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testBinaryDownloaderCancellationWinsAgainstLateFinishCallback() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("binary-download-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("late.bin")
        let destination = directory.appendingPathComponent("staged.bin")
        try Data(repeating: 0x42, count: 32).write(to: source)

        let downloader = BinaryDownloader(
            destination: destination, maximumBytes: 1024,
            configuration: Self.stallingDownloadConfiguration(), progress: { _, _ in })
        let transfer = Task {
            try await downloader.run(url: URL(string: "https://127.0.0.1/unused")!)
        }
        let started = expectation(
            forNotification: BinaryDownloadStallingURLProtocol.didStart,
            object: nil)
        await fulfillment(of: [started], timeout: 2)
        transfer.cancel()

        do {
            _ = try await transfer.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
            // Expected.
        }
        // Simulate a URLSession finish callback that was queued before cancellation completed.
        downloader.finishDownloadedFile(at: source, statusCode: 200)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testBinaryDownloaderTreatsFileSizeMetadataFailureAsError() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("binary-download-metadata-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = directory.appendingPathComponent("missing.bin")
        let destination = directory.appendingPathComponent("staged.bin")

        let downloader = BinaryDownloader(
            destination: destination, maximumBytes: 1024,
            configuration: Self.stallingDownloadConfiguration(), progress: { _, _ in })
        let transfer = Task {
            try await downloader.run(url: URL(string: "https://download.test/metadata")!)
        }
        let started = expectation(
            forNotification: BinaryDownloadStallingURLProtocol.didStart, object: nil)
        await fulfillment(of: [started], timeout: 2)
        downloader.finishDownloadedFile(at: missing, statusCode: 200)

        do {
            _ = try await transfer.value
            XCTFail("a missing file-size value must not be converted into a zero-byte success")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testBinaryDownloaderDoesNotDeleteExistingStagingDestination() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("binary-download-existing-stage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.bin")
        let destination = directory.appendingPathComponent("staged.bin")
        let original = Data("keep-existing-stage".utf8)
        try Data("new-download".utf8).write(to: source)
        try original.write(to: destination)

        let downloader = BinaryDownloader(
            destination: destination, maximumBytes: 1024,
            configuration: Self.stallingDownloadConfiguration(), progress: { _, _ in })
        let transfer = Task {
            try await downloader.run(url: URL(string: "https://download.test/existing")!)
        }
        let started = expectation(
            forNotification: BinaryDownloadStallingURLProtocol.didStart, object: nil)
        await fulfillment(of: [started], timeout: 2)
        downloader.finishDownloadedFile(at: source, statusCode: 200)

        do {
            _ = try await transfer.value
            XCTFail("an existing staging destination must not be overwritten")
        } catch let error as BinaryDownloaderError {
            XCTAssertEqual(error, .destinationAlreadyExists)
        }
        XCTAssertEqual(try Data(contentsOf: destination), original)
    }

    func testInstallAtomicallyPreservesExistingBinaryWhenStagedSourceIsMissing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("binary-install-missing-source-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("missing-staged-binary")
        let target = directory.appendingPathComponent("installed-binary")
        let original = Data("preserve-previous-release".utf8)
        try original.write(to: target)

        XCTAssertThrowsError(
            try BinaryDownloader.installAtomically(stagedAt: source, to: target))

        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testInstallAtomicallyReplacesExistingBinaryWithoutDeleteWindow() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("binary-install-atomic-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("new-binary")
        let target = directory.appendingPathComponent("installed-binary")
        try Data("old-version".utf8).write(to: target)
        try Data("new-version".utf8).write(to: source)

        try BinaryDownloader.installAtomically(stagedAt: source, to: target)

        XCTAssertEqual(try Data(contentsOf: target), Data("new-version".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(permissions.map { $0 & 0o777 }, 0o755)
    }

    func testBinaryDownloaderRejectsInvalidLimitBeforeStarting() async {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("invalid-download-\(UUID().uuidString)")
        do {
            _ = try await BinaryDownloader.download(
                from: URL(string: "https://127.0.0.1/unused")!,
                to: destination, maximumBytes: 0, progress: { _, _ in })
            XCTFail("expected an invalid limit error")
        } catch let error as BinaryDownloaderError {
            XCTAssertEqual(error, .invalidMaximumBytes)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    private static func stallingDownloadConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BinaryDownloadStallingURLProtocol.self]
        return configuration
    }

    func testStableRootIDIsDeterministic() {
        XCTAssertEqual(
            EnvManager.stableRootID(forPath: "/a/b/c"),
            EnvManager.stableRootID(forPath: "/a/b/c"))
        XCTAssertNotEqual(
            EnvManager.stableRootID(forPath: "/a/b/c"),
            EnvManager.stableRootID(forPath: "/a/b/d"))
    }
}


private final class BinaryDownloadStallingURLProtocol: URLProtocol {
    static let didStart = Notification.Name("BinaryDownloadStallingURLProtocol.didStart")

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        NotificationCenter.default.post(name: Self.didStart, object: nil)
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "1048576"])
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Deliberately do not finish: the caller controls completion/cancellation.
    }

    override func stopLoading() {}
}
