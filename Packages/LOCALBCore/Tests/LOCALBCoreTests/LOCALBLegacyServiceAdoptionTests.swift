import XCTest
#if canImport(Security)
import Security
#endif
@testable import LOCALBCore

/// The one-time adoption of LOCALB material that was written under the
/// pre-rename service names.
///
/// The rule that matters: the identity is RE-POINTED, never re-keyed. The
/// private key and the certificate stay the same bytes, so the SPKI
/// fingerprint survives and every already paired client stays paired.
final class LOCALBLegacyServiceAdoptionTests: XCTestCase {

    private let fm = FileManager.default

    #if canImport(Security)

    func testTheSigningKeyIsAdoptedUnderTheCurrentService() throws {
        let dir = fm.temporaryDirectory
            .appendingPathComponent("legacy-signer-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: dir) }
        let keychainPath = dir.appendingPathComponent("signer.keychain-db").path
        let legacyService = "com.simigo.tests.signer.\(UUID().uuidString)"
        let currentService = "com.vericarry.tests.signer.\(UUID().uuidString)"

        let legacyStore = LOCALBKeychainSignerStore(
            service: legacyService, account: "signing-key-v1", keychainPath: keychainPath)
        let key = try legacyStore.loadOrCreate()

        let currentStore = LOCALBKeychainSignerStore(
            service: currentService, account: "signing-key-v1", keychainPath: keychainPath)
        XCTAssertThrowsError(try currentStore.loadExisting(),
                             "the current service holds nothing yet")

        XCTAssertTrue(try currentStore.adoptLegacyItem(fromLegacyService: legacyService))
        XCTAssertEqual(
            try currentStore.loadExisting().rawRepresentation,
            key.rawRepresentation,
            "the adopted key must be the same bytes, so old records stay verifiable")

        // The legacy item is left in place: a pre-rename build still finds it.
        XCTAssertEqual(try legacyStore.loadExisting().rawRepresentation, key.rawRepresentation)

        // A second adoption is a no-op.
        XCTAssertFalse(try currentStore.adoptLegacyItem(fromLegacyService: legacyService))
    }

    func testTheTransportIdentityKeepsItsFingerprintAcrossTheAdoption() throws {
        let dir = fm.temporaryDirectory
            .appendingPathComponent("legacy-transport-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: dir) }
        let keychainPath = dir.appendingPathComponent("transport.keychain-db").path
        let legacyService = "com.simigo.tests.localb-transport.\(UUID().uuidString)"
        let currentService = "com.vericarry.tests.localb-transport.\(UUID().uuidString)"

        let legacyStore = LOCALBTransportIdentityStore(
            service: legacyService, account: "tls", keychainPath: keychainPath)
        let identity = try legacyStore.loadOrCreate()

        let currentStore = LOCALBTransportIdentityStore(
            service: currentService, account: "tls", keychainPath: keychainPath)
        XCTAssertThrowsError(try currentStore.loadExisting(),
                             "the current service holds no identity yet")

        XCTAssertTrue(try currentStore.adoptLegacyIdentity(fromLegacyService: legacyService))

        let adopted = try currentStore.loadExisting()
        XCTAssertEqual(adopted.spkiSHA256Hex, identity.spkiSHA256Hex,
                       "the fingerprint must survive: paired clients are bound to it")
        XCTAssertEqual(adopted.certificateDER, identity.certificateDER)

        // The legacy identity is left in place: a pre-rename build still finds it.
        XCTAssertEqual(try legacyStore.loadExisting().spkiSHA256Hex, identity.spkiSHA256Hex)

        // A second adoption is a no-op.
        XCTAssertFalse(try currentStore.adoptLegacyIdentity(fromLegacyService: legacyService))
    }

    func testAnExistingIdentityIsNeverReplacedByTheLegacyOne() throws {
        let dir = fm.temporaryDirectory
            .appendingPathComponent("legacy-once-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: dir) }
        let keychainPath = dir.appendingPathComponent("transport.keychain-db").path
        let legacyService = "com.simigo.tests.localb-once.\(UUID().uuidString)"
        let currentService = "com.vericarry.tests.localb-once.\(UUID().uuidString)"

        let legacyStore = LOCALBTransportIdentityStore(
            service: legacyService, account: "tls", keychainPath: keychainPath)
        _ = try legacyStore.loadOrCreate()

        // The current service already has its own identity: the legacy one
        // must not replace it.
        let currentStore = LOCALBTransportIdentityStore(
            service: currentService, account: "tls", keychainPath: keychainPath)
        let own = try currentStore.loadOrCreate()

        XCTAssertFalse(try currentStore.adoptLegacyIdentity(fromLegacyService: legacyService))
        XCTAssertEqual(try currentStore.loadExisting().spkiSHA256Hex, own.spkiSHA256Hex,
                       "the identity under the current service stays the current one")
    }

    #endif
}
