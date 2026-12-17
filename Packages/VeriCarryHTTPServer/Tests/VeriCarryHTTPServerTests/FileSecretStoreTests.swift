import Foundation
import XCTest
@testable import VeriCarryHTTPServer

/// The off-Apple secret store. Every assertion here is about a real file on the
/// lane's real file system: mode bits, link refusal and the rename are the
/// feature, not implementation notes.
final class FileSecretStoreTests: XCTestCase {

    func testRoundTrip() throws {
        let store = try makeStore()
        defer { cleanup(store) }

        XCTAssertNil(try store.read("key-a"), "an absent secret is nil, not an error")
        try store.save("sk-live-123", as: "key-a")
        XCTAssertEqual(try store.read("key-a"), "sk-live-123")
        XCTAssertEqual(try store.names(), ["key-a"])

        try store.save("sk-live-456", as: "key-a")
        XCTAssertEqual(try store.read("key-a"), "sk-live-456", "save replaces")
        XCTAssertEqual(try store.names(), ["key-a"])

        try store.delete("key-a")
        XCTAssertNil(try store.read("key-a"))
        // Deleting something that is not there is not an error: a rotation
        // script must be re-runnable.
        try store.delete("key-a")
    }

    /// The whole reason for the temporary file: a secret never exists with a
    /// mode the umask picked.
    func testSecretIsPrivateAndDirectoryIsPrivate() throws {
        #if !os(Windows)
        let store = try makeStore()
        defer { cleanup(store) }
        try store.save("sk-live-123", as: "key-a")

        let fileMode = try permissions(store.directory.appendingPathComponent("key-a"))
        XCTAssertEqual(fileMode & 0o777, 0o600, "secret file mode")
        let directoryMode = try permissions(store.directory)
        XCTAssertEqual(directoryMode & 0o777, 0o700, "secrets directory mode")
        #endif
    }

    func testRejectsNamesThatCouldEscapeOrNameADevice() throws {
        let store = try makeStore()
        defer { cleanup(store) }
        for name in ["", ".", "..", "../key", "a/b", "a\\b", "a b", "café",
                     "trailing.", "CON", "nul", "COM1", String(repeating: "a", count: 97)] {
            XCTAssertThrowsError(try store.save("v", as: name), name) { error in
                XCTAssertTrue(error.localizedDescription.contains("非法的凭据名"), "\(name): \(error)")
            }
        }
    }

    func testNamesAreCaseFoldedToOneFile() throws {
        let store = try makeStore()
        defer { cleanup(store) }
        try store.save("v", as: "Provider-A")
        XCTAssertEqual(try store.read("provider-a"), "v")
        XCTAssertEqual(try store.names(), ["provider-a"])
    }

    func testEmptyAndOversizedValuesAreRefused() throws {
        let store = try makeStore()
        defer { cleanup(store) }
        XCTAssertThrowsError(try store.save("   \n", as: "key-a"))
        XCTAssertThrowsError(
            try store.save(String(repeating: "x", count: FileSecretStore.maximumBytes + 1),
                           as: "key-a"))
        XCTAssertNil(try store.read("key-a"), "a refused save writes nothing")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: store.directory.appendingPathComponent("key-a").path))
    }

    /// A link where the caller named a secret means the path is not the one that
    /// was asked for. Both directions refuse.
    func testSymlinkIsRefused() throws {
        let store = try makeStore()
        defer { cleanup(store) }
        try FileManager.default.createDirectory(
            at: store.directory, withIntermediateDirectories: true)
        let target = store.directory.deletingLastPathComponent()
            .appendingPathComponent("elsewhere-\(UUID().uuidString)")
        try Data("stolen".utf8).write(to: target)
        defer { try? FileManager.default.removeItem(at: target) }
        let link = store.directory.appendingPathComponent("key-a")
        do {
            try FileManager.default.createSymbolicLink(
                atPath: link.path, withDestinationPath: target.path)
        } catch {
            // Windows needs SeCreateSymbolicLinkPrivilege; the CI runner has it,
            // a developer shell may not.
            throw XCTSkip("cannot create a symlink here: \(error)")
        }

        XCTAssertThrowsError(try store.read("key-a")) { error in
            XCTAssertTrue(error.localizedDescription.contains("不安全"), "\(error)")
        }
        XCTAssertThrowsError(try store.save("v", as: "key-a"))
        XCTAssertThrowsError(try store.delete("key-a"))
        XCTAssertEqual(
            String(data: try Data(contentsOf: target), encoding: .utf8), "stolen",
            "the link target must be untouched")
    }

    /// A directory other users can enter is refused rather than chmod-ed into
    /// shape: the file it holds is the operator's secret, and repairing somebody
    /// else's permissions silently would hide the fact that it happened.
    func testWorldReachableDirectoryIsRefused() throws {
        #if !os(Windows)
        let store = try makeStore()
        defer { cleanup(store) }
        try FileManager.default.createDirectory(
            at: store.directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755])
        XCTAssertThrowsError(try store.save("v", as: "key-a")) { error in
            XCTAssertTrue(error.localizedDescription.contains("凭据目录不安全"), "\(error)")
        }
        #endif
    }

    /// A hard link is a second name for the same bytes; the file was asked for
    /// under one name only.
    func testHardLinkedSecretIsRefused() throws {
        #if !os(Windows)
        let store = try makeStore()
        defer { cleanup(store) }
        try store.save("v", as: "key-a")
        let file = store.directory.appendingPathComponent("key-a")
        let second = store.directory.appendingPathComponent("key-b")
        try FileManager.default.linkItem(atPath: file.path, toPath: second.path)
        XCTAssertThrowsError(try store.read("key-a")) { error in
            XCTAssertTrue(error.localizedDescription.contains("凭据文件不安全"), "\(error)")
        }
        #endif
    }

    /// The wiring, not just the store: off Apple the platform credential class
    /// has to be the file store, because that is what the portable host's
    /// `--set-credential` reaches.
    func testPlatformCredentialStoreIsTheFileStoreOffApple() throws {
        #if !canImport(Security)
        let store = try makeStore()
        defer { cleanup(store) }
        let credentials = CloudAPIKeychainStore(fileStore: store)

        try credentials.save("sk-live-123", credentialID: "Provider-A")
        XCTAssertEqual(try credentials.read(credentialID: "provider-a"), "sk-live-123")
        XCTAssertEqual(try credentials.credentialNames(), ["provider-a"])
        try credentials.delete(credentialID: "Provider-A")
        XCTAssertNil(try credentials.read(credentialID: "provider-a"))
        #endif
    }

    #if os(Windows)
    func testWindowsStoresDPAPIEnvelopeAndStillReadsLegacyPlaintext() throws {
        let store = try makeStore()
        defer { cleanup(store) }

        try store.save("sk-live-123", as: "key-a")
        let file = store.directory.appendingPathComponent("key-a")
        let raw = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(raw.hasPrefix(FileSecretStore.protectedPrefix), raw)
        XCTAssertFalse(raw.contains("sk-live-123"))
        XCTAssertEqual(try store.read("key-a"), "sk-live-123")

        let legacy = store.directory.appendingPathComponent("key-b")
        try Data("sk-legacy".utf8).write(to: legacy)
        XCTAssertEqual(try store.read("key-b"), "sk-legacy")

        // Flip a character in the middle of the base64 payload: the last
        // character can carry only padding bits, which decode to the same
        // bytes and would leave DPAPI a valid envelope to decrypt.
        var payload = Array(raw.dropFirst(FileSecretStore.protectedPrefix.count))
        let middle = payload.count / 2
        payload[middle] = payload[middle] == "A" ? "B" : "A"
        let tampered = FileSecretStore.protectedPrefix + String(payload)
        try Data(tampered.utf8).write(to: file)
        XCTAssertThrowsError(try store.read("key-a"))
    }
    #endif

    func testPlatformSecretStoreFallsBackToTheFileStore() throws {
        let store = try makeStore()
        defer { cleanup(store) }
        let platform = PlatformSecretStore(fileStore: store, allowKeyring: false)

        _ = try platform.save("sk-platform", as: "Provider-C")
        XCTAssertEqual(try platform.read("provider-c"), "sk-platform")
        XCTAssertEqual(try platform.names(), ["provider-c"])
        try platform.delete("Provider-C")
        XCTAssertNil(try platform.read("provider-c"))
    }

    // MARK: - Fixtures

    private func makeStore() throws -> FileSecretStore {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("secrets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        return FileSecretStore(directory: root.appendingPathComponent("secrets"))
    }

    private func cleanup(_ store: FileSecretStore) {
        try? FileManager.default.removeItem(
            at: store.directory.deletingLastPathComponent())
    }

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? Int) ?? -1
    }
}
