import Foundation
import XCTest

@testable import SimiGoRuntimeContract

/// 外部向量，不是「自己和自己比」。
///
/// `hexDigest` 的十六进制编码从 `String(format: "%02x", …)` 换成 nibble 表
/// （每个 digest 快 74 倍）。同模块内两边都用同一个函数比对的测试抓不到
/// 编码写错，只有钉住 NIST 的已知答案才能。生产库里的 `content_sha256`
/// 全是旧实现写下的，编码一变，完整性校验会整体失配。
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
        let digest = NativeSHA256.hexDigest(Data("SimiGo".utf8))
        XCTAssertEqual(digest.count, 64)
        XCTAssertEqual(digest, digest.lowercased())
        XCTAssertTrue(digest.allSatisfy { $0.isHexDigit })
    }
}
