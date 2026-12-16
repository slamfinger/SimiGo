import Crypto
import Foundation
import SwiftASN1
import X509

#if canImport(Darwin) || canImport(Glibc) || canImport(WinSDK)

/// The LOCALB transport (TLS) identity on a machine without a Keychain.
///
/// On Apple the identity is a Keychain item pair — the platform can synthesize
/// a `SecIdentity` from it and hand it to `NWProtocolTLS`. Off Apple there is no
/// such store, so this file keeps the same two things the Keychain keeps: a
/// self-signed P-256 certificate and its private key. The trust boundary is the
/// one `LOCALBSigningKeyFile` already documents — one private file inside the
/// private `localb/` directory of the managed root, re-checked on every read
/// (regular file, one link, this user's mode bits or the inherited profile ACL).
///
/// The certificate is built the way the Apple path builds it (`createVerifiedIdentity`):
/// P-256, ECDSA-SHA256, self-signed, common name `VeriCarry LOCALB Transport g<n> …`,
/// valid from yesterday for ten years. Rotation stays an explicit ceremony; this
/// type never rotates on its own.
enum LOCALBTransportIdentityFile {
    struct Record: Equatable {
        let generation: UInt32
        let certificateDER: [UInt8]
        let keyDER: [UInt8]
    }

    enum Creation: Equatable {
        case created
        /// Another writer won the race; the caller re-reads the winner.
        case exists
    }

    // MARK: - Generation

    /// One identity: a fresh key, its self-signed certificate, and the SPKI
    /// fingerprint the LAN mode pins.
    static func generate(generation: UInt32) throws -> (record: Record, spkiSHA256Hex: String) {
        let key = P256.Signing.PrivateKey()
        let serial = (0..<16).map { _ in UInt8.random(in: 0...255) }
        let suffix = LOCALBBinary.hexLower(
            Array(SHA256.hash(data: Data(UUID().uuidString.utf8)).prefix(8)))
        let name = try DistinguishedName {
            CommonName(
                "VeriCarry LOCALB Transport g\(generation) \(suffix)")
        }
        let certificate: Certificate
        do {
            certificate = try Certificate(
                version: .v3,
                serialNumber: Certificate.SerialNumber(bytes: serial),
                publicKey: Certificate.PublicKey(key.publicKey),
                notValidBefore: Date().addingTimeInterval(-86_400),
                notValidAfter: Date().addingTimeInterval(10 * 365 * 86_400),
                issuer: name,
                subject: name,
                signatureAlgorithm: .ecdsaWithSHA256,
                extensions: Certificate.Extensions(),
                issuerPrivateKey: Certificate.PrivateKey(key))
        } catch {
            throw LOCALBStatus.transportIdentityCorrupt
        }
        var serializer = DER.Serializer()
        try certificate.serialize(
            into: &serializer, withIdentifier: Certificate.defaultIdentifier)
        let record = Record(
            generation: generation,
            certificateDER: serializer.serializedBytes,
            keyDER: Array(key.derRepresentation))
        return (record, try spkiSHA256Hex(ofCertificateDER: record.certificateDER))
    }

    /// SHA-256 of the DER-encoded SubjectPublicKeyInfo.
    ///
    /// Same rule as the Apple path: the SPKI DER is produced by DER-serializing
    /// `Certificate.PublicKey`, whose default identifier *is* SPKI —
    /// `subjectPublicKeyInfoBytes` returns algorithm-specific key bytes instead.
    static func spkiSHA256Hex(ofCertificateDER der: [UInt8]) throws -> String {
        let certificate = try Certificate(derEncoded: der[...])
        var serializer = DER.Serializer()
        try certificate.publicKey.serialize(
            into: &serializer,
            withIdentifier: Certificate.PublicKey.defaultIdentifier)
        return LOCALBBinary.hexLower(Array(SHA256.hash(data: Data(serializer.serializedBytes))))
    }

    // MARK: - Storage

    static func load(_ url: URL) throws -> Record? {
        guard let data = try readBytes(url) else { return nil }
        let record: Record
        do {
            record = try decode(data)
        } catch {
            throw LOCALBStatus.transportIdentityCorrupt
        }
        // A record whose certificate does not belong to its key cannot serve
        // TLS, and guessing which half is wrong would hide a broken file.
        guard (try? certificateMatchesKey(record)) == true else {
            throw LOCALBStatus.transportIdentityCorrupt
        }
        return record
    }

    static func loadOrCreate(_ url: URL, generation: UInt32) throws -> Record {
        if let existing = try load(url) { return existing }
        let made = try generate(generation: generation).record
        switch try create(url, record: made) {
        case .created:
            return made
        case .exists:
            // Another writer got there first; their identity is the one stored.
            guard let winner = try load(url) else { throw LOCALBStatus.transportIdentityCorrupt }
            return winner
        }
    }

    static func create(_ url: URL, record: Record) throws -> Creation {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            #if !os(Windows)
            guard chmod(directory.path, 0o700) == 0 else {
                throw LOCALBStatus.keychainUnavailable
            }
            #endif
        } catch {
            throw LOCALBStatus.keychainUnavailable
        }
        let root: LOCALBRoot
        do {
            root = try localbParentRoot(of: url)
        } catch {
            throw LOCALBStatus.keychainUnavailable
        }
        defer { LOCALBFileHost.closeRoot(root) }
        let file: LOCALBFile
        do {
            file = try LOCALBFileHost.open(
                url.lastPathComponent, in: root,
                access: .readWrite, creation: .createNew)
        } catch LOCALBFileHostError.exists {
            return .exists
        } catch {
            throw LOCALBStatus.keychainUnavailable
        }
        defer { LOCALBFileHost.close(file) }
        let bytes = Data(try encode(record).utf8)
        let written = bytes.withUnsafeBytes {
            LOCALBFileHost.write(file, from: $0.baseAddress!, count: bytes.count)
        }
        guard written == bytes.count, (try? LOCALBFileHost.sync(file)) != nil else {
            // A half-written identity must not become the store's next answer.
            #if os(Windows)
            try? FileManager.default.removeItem(at: url)
            #else
            _ = unlink(url.path)
            #endif
            throw LOCALBStatus.keychainUnavailable
        }
        return .created
    }

    private static func readBytes(_ url: URL) throws -> Data? {
        let root: LOCALBRoot
        do {
            root = try localbParentRoot(of: url)
        } catch LOCALBFileHostError.notFound {
            return nil
        } catch {
            throw LOCALBStatus.keychainUnavailable
        }
        defer { LOCALBFileHost.closeRoot(root) }
        let file: LOCALBFile
        do {
            file = try LOCALBFileHost.open(
                url.lastPathComponent, in: root,
                access: .read, creation: .existing)
        } catch LOCALBFileHostError.notFound {
            return nil
        } catch {
            throw LOCALBStatus.keychainUnavailable
        }
        defer { LOCALBFileHost.close(file) }
        guard let facts = try? LOCALBFileHost.facts(of: file),
              facts.isRegular, facts.isPrivate else {
            // A shared, foreign or non-regular entry is not an identity this
            // store wrote, so it is refused rather than interpreted.
            throw LOCALBStatus.keychainUnavailable
        }
        // A certificate plus a P-256 key is well under a kilobyte; anything
        // this large is not the record this store writes.
        guard facts.size > 0, facts.size <= 8 * 1024 else {
            throw LOCALBStatus.transportIdentityCorrupt
        }
        var bytes = [UInt8](repeating: 0, count: Int(facts.size))
        let read = bytes.withUnsafeMutableBytes {
            LOCALBFileHost.read(file, into: $0.baseAddress!, count: Int(facts.size))
        }
        guard read == Int(facts.size) else { throw LOCALBStatus.keychainUnavailable }
        return Data(bytes)
    }

    // MARK: - Envelope

    private struct Envelope: Codable {
        var version: Int
        var generation: UInt32
        var certificate: String
        var key: String
    }

    private static func encode(_ record: Record) throws -> String {
        let envelope = Envelope(
            version: 1,
            generation: record.generation,
            certificate: Data(record.certificateDER).base64EncodedString(),
            key: Data(record.keyDER).base64EncodedString())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(envelope),
              let text = String(data: data, encoding: .utf8) else {
            throw LOCALBStatus.transportIdentityCorrupt
        }
        return text
    }

    private static func decode(_ data: Data) throws -> Record {
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.version == 1,
              let certificate = Data(base64Encoded: envelope.certificate),
              let key = Data(base64Encoded: envelope.key),
              !certificate.isEmpty, !key.isEmpty else {
            throw LOCALBStatus.transportIdentityCorrupt
        }
        return Record(
            generation: envelope.generation,
            certificateDER: [UInt8](certificate),
            keyDER: [UInt8](key))
    }

    /// The stored key must be the one the stored certificate was issued for;
    /// a mismatch is reported as a corrupt identity, never repaired in place.
    private static func certificateMatchesKey(_ record: Record) throws -> Bool {
        let key = try P256.Signing.PrivateKey(derRepresentation: Data(record.keyDER))
        let certificate = try Certificate(derEncoded: record.certificateDER[...])
        return certificate.publicKey == Certificate.PublicKey(key.publicKey)
    }
}

#endif
