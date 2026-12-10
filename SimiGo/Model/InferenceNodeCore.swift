import Foundation

/// The node constants every host needs, on every platform.
///
/// The rest of `InferenceNodeDefaults` (mDNS naming, LAN detection) is macOS
/// shell code and stays in `InferenceNodeCfg.swift`; these three values are
/// what a Windows/Linux host reads before it has a shell at all.
public enum InferenceNodeDefaults {
    nonisolated public static let apiPort: Int = 8000
    nonisolated public static let defaultBindHost: String = "127.0.0.1"
    nonisolated public static let lanBindHost: String = "0.0.0.0"
}
