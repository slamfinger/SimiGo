import Foundation
import VeriCarryRuntimeContract

// The two path helpers the HTTP layer needs from `EnvManager`: naming a work
// root and locating an installed tool. `EnvManager.swift` is AppKit-bound, so
// these live apart for a portable server target to reach.

/// Stable root id for a registered work root: FNV-1a over the
/// standardized path — reproducible across runs, no crypto requirement.
func stableRootID(forPath path: String) -> String {
    var hash: UInt64 = 0xcbf29ce484222325
    for byte in path.utf8 {
        hash ^= UInt64(byte)
        hash = hash &* 0x100000001b3
    }
    return String(format: "%016x", hash)
}

public func findTool(_ name: String) -> String? {
    let home = NSHomeDirectory()
    let paths = ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "/usr/bin/\(name)", "\(home)/.local/bin/\(name)", "\(ManagedPaths.bin.path)/\(name)"]

    for path in paths {
        if FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
    }

    return nil
}
