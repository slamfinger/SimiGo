import Foundation
import XCTest
@testable import VeriCarryHTTPServer

/// The off-Apple model download path, driven with a local `file://` fixture so
/// no lane reaches Hugging Face: name rules, the GGUF magic refusal, reuse and
/// the missing network-fetch checks.
final class ModelInstallerTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("model-install-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testFileNameComesFromAURLWithAGGUFName() throws {
        let url = try XCTUnwrap(URL(string:
            "https://huggingface.co/org/repo/resolve/main/model-Q4_K_M.gguf?download=true"))
        XCTAssertEqual(ModelInstaller.fileName(from: url), "model-Q4_K_M.gguf")

        let encoded = try XCTUnwrap(URL(string: "https://example.test/my%20model.gguf"))
        XCTAssertEqual(ModelInstaller.fileName(from: encoded), "my model.gguf")

        XCTAssertNil(ModelInstaller.fileName(from: try XCTUnwrap(
            URL(string: "https://example.test/page.html"))))
        XCTAssertNil(ModelInstaller.fileName(from: try XCTUnwrap(
            URL(string: "https://example.test/a%2Fb.gguf"))))
        XCTAssertNil(ModelInstaller.fileName(from: try XCTUnwrap(
            URL(string: "https://example.test/CON.gguf"))))
    }

    func testFileURLInstallsTheModelAndLeavesNoPartial() throws {
        let fixture = try writeFixture(name: "tiny.gguf",
            bytes: Data("GGUF".utf8) + Data(repeating: 7, count: 64))
        let models = root.appendingPathComponent("models", isDirectory: true)

        let installed = try ModelInstaller.install(url: fixture, into: models)

        XCTAssertEqual(installed.lastPathComponent, "tiny.gguf")
        XCTAssertEqual(try Data(contentsOf: installed), try Data(contentsOf: fixture))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: models.path),
                       ["tiny.gguf"])
    }

    func testAnInstalledModelIsReusedWithoutFetching() throws {
        let models = root.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        let existing = models.appendingPathComponent("tiny.gguf")
        try (Data("GGUF".utf8) + Data(repeating: 1, count: 16)).write(to: existing)

        let missing = URL(fileURLWithPath: "/nonexistent/tiny.gguf")
        let reused = try ModelInstaller.install(url: missing, into: models)

        XCTAssertEqual(reused, existing)
    }

    func testAPageWithAGGUFNameIsRefused() throws {
        let fixture = try writeFixture(name: "page.gguf",
            bytes: Data("<html>login</html>".utf8))
        let models = root.appendingPathComponent("models", isDirectory: true)

        XCTAssertThrowsError(try ModelInstaller.install(url: fixture, into: models)) { error in
            guard case ModelInstaller.InstallError.notGGUF = error else {
                return XCTFail("expected a GGUF magic refusal, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: models.appendingPathComponent("page.gguf").path))
    }

    func testInstallRejectsNonHTTPURLsAndNonGGUFNames() {
        XCTAssertThrowsError(try ModelInstaller.install(urlString: "ftp://example.test/a.gguf")) {
            error in
            guard case ModelInstaller.InstallError.unsupportedScheme = error else {
                return XCTFail("expected a scheme refusal, got \(error)")
            }
        }
        XCTAssertThrowsError(try ModelInstaller.install(
            urlString: "https://example.test/page.html")) { error in
            guard case ModelInstaller.InstallError.notAGGUFName = error else {
                return XCTFail("expected a name refusal, got \(error)")
            }
        }
    }

    private func writeFixture(name: String, bytes: Data) throws -> URL {
        let directory = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fixture = directory.appendingPathComponent(name)
        try bytes.write(to: fixture)
        return fixture
    }
}
