import Foundation
import CryptoKit

/// Physical KV namespace: a prefix representation cannot cross a model or a KV
/// layout. The in-memory prefix pool uses it to keep candidates separate.
public struct PrefixPoolNamespace: Equatable, Hashable, Sendable {
    public let modelID: String
    public let kvFingerprint: String

    public init(modelID: String, kvFingerprint: String) {
        self.modelID = modelID
        self.kvFingerprint = kvFingerprint
    }
}

/// Rolling hash chain over token ids — order-sensitive candidate identity.
/// chain(L) commits to the ENTIRE prefix tokens[0..<L]: equality at
/// length L is equality of content and order.
public enum PrefixChain {
    public static let seed: UInt64 = 0xcbf29ce484222325

    @inlinable
    public static func fold(_ previous: UInt64, _ token: Int) -> UInt64 {
        var h = previous &* 0x100000001b3 &+ UInt64(truncatingIfNeeded: token)
        h ^= h >> 29
        h &*= 0xbf58476d1ce4e5b9
        h ^= h >> 32
        return h
    }

    /// Cumulative hashes: result[i] = chain over tokens[0...i].
    public static func cumulative(_ tokens: [Int]) -> [UInt64] {
        var h = seed
        return tokens.map { h = fold(h, $0); return h }
    }

    /// Collision-resistant commitment; the old UInt64 is not authorization.
    public static func contentDigest(
        _ tokens: [Int], domain: PrefixContentDomain
    ) -> String {
        var data = Data("vericarry-prefix-content-v1".utf8)
        data.append(0)
        data.append(contentsOf: domain.rawValue.utf8)
        data.append(0)
        var count = UInt64(tokens.count).bigEndian
        withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
        for token in tokens {
            var encoded = UInt64(bitPattern: Int64(token)).bigEndian
            withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

public enum PrefixContentDomain: String, Codable, Equatable, Hashable, Sendable {
    case tokenIDs
}
