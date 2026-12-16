import Crypto
import Foundation
import XCTest
import X509

@testable import LOCALBCore

#if canImport(Darwin) || canImport(Glibc) || canImport(WinSDK)

/// The off-Apple transport identity is a private file. These run on every lane:
/// the type itself is not gated to non-Apple platforms, so the behaviour that
/// the Windows/Linux listener will depend on is exercised on macOS too.
final class LOCALBTransportIdentityFileTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("localb-transport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var identityURL: URL { directory.appendingPathComponent("transport-identity.json") }

    func testGeneratedIdentityIsSelfSignedAndBelongsToItsKey() throws {
        let made = try LOCALBTransportIdentityFile.generate(generation: 1)

        XCTAssertGreaterThan(made.record.certificateDER.count, 100)
        XCTAssertEqual(made.spkiSHA256Hex.count, 64)
        let certificate = try Certificate(derEncoded: made.record.certificateDER)
        // Self-signed: issuer and subject are the same name.
        XCTAssertEqual("\(certificate.issuer)", "\(certificate.subject)")
        XCTAssertTrue("\(certificate.subject)".contains("VeriCarry LOCALB Transport g1"))
        // The stored key is the certificate's key, not merely a key.
        let key = try P256.Signing.PrivateKey(derRepresentation: Data(made.record.keyDER))
        XCTAssertEqual(certificate.publicKey, Certificate.PublicKey(key.publicKey))
    }

    func testReloadReturnsTheSameBytesWithoutRegenerating() throws {
        let made = try LOCALBTransportIdentityFile.loadOrCreate(identityURL, generation: 1)
        let reloaded = try LOCALBTransportIdentityFile.loadOrCreate(identityURL, generation: 1)

        XCTAssertEqual(reloaded, made)
        XCTAssertEqual(
            try LOCALBTransportIdentityFile.spkiSHA256Hex(ofCertificateDER: made.certificateDER),
            try LOCALBTransportIdentityFile.spkiSHA256Hex(ofCertificateDER: reloaded.certificateDER))
    }

    func testSecondWriterDoesNotReplaceTheWinner() throws {
        let winner = try LOCALBTransportIdentityFile.loadOrCreate(identityURL, generation: 1)
        let other = try LOCALBTransportIdentityFile.generate(generation: 1).record

        XCTAssertEqual(try LOCALBTransportIdentityFile.create(identityURL, record: other), .exists)
        XCTAssertEqual(try LOCALBTransportIdentityFile.load(identityURL), winner)
    }

    func testLoadExistingMissingCreatesNothing() throws {
        XCTAssertNil(try LOCALBTransportIdentityFile.load(identityURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: identityURL.path))
    }

    func testGarbageFileIsRefusedRatherThanRegenerated() throws {
        try Data("not an identity".utf8).write(to: identityURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: identityURL.path)

        XCTAssertThrowsError(try LOCALBTransportIdentityFile.load(identityURL)) { error in
            XCTAssertEqual(error as? LOCALBStatus, .transportIdentityCorrupt)
        }
        XCTAssertThrowsError(
            try LOCALBTransportIdentityFile.loadOrCreate(identityURL, generation: 1)
        ) { error in
            XCTAssertEqual(error as? LOCALBStatus, .transportIdentityCorrupt)
        }
        // The broken file is evidence, not something to overwrite.
        XCTAssertEqual(
            try String(contentsOf: identityURL, encoding: .utf8), "not an identity")
    }

    func testCertificateFromOneIdentityWithAnothersKeyIsRefused() throws {
        let first = try LOCALBTransportIdentityFile.generate(generation: 1).record
        let second = try LOCALBTransportIdentityFile.generate(generation: 1).record
        let mixed = LOCALBTransportIdentityFile.Record(
            generation: 1, certificateDER: first.certificateDER, keyDER: second.keyDER)

        // `create` writes what it is given; the load is the judgement.
        _ = try LOCALBTransportIdentityFile.create(identityURL, record: mixed)
        XCTAssertThrowsError(try LOCALBTransportIdentityFile.load(identityURL)) { error in
            XCTAssertEqual(error as? LOCALBStatus, .transportIdentityCorrupt)
        }
    }

    func testFileWritableByOthersIsRefused() throws {
        let record = try LOCALBTransportIdentityFile.loadOrCreate(identityURL, generation: 1)
        XCTAssertGreaterThan(record.certificateDER.count, 0)
        #if !os(Windows)
        // The boundary is "no group/world WRITE bit" (0o022), not "unreadable":
        // a copy that other users may modify is not the identity this store wrote.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o666], ofItemAtPath: identityURL.path)
        XCTAssertThrowsError(try LOCALBTransportIdentityFile.load(identityURL)) { error in
            XCTAssertEqual(error as? LOCALBStatus, .keychainUnavailable)
        }
        #endif
    }
}

#endif

#if !canImport(Security)

/// The store's only off-Apple job is scoping: two callers that name different
/// keychain files must not read each other's identity.
final class LOCALBTransportIdentityStoreScopeTests: XCTestCase {
    func testDifferentKeychainPathsMapToDifferentIdentityFiles() {
        let first = LOCALBTransportIdentityStore(keychainPath: "/tmp/a.keychain-db")
        let second = LOCALBTransportIdentityStore(keychainPath: "/tmp/b.keychain-db")
        let again = LOCALBTransportIdentityStore(keychainPath: "/tmp/a.keychain-db")

        XCTAssertNotEqual(first.identityFile, second.identityFile)
        XCTAssertEqual(first.identityFile, again.identityFile)
    }
}

#endif
