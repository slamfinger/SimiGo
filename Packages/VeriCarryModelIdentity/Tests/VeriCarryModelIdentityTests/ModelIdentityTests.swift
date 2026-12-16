
import Foundation
import VeriCarryRuntimeContract
import XCTest
@testable import VeriCarryModelIdentity

/// The GGUF identity is derived from bytes through the libc gate, so these
/// cases run unchanged on macOS, Linux and Windows: they are the evidence that
/// the content digest still names the file it read.
final class ModelIdentityTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vericarry-identity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func writeModel(_ bytes: [UInt8], named name: String = "model.gguf") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    func testDigestIsTheDigestOfTheBytes() throws {
        // "abc" is the published SHA-256 vector, so the value the app binds
        // settlements to is checked against something outside this repo.
        let bytes = Array("abc".utf8)
        let url = try writeModel(bytes)

        let identity = try GGUFModelIdentity.resolve(path: url.path, hubs: [])

        XCTAssertEqual(
            identity.contentSHA256,
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(identity.byteCount, Int64(bytes.count))
        XCTAssertEqual(identity.contentSource, .fileContents)
    }

    func testSameBytesResolveToTheSameIdentityTwice() throws {
        let url = try writeModel(Array("stable bytes".utf8))

        let first = try GGUFModelIdentity.resolve(path: url.path, hubs: [])
        let second = try GGUFModelIdentity.resolve(path: url.path, hubs: [])

        XCTAssertEqual(first, second)
    }

    func testRewrittenFileLosesTheIdentityItNoLongerHolds() throws {
        let url = try writeModel(Array("original bytes".utf8))
        let before = try GGUFModelIdentity.resolve(path: url.path, hubs: [])

        try Data("replacement bytes".utf8).write(to: url)
        let after = try GGUFModelIdentity.resolve(path: url.path, hubs: [])

        XCTAssertNotEqual(before.contentSHA256, after.contentSHA256)
        XCTAssertNotEqual(before.modelIdentity, after.modelIdentity)
    }

    func testAPathThatIsNotAFileIsRefused() throws {
        XCTAssertThrowsError(
            try GGUFModelIdentity.resolve(path: directory.path, hubs: [])
        ) { error in
            guard case GGUFModelIdentityError.notAFile = error else {
                return XCTFail("a directory must be refused as not-a-file, got \(error)")
            }
        }
    }
}

