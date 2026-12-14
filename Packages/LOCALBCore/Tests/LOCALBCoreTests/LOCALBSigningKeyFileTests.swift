#if canImport(Darwin) || canImport(Glibc) || canImport(WinSDK)

import Crypto
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import XCTest

@testable import LOCALBCore

/// The record-signing key file, which is the store on a machine without a
/// Keychain. The file layer itself is the same code on Darwin and on Linux, so
/// these cases run on both; the store-level case below only runs where that
/// store is the one in use.
final class LOCALBSigningKeyFileTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localb-signing-key-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func store() -> LOCALBKeychainSignerStore {
        LOCALBKeychainSignerStore(keychainPath: keyPath)
    }

    private var fileURL: URL { URL(fileURLWithPath: keyPath) }

    private var keyPath: String {
        root.appendingPathComponent("signer/production-signer.key").path
    }

    #if !os(Windows)
    private func mode(of path: String) throws -> mode_t {
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0, "no entry at \(path)")
        return info.st_mode & 0o777
    }
    #endif

    func testKeyIsCreatedOnceAndReloads() throws {
        let created = Curve25519.Signing.PrivateKey()
        XCTAssertEqual(
            try LOCALBSigningKeyFile.create(fileURL, bytes: created.rawRepresentation),
            .created)
        XCTAssertEqual(try LOCALBSigningKeyFile.load(fileURL), created.rawRepresentation)
        XCTAssertEqual(
            try LOCALBSigningKeyFile.create(fileURL, bytes: created.rawRepresentation),
            .exists,
            "a second writer must not replace the key that is already there")

        #if !os(Windows)
        XCTAssertEqual(try mode(of: keyPath), 0o600)
        XCTAssertEqual(
            try mode(of: root.appendingPathComponent("signer").path), 0o700,
            "the directory holding the key is private too")
        #endif
    }

    func testMissingKeyFileReadsAsAbsent() throws {
        XCTAssertNil(try LOCALBSigningKeyFile.load(fileURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: keyPath))
    }

    func testShortKeyFileIsCorruptNotAMissingIdentity() throws {
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("signer"), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 31).write(to: URL(fileURLWithPath: keyPath))
        #if !os(Windows)
        XCTAssertEqual(chmod(keyPath, 0o600), 0)
        #endif

        XCTAssertThrowsError(try LOCALBSigningKeyFile.load(fileURL)) { error in
            XCTAssertEqual(error as? LOCALBStatus, .keychainItemCorrupt)
        }
    }

    #if !os(Windows)
    func testGroupWritableKeyFileIsRefused() throws {
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("signer"), withIntermediateDirectories: true)
        let key = Curve25519.Signing.PrivateKey()
        try Data(key.rawRepresentation).write(to: URL(fileURLWithPath: keyPath))
        // 0644 is readable by others but nobody else may write it, which is
        // what the store wrote itself; 0664 is the entry it must refuse.
        XCTAssertEqual(chmod(keyPath, 0o664), 0)

        XCTAssertThrowsError(try LOCALBSigningKeyFile.load(fileURL)) { error in
            XCTAssertEqual(error as? LOCALBStatus, .keychainUnavailable)
        }
    }
    #endif

    func testSymlinkedKeyFileIsRefusedAndLeavesItsTargetAlone() throws {
        let outside = root.appendingPathComponent("outside.key")
        try Data(Curve25519.Signing.PrivateKey().rawRepresentation).write(to: outside)
        let before = try Data(contentsOf: outside)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("signer"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: URL(fileURLWithPath: keyPath), withDestinationURL: outside)

        XCTAssertThrowsError(try LOCALBSigningKeyFile.load(fileURL)) { error in
            XCTAssertEqual(error as? LOCALBStatus, .keychainUnavailable)
        }
        XCTAssertEqual(try Data(contentsOf: outside), before)
    }

    #if !canImport(Security)
    /// Where there is no Keychain this file is the store: ordinary startup
    /// reads it and never creates one, and first run creates it exactly once.
    func testStoreReadsTheFileAndNeverRotatesIt() throws {
        XCTAssertThrowsError(try store().loadExisting()) { error in
            XCTAssertEqual(error as? LOCALBStatus, .keychainItemMissing)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: keyPath))

        let created = try store().loadOrCreate()
        XCTAssertEqual(try store().loadExisting().rawRepresentation, created.rawRepresentation)
        XCTAssertEqual(try store().loadOrCreate().rawRepresentation, created.rawRepresentation)
    }
    #endif
}

#endif
