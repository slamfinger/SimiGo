import Foundation
import XCTest
@testable import SimiGoTray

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
            "LlamaServerBin": "C:\\simigo\\llama-server.exe",
        ])

        let settings = ShellSettings.load(environment: ["SIMIGO_HOME": root.path])

        XCTAssertEqual(settings.port, 8123)
        XCTAssertEqual(settings.modelPath, "C:\\models\\tiny.gguf")
        XCTAssertEqual(settings.engineBinary, "C:\\simigo\\llama-server.exe")
    }

    func testMissingConfigYieldsTheHostDefaults() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let settings = ShellSettings.load(environment: ["SIMIGO_HOME": root.path])

        XCTAssertEqual(settings.port, 8000)
        XCTAssertEqual(settings.modelPath, "")
        XCTAssertEqual(settings.engineBinary, "")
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

        var settings = ShellSettings.load(environment: ["SIMIGO_HOME": root.path])
        settings.port = 8123
        settings.modelPath = "C:\\models\\tiny.gguf"
        settings.engineBinary = "C:\\simigo\\llama-server.exe"
        try settings.save(environment: ["SIMIGO_HOME": root.path])

        let data = try Data(contentsOf: root.appendingPathComponent("config.json"))
        let saved = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        let savedSettings = try XCTUnwrap(saved["settings"] as? [String: Any])
        XCTAssertEqual(savedSettings["APIPort"] as? String, "8123")
        XCTAssertEqual(savedSettings["LLaMAModelPath"] as? String, "C:\\models\\tiny.gguf")
        XCTAssertEqual(
            savedSettings["LlamaServerBin"] as? String, "C:\\simigo\\llama-server.exe")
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
            try ShellSettings(port: 8123).save(environment: ["SIMIGO_HOME": root.path])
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
            try ShellSettings(port: 0).save(environment: ["SIMIGO_HOME": root.path])
        ) { error in
            XCTAssertEqual(error as? ShellSettingsError, .invalidPort(0))
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("config.json").path))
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
