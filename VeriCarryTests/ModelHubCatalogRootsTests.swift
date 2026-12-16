import Foundation
import XCTest

@testable import VeriCarry

/// Discovery must find real models wherever they sit, not only under the
/// Hugging Face cache. These tests build throwaway trees and assert the three
/// shapes that matter: a HF repo nested under a chosen folder, a model folder
/// several levels down, and a loose `.gguf` that is its own model.
final class ModelHubCatalogRootsTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("modelhub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ relative: String, _ body: String = "") throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(body.utf8).write(to: url)
    }

    /// Discovery reports the real path (`/private/var/…` on macOS); compare the
    /// same thing instead of the lexical `/var/…` form.
    private func realPath(_ relative: String) -> String {
        root.appendingPathComponent(relative).path
    }

    func testFindsNestedMLXDirectoryByName() throws {
        try write("Qwen/Qwen3-8B-4bit/config.json", #"{"quantization":{"bits":4}}"#)
        try write("Qwen/Qwen3-8B-4bit/model.safetensors")

        let found = ModelHubCatalog.discover(in: [root])
        XCTAssertEqual(found.map(\.id), ["Qwen/Qwen3-8B-4bit"])
        XCTAssertEqual(found.first?.engine, "mlx")
        XCTAssertEqual(
            found.first?.path,
            realPath("Qwen/Qwen3-8B-4bit"))
    }

    func testGGUFFolderIsOneModelAndItsProjectorIsNotAnother() throws {
        try write("ggufs/qwen3-8b-q4_k_m.gguf")
        try write("ggufs/mmproj-qwen3-vision.gguf")

        let found = ModelHubCatalog.discover(in: [root])
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.engine, "llama")
        // The leaf folder is the unit: the detector pairs the projector from it.
        XCTAssertEqual(found.first?.id, "ggufs")
        XCTAssertEqual(found.first?.path, realPath("ggufs"))
    }

    func testLooseGGUFNextToFoldersIsItsOwnModel() throws {
        try write("standalone-7b-q5.gguf")
        try write("notes.txt", "not a model")
        try write("Qwen/Qwen3-8B-4bit/config.json", #"{"quantization":{"bits":4}}"#)
        try write("Qwen/Qwen3-8B-4bit/model.safetensors")

        let found = ModelHubCatalog.discover(in: [root])
        XCTAssertEqual(
            found.map(\.id).sorted(), ["Qwen/Qwen3-8B-4bit", "standalone-7b-q5"])
    }

    func testSeveralQuantsInOneFolderAreSeparateModels() throws {
        try write("stash/qwen3-8b-q4.gguf")
        try write("stash/qwen3-8b-q8.gguf")

        let found = ModelHubCatalog.discover(in: [root])
        XCTAssertEqual(found.map(\.id).sorted(), ["stash/qwen3-8b-q4", "stash/qwen3-8b-q8"])
    }

    func testHuggingFaceRepoUnderAChosenFolderUsesRepoName() throws {
        try write(
            "models--mlx-community--Demo-4bit/snapshots/rev1/config.json",
            #"{"quantization":{"bits":4}}"#)
        try write("models--mlx-community--Demo-4bit/snapshots/rev1/weights.safetensors")

        let found = ModelHubCatalog.discover(in: [root])
        XCTAssertEqual(found.map(\.id), ["mlx-community/Demo-4bit"])
        XCTAssertTrue(
            found.first?.path.hasSuffix("snapshots/rev1") == true)
    }

    func testPlainTransformersRepoIsNotClaimedAsMLX() throws {
        // `quantization_config` is transformers/bitsandbytes; MLX cannot load
        // it, so discovery must not advertise it and cause a failed switch.
        try write("plain/config.json", #"{"quantization_config":{"bits":4}}"#)
        try write("plain/model.safetensors")

        XCTAssertTrue(ModelHubCatalog.discover(in: [root]).isEmpty)
    }
}
