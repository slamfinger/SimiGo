import XCTest

@testable import SimiGo

/// `config/config.json` is the only owner of parameters. These pin the four
/// behaviours the migration depends on: legacy values move in and leave the
/// plist, the file is the source of truth across launches, a hand-edit is seen
/// without a restart, and an unreadable file is kept rather than overwritten.
final class ConfigStoreTests: XCTestCase {
    private var root: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("config-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suiteName = "config-store-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }

    private var fileURL: URL {
        root.appendingPathComponent("config/config.json")
    }

    func testWritesToConfigFileAndSurvivesReload() throws {
        let first = ConfigStore(root: root, defaults: defaults)
        first.set("lan", for: .apiListenMode)

        XCTAssertEqual(first.fileURL.standardizedFileURL, fileURL.standardizedFileURL)
        let permissions = try FileManager.default
            .attributesOfItem(atPath: fileURL.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)

        let second = ConfigStore(root: root, defaults: defaults)
        XCTAssertEqual(second.string(for: .apiListenMode), "lan")
    }

    func testUnsetValueFallsBackToDeclaredDefault() {
        let store = ConfigStore(root: root, defaults: defaults)
        XCTAssertEqual(store.string(for: .apiPort), AppKey.apiPort.defaultValue)
        XCTAssertNil(store.string(for: .modelPath))
    }

    func testMigrationMovesLegacyValuesOutOfPlist() throws {
        defaults.set("192.168.0.9", forKey: AppKey.bonjourName.rawValue)
        // `@AppStorage` Bool and the old Int writes arrive as NSNumber, not String.
        defaults.set(true, forKey: AppKey.traceDiagnostics.rawValue)
        defaults.set(8090, forKey: AppKey.sourceTimeExportDirectory.rawValue)

        var config = ModelConfig()
        config.ctxSize = 32768
        defaults.set(try JSONEncoder().encode(config),
                     forKey: ConfigStore.modelPrefix + "Ornith-35B")

        let store = ConfigStore(root: root, defaults: defaults)
        XCTAssertEqual(store.string(for: .bonjourName), "192.168.0.9")
        XCTAssertEqual(store.string(for: .traceDiagnostics), "1")
        XCTAssertEqual(store.string(for: .sourceTimeExportDirectory), "8090")
        XCTAssertEqual(store.modelConfig(named: "Ornith-35B")?.ctxSize, 32768)

        // One owner: the legacy keys are gone, the values live on disk.
        XCTAssertNil(defaults.object(forKey: AppKey.bonjourName.rawValue))
        XCTAssertNil(defaults.object(forKey: ConfigStore.modelPrefix + "Ornith-35B"))
        let reloaded = ConfigStore(root: root, defaults: defaults)
        XCTAssertEqual(reloaded.modelConfig(named: "Ornith-35B")?.ctxSize, 32768)
    }

    func testTuningDefaultsAndOverrides() throws {
        let store = ConfigStore(root: root, defaults: defaults)
        XCTAssertEqual(store.tuning.idleUnloadSeconds, 30)
        XCTAssertEqual(store.tuning.prefillStepChunks, [2048, 1024, 512])

        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"tuning": {"idleUnloadSeconds": 12}}"#.utf8).write(to: fileURL)

        // A trimmed file is a supported shape, not a corrupt one.
        XCTAssertEqual(store.tuning.idleUnloadSeconds, 12)
        XCTAssertEqual(store.tuning.sseHeartbeatSeconds, 5)
        XCTAssertEqual(store.string(for: .apiPort), AppKey.apiPort.defaultValue)
    }

    func testHandEditIsPickedUpWithoutRestart() throws {
        let store = ConfigStore(root: root, defaults: defaults)
        store.set("localhost", for: .apiListenMode)

        var document = try JSONDecoder().decode(
            ConfigStore.Document.self, from: Data(contentsOf: fileURL))
        document.settings[AppKey.apiListenMode.rawValue] = "lan"
        document.settings[AppKey.apiPort.rawValue] = "8099"
        try JSONEncoder().encode(document).write(to: fileURL)
        // Same-second writes can share an mtime; the size change still differs.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(1)], ofItemAtPath: fileURL.path)

        XCTAssertEqual(store.string(for: .apiListenMode), "lan")
        XCTAssertEqual(store.string(for: .apiPort), "8099")
    }

    func testUnreadableFileIsKeptAndDefaultsStillWork() throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: fileURL)

        let store = ConfigStore(root: root, defaults: defaults)
        XCTAssertEqual(store.string(for: .apiPort), AppKey.apiPort.defaultValue)

        let kept = try FileManager.default.contentsOfDirectory(
            atPath: fileURL.deletingLastPathComponent().path)
        XCTAssertTrue(kept.contains { $0.hasPrefix("config.corrupt-") }, "\(kept)")
    }
}
