import Foundation
import XCTest
import VeriCarryRuntimeContract
import VeriCarryInferenceHost
@testable import VeriCarryHTTPServer

/// The portable host reads the same `config.json` the app writes, and the
/// environment still wins. Both halves matter: without the first, an operator on
/// Windows or Linux has to learn a second vocabulary for settings the file
/// already holds; without the second, a CI lane cannot pin a port.
final class PortableHostConfigTests: XCTestCase {

    func testConfigFileSuppliesPortModelAndBinary() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try makeModel(in: root)
        let port = 8111
        try writeConfig(in: root, settings: [
            "APIPort": "\(port)",
            "LLaMAModelPath": model.path,
            "LlamaServerBin": CommandLine.arguments[0],
        ])

        let configuration = try PortableHost.Configuration(
            environment: ["VERICARRY_HOME": root.path])

        XCTAssertEqual(configuration.port, port)
        let engine = try XCTUnwrap(configuration.engine)
        XCTAssertEqual(engine.modelPath, model.path)
        // The test runner itself: an executable on every lane, so the check is
        // about the value coming from the file, not about a real llama.cpp.
        XCTAssertEqual(engine.binary, CommandLine.arguments[0])
        XCTAssertEqual(engine.contextSize, 8192)
        XCTAssertEqual(engine.gpuLayers, 99)
    }

    func testEnvironmentOverridesTheFile() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fromFile = try makeModel(in: root)
        let fromEnvironment = try makeModel(in: root)
        try writeConfig(in: root, settings: [
            "APIPort": "8111",
            "LLaMAModelPath": fromFile.path,
            "LlamaServerBin": CommandLine.arguments[0],
        ])

        let configuration = try PortableHost.Configuration(environment: [
            "VERICARRY_HOME": root.path,
            "VERICARRY_HTTP_PORT": "8222",
            "VERICARRY_ENGINE_GGUF": fromEnvironment.path,
        ])

        XCTAssertEqual(configuration.port, 8222)
        XCTAssertEqual(configuration.engine?.modelPath, fromEnvironment.path)
    }

    /// A number where the app writes a string is a plausible hand edit. The
    /// app's own migration stringifies numbers, so the host must too — otherwise
    /// the port silently falls back to 8000.
    func testNumericSettingIsReadAsItsText() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try makeModel(in: root)
        let document: [String: Any] = [
            "version": 3,
            "settings": [
                "APIPort": 8333,
                "LLaMAModelPath": model.path,
                "LlamaServerBin": CommandLine.arguments[0],
            ],
        ]
        try JSONSerialization.data(withJSONObject: document)
            .write(to: root.appendingPathComponent("config.json"))

        let configuration = try PortableHost.Configuration(
            environment: ["VERICARRY_HOME": root.path])

        XCTAssertEqual(configuration.port, 8333)
    }

    /// The host's `RuntimeConfig.tuning` reads the same file through the app's
    /// `ConfigStore`. A number where the app writes a string must not make the
    /// whole document unreadable: it used to be renamed `config.corrupt-*.json`
    /// and the host carried on with defaults.
    func testNumericSettingDoesNotBreakConfigStore() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "config-store-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try Data(#"{"settings":{"APIPort":8000,"APIListenMode":"lan"}}"#.utf8)
            .write(to: root.appendingPathComponent("config.json"))

        let store = ConfigStore(root: root, defaults: defaults)
        XCTAssertEqual(store.string(for: .apiPort), "8000")
        XCTAssertEqual(store.string(for: .apiListenMode), "lan")
        let left = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(left.contains { $0.contains("corrupt") }, "\(left)")
    }

    /// Read-only is the contract, not an implementation detail: the app owns
    /// that file. A host that created an empty one on first run would leave the
    /// app's one-time plist migration nowhere to put the operator's settings.
    func testAbsentConfigFileIsNotCreated() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configFile = root.appendingPathComponent("config.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: configFile.path))

        _ = try PortableHost.make(environment: [
            "VERICARRY_HOME": root.path,
            "VERICARRY_UPSTREAMS": """
            [{"base_url":"http://127.0.0.1:9/v1","model":"stub","api_key":"k"}]
            """,
        ])

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: configFile.path),
            "the host wrote config.json; that file belongs to the app")
    }

    /// An unreadable file is refused, not ignored: starting with the defaults
    /// while the operator's real settings sit in a file that does not parse is
    /// silent degradation.
    func testUnparsableConfigFileIsRefused() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("{ not json".utf8)
            .write(to: root.appendingPathComponent("config.json"))

        XCTAssertThrowsError(
            try PortableHost.Configuration(environment: ["VERICARRY_HOME": root.path])
        ) { error in
            XCTAssertTrue("\(error)".contains("does not parse"), "\(error)")
        }
    }

    /// No engine and no upstream is a valid host, not a half-configured one:
    /// the information space needs no model, and a fresh Windows/Linux install
    /// has no weights to declare. Refusing to start here left a new machine
    /// with no IS at all — the one thing this host can do without any weights.
    func testNoEngineAndNoUpstreamIsAValidHost() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let (server, engine, summary) = try PortableHost.make(environment: [
            "VERICARRY_HOME": root.path,
        ])

        XCTAssertNil(engine)
        // The listener's id is the information-space pseudo-route: `local` would
        // claim a model on a machine that has none loaded.
        XCTAssertEqual(server.modelId, ModelRouteID.informationSpace)
        XCTAssertTrue(
            summary.contains("no model; information space only"),
            "summary named a model on an IS-only host: \(summary)")
    }

    func testListenModeLANSelectsTheLANBind() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig(in: root, settings: ["APIListenMode": "lan"])

        let configuration = try PortableHost.Configuration(
            environment: ["VERICARRY_HOME": root.path])

        XCTAssertEqual(configuration.bindHost, InferenceNodeDefaults.lanBindHost)
        XCTAssertTrue(configuration.bindsLAN)
    }

    func testListenModeDefaultsToLoopback() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig(in: root, settings: ["APIListenMode": "localhost"])

        let configuration = try PortableHost.Configuration(
            environment: ["VERICARRY_HOME": root.path])

        XCTAssertEqual(configuration.bindHost, InferenceNodeDefaults.defaultBindHost)
        XCTAssertFalse(configuration.bindsLAN)
    }

    func testCloudProfilesComeFromConfigAndTheCredentialStore() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let profiles = """
        [{"id":"p1","name":"Cloud","baseURL":"https://api.example.com/v1","model":"m1"},
         {"id":"p2","name":"NoKey","baseURL":"https://api.example.com/v1","model":"m2"}]
        """
        try writeConfig(in: root, settings: ["CloudAPIProfiles": profiles])
        let environment = ["VERICARRY_HOME": root.path]
        try FileSecretStore.defaultStore(environment: environment)
            .save("sk-test", as: "p1")

        let configuration = try PortableHost.Configuration(environment: environment)

        XCTAssertEqual(configuration.upstreams.map(\.model), ["m1"])
        XCTAssertEqual(
            configuration.upstreams.first?.route.profile.baseURL,
            "https://api.example.com/v1")
        XCTAssertEqual(configuration.upstreams.first?.route.apiKey, "sk-test")
    }

    func testDiagnosticsOverrideComesFromConfig() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig(in: root, settings: ["vericarry.traceDiagnostics": "1"])

        let configuration = try PortableHost.Configuration(
            environment: ["VERICARRY_HOME": root.path])

        XCTAssertEqual(configuration.diagnostics, true)
    }

    // MARK: - Fixtures

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("portable-config-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        return root
    }

    /// The host only checks that the file exists; no weights are read here.
    private func makeModel(in root: URL) throws -> URL {
        let name = "model-\(UUID().uuidString).gguf"
        let url = root.appendingPathComponent(name)
        try Data().write(to: url)
        return url
    }

    private func writeConfig(in root: URL, settings: [String: String]) throws {
        let document: [String: Any] = ["version": 3, "settings": settings]
        try JSONSerialization.data(
            withJSONObject: document, options: [.prettyPrinted]
        ).write(to: root.appendingPathComponent("config.json"))
    }
}
