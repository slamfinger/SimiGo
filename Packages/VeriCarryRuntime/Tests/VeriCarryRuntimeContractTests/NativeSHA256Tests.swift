import Foundation
import XCTest

@testable import VeriCarryRuntimeContract

/// External vectors, not "comparing itself with itself".
///
/// `hexDigest`'s hex encoding changed from `String(format: "%02x", …)` to a nibble table
/// (74x faster per digest). Tests that compare both sides through the same in-module function
/// cannot catch an encoding typo; only pinning NIST known answers can. Production `content_sha256`
/// were all written by the old implementation; change the encoding and integrity checks all fail.
final class NativeSHA256Tests: XCTestCase {
    func testHexDigestMatchesKnownVectors() {
        XCTAssertEqual(
            NativeSHA256.hexDigest(Data()),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(
            NativeSHA256.hexDigest(Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(
            NativeSHA256.hexDigest(Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    }

    func testHexDigestIsLowercaseAnd64Characters() {
        let digest = NativeSHA256.hexDigest(Data("VeriCarry".utf8))
        XCTAssertEqual(digest.count, 64)
        XCTAssertEqual(digest, digest.lowercased())
        XCTAssertTrue(digest.allSatisfy { $0.isHexDigit })
    }

    /// A model checkpoint is hashed in reader-sized chunks, so a chunk that ends
    /// mid-block must not change the answer. Chunk 1 and 4096 also cross the
    /// buffered-block boundary in both directions.
    func testChunkedUpdatesAgreeWithOneCall() {
        let bytes = Data((0..<(4096 + 37)).map { UInt8($0 % 251) })
        let whole = NativeSHA256.hexDigest(bytes)
        for chunk in [1, 7, 63, 64, 65, 1000, 4096] {
            var hasher = NativeSHA256.Hasher()
            var offset = 0
            while offset < bytes.count {
                let end = min(offset + chunk, bytes.count)
                hasher.update(bytes.subdata(in: offset..<end))
                offset = end
            }
            XCTAssertEqual(hasher.finalize(), whole, "chunk size \(chunk)")
        }
    }

    /// The streaming model fingerprint hashes a reused buffer in place instead
    /// of copying each chunk into a new `Data`; both entry points must agree.
    func testRawBufferUpdatesAgreeWithDataUpdates() {
        let bytes = [UInt8]((0..<(4096 + 37)).map { UInt8($0 % 251) })
        let whole = NativeSHA256.hexDigest(Data(bytes))
        var hasher = NativeSHA256.Hasher()
        var offset = 0
        let chunk = 1000
        while offset < bytes.count {
            let end = min(offset + chunk, bytes.count)
            let slice = Array(bytes[offset..<end])
            slice.withUnsafeBufferPointer { buf in
                hasher.update(bytes: UnsafeRawBufferPointer(buf))
            }
            offset = end
        }
        XCTAssertEqual(hasher.finalize(), whole)
    }
}
