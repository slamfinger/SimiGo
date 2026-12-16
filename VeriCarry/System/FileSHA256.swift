import Foundation
import VeriCarryRuntimeContract

// The file digest behind checkpoint content identity and the engine identity
// ledger. It used to be `NativeMLX.sha256HexOfFile`, which made the portable
// ledger name the Apple-only engine to hash an artifact; the body needs nothing
// from that engine.

/// Streams SHA-256 over a file in O(chunk) memory: checkpoint content
/// identity must never pull a multi-GiB representation into RAM, and this
/// lifecycle-boundary operation must stay out of the generation hot path.
func sha256HexOfFile(at url: URL, chunkBytes: Int = 4 << 20) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = NativeSHA256.Hasher()
    while true {
        let chunk = try handle.read(upToCount: chunkBytes)
        guard let chunk, !chunk.isEmpty else { break }
        let data = chunk
        #if canImport(ObjectiveC)
        autoreleasepool {
            hasher.update(data)
        }
        #else
        // No autorelease pool off Apple; the chunk is already scoped to this pass.
        hasher.update(data)
        #endif
    }
    return hasher.finalize()
}
