import Foundation

/// Small pure helpers used by engine diagnostics: an excerpt around a
/// divergent offset and a short content fingerprint. Neither feeds a behavior
/// decision.
nonisolated enum ExecutionPolicy {
    /// Excerpt of ~24 chars around the fork point, control chars folded to spaces.
    static nonisolated func excerpt(_ s: String, at offset: Int) -> String {
        let radius = 24
        let start = max(0, offset - radius / 2)
        let end = min(s.count, start + radius)
        guard start < end else { return "" }
        let chars = s.suffix(s.count - start).prefix(end - start)
        return String(chars.map { ($0.isNewline || $0 == "\t") ? " " : $0 })
    }

    /// FNV-1a 64-bit content fingerprint, first 8 hex — diagnostic, not a secure hash.
    static nonisolated func fingerprint(_ s: String) -> String {
        var hash: UInt64 = 0xcbf2_6482_366b_2a85
        for byte in s.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        return String(format: "%08x", UInt32(truncatingIfNeeded: hash >> 32))
    }
}
