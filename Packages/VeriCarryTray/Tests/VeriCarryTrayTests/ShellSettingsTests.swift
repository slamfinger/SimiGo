import Foundation
import XCTest
@testable import VeriCarryTray

/// The shell's settings window edits the host's keys in the one `config.json`.
/// These tests pin the two things that make that safe: the rest of the file
/// survives a save, and a file that does not parse is not overwritten.
final class ShellSettingsTests: XCTestCase {

    func testLoadReadsTheHostKeysFromConfig() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig(in: root, settings: [
            "APIPort": "8123",
            "LLaMAModelPath": "C:\\models\\tiny.gguf",
            "LlamaServerBin": "C:\\vericarry\\llama-server.exe",
        ])

        let settings = ShellSettings.load(environment: ["VERICARRY_HOME": root.path])

        XCTAssertEqual(settings.port, 8123)
        XCTAssertEqual(settings.modelPath, "C:\\models\\tiny.gguf")
        XCTAssertEqual(settings.engineBinary, "C:\\vericarry\\llama-server.exe")
    }

    func testMissingConfigYieldsTheHostDefaults() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let settings = ShellSettings.load(environment: ["VERICARRY_HOME": root.path])

        XCTAssertEqual(settings.port, 8000)
        XCTAssertEqual(settings.modelPath, "")
        XCTAssertEqual(settings.engineBinary, "")
    }

    /// The Windows and Linux settings windows offer both listen modes; the
    /// value they write is the key `PortableHost.Configuration` reads.
    func testLANListenModeSurvivesSaveAndLoad() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = ShellSettings.load(environment: ["VERICARRY_HOME": root.path])
        settings.listenMode = .lan
        try settings.save(environment: ["VERICARRY_HOME": root.path])

        let reloaded = ShellSettings.load(environment: ["VERICARRY_HOME": root.path])
        XCTAssertEqual(reloaded.listenMode, .lan)

        let data = try Data(contentsOf: root.appendingPathComponent("config.json"))
        let document = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        let raw = try XCTUnwrap(document["settings"] as? [String: Any])
        XCTAssertEqual(raw["APIListenMode"] as? String, "lan")
    }

    /// A save must not become a second owner of the file: `models`, `tuning`
    /// and unrelated settings keys stay exactly as they were.
    func testSavePreservesTheRestOfTheDocument() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let document: [String: Any] = [
            "version": 3,
            "settings": ["APIPort": "8000", "SelectedEngine": "llamaCpp"],
            "models": ["m": ["temperature": 0.2]],
            "tuning": ["digestHeadChars": 900],
        ]
        try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted])
            .write(to: root.appendingPathComponent("config.json"))

        var settings = ShellSettings.load(environment: ["VERICARRY_HOME": root.path])
        settings.port = 8123
        settings.modelPath = "C:\\models\\tiny.gguf"
        settings.engineBinary = "C:\\vericarry\\llama-server.exe"
        try settings.save(environment: ["VERICARRY_HOME": root.path])

        let data = try Data(contentsOf: root.appendingPathComponent("config.json"))
        let saved = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        let savedSettings = try XCTUnwrap(saved["settings"] as? [String: Any])
        XCTAssertEqual(savedSettings["APIPort"] as? String, "8123")
        XCTAssertEqual(savedSettings["LLaMAModelPath"] as? String, "C:\\models\\tiny.gguf")
        XCTAssertEqual(
            savedSettings["LlamaServerBin"] as? String, "C:\\vericarry\\llama-server.exe")
        XCTAssertEqual(savedSettings["SelectedEngine"] as? String, "llamaCpp")
        let models = try XCTUnwrap(saved["models"] as? [String: Any])
        let model = try XCTUnwrap(models["m"] as? [String: Any])
        XCTAssertEqual(model["temperature"] as? Double, 0.2)
        let tuning = try XCTUnwrap(saved["tuning"] as? [String: Any])
        XCTAssertEqual(tuning["digestHeadChars"] as? Int, 900)
        XCTAssertEqual(saved["version"] as? Int, 3)
    }

    func testSaveRefusesToOverwriteAnUnparseableFile() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("config.json")
        let original = Data("{ not json".utf8)
        try original.write(to: url)

        XCTAssertThrowsError(
            try ShellSettings(port: 8123).save(environment: ["VERICARRY_HOME": root.path])
        ) { error in
            guard case ShellSettingsError.unreadableConfig = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testSaveRejectsAnOutOfRangePort() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertThrowsError(
            try ShellSettings(port: 0).save(environment: ["VERICARRY_HOME": root.path])
        ) { error in
            XCTAssertEqual(error as? ShellSettingsError, .invalidPort(0))
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("config.json").path))
    }

    func testLoadReadsTheShellKeysTheAppWrites() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let profiles = """
        [{"id":"p1","name":"Cloud","baseURL":"https://api.example.com/v1","model":"m1"},
         {"id":"p2","name":"Second","baseURL":"http://127.0.0.1:9/v1","model":"m2","wire":"responses"}]
        """
        try writeConfig(in: root, settings: [
            "APIListenMode": "lan",
            "vericarry.traceDiagnostics": "1",
            "CloudAPIProfiles": profiles,
        ])

        let settings = ShellSettings.load(environment: ["VERICARRY_HOME": root.path])

        XCTAssertEqual(settings.listenMode, .lan)
        XCTAssertEqual(settings.diagnostics, true)
        XCTAssertEqual(settings.cloudProfiles.count, 2)
        // A profile written before the wire field existed defaults to chat.
        XCTAssertEqual(settings.cloudProfiles[0].wire, .chat)
        XCTAssertEqual(settings.cloudProfiles[1].wire, .responses)
        XCTAssertEqual(settings.cloudProfiles[1].model, "m2")
    }

    func testLoadFallsBackToTheSingularCloudProfile() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig(in: root, settings: [
            "CloudAPIProfile": """
            {"id":"p1","name":"Cloud","baseURL":"https://api.example.com/v1","model":"m1"}
            """,
        ])

        let settings = ShellSettings.load(environment: ["VERICARRY_HOME": root.path])

        XCTAssertEqual(settings.cloudProfiles.map(\.id), ["p1"])
        XCTAssertEqual(settings.cloudProfiles[0].wire, .chat)
    }

    func testSaveWritesExtendedKeysAndMirrorsTheLastProfile() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = ShellSettings(port: 8222)
        settings.listenMode = .lan
        settings.diagnostics = false
        settings.cloudProfiles = [
            .init(id: "p1", name: " Cloud ", baseURL: " https://api.example.com/v1 ",
                  model: " m1 ", wire: .chat),
            .init(id: "p2", name: "Second", baseURL: "https://api.example.com/v1",
                  model: "m2", wire: .anthropic),
        ]
        let env = ["VERICARRY_HOME": root.path]
        try settings.save(environment: env)

        let saved = ShellSettings.load(environment: env)
        XCTAssertEqual(saved.listenMode, .lan)
        XCTAssertEqual(saved.diagnostics, false)
        XCTAssertEqual(saved.cloudProfiles, [
            .init(id: "p1", name: "Cloud", baseURL: "https://api.example.com/v1",
                  model: "m1", wire: .chat),
            .init(id: "p2", name: "Second", baseURL: "https://api.example.com/v1",
                  model: "m2", wire: .anthropic),
        ])
        let data = try Data(contentsOf: root.appendingPathComponent("config.json"))
        let document = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rawSettings = try XCTUnwrap(document["settings"] as? [String: Any])
        XCTAssertEqual(rawSettings["APIListenMode"] as? String, "lan")
        XCTAssertEqual(rawSettings["vericarry.traceDiagnostics"] as? String, "0")
        let mirrored = try XCTUnwrap(rawSettings["CloudAPIProfile"] as? String)
        let profile = try JSONDecoder().decode(
            ShellSettings.CloudProfile.self, from: Data(mirrored.utf8))
        XCTAssertEqual(profile.id, "p2")
    }

    func testCloudProfileValidationMatchesTheHostRule() throws {
        let valid = ShellSettings.CloudProfile(
            name: "Cloud", baseURL: "https://api.example.com/v1", model: "m")
        XCTAssertNoThrow(try valid.validate())

        let badURLs = [
            "ftp://api.example.com/v1",
            "http://api.example.com/v1",
            "https://api.example.com/v1?key=1",
            "https://api.example.com/v1#frag",
            "https://user:pass@api.example.com/v1",
        ]
        for url in badURLs {
            var profile = valid
            profile.baseURL = url
            XCTAssertThrowsError(try profile.validate(), url)
        }
        var missingModel = valid
        missingModel.model = " "
        XCTAssertThrowsError(try missingModel.validate())
    }

    func testAPIKeysLiveInTheCredentialStoreNotInConfig() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let env = [
            "VERICARRY_HOME": root.path,
            "VERICARRY_SECRET_BACKEND": "file",
        ]

        XCTAssertFalse(ShellSettings.hasAPIKey(forProfileID: "p1", environment: env))
        try ShellSettings.saveAPIKey("sk-test", forProfileID: "p1", environment: env)
        XCTAssertTrue(ShellSettings.hasAPIKey(forProfileID: "p1", environment: env))
        XCTAssertEqual(ShellSettings.apiKey(forProfileID: "p1", environment: env), "sk-test")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("config.json").path))

        try ShellSettings.deleteAPIKey(forProfileID: "p1", environment: env)
        XCTAssertFalse(ShellSettings.hasAPIKey(forProfileID: "p1", environment: env))
        XCTAssertThrowsError(
            try ShellSettings.saveAPIKey("  ", forProfileID: "p1", environment: env))
    }

    // MARK: - Fixtures

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shell-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func writeConfig(in root: URL, settings: [String: String]) throws {
        let document: [String: Any] = ["version": 3, "settings": settings]
        try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted])
            .write(to: root.appendingPathComponent("config.json"))
    }
}
