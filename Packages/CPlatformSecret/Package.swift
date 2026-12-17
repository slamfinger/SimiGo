// swift-tools-version:5.9
import PackageDescription

/// OS secret backends behind one C surface:
/// - Windows: per-user DPAPI (`CryptProtectData` / `CryptUnprotectData`)
/// - Linux: libsecret loaded with `dlopen` so no dev headers are required
///
/// Swift's WinSDK module does not expose DPAPI through a stable surface here;
/// the C compiler already sees the Windows SDK headers. On Linux the runtime
/// library is present on desktop images while the `-dev` package is not, so
/// the symbols are resolved at runtime and absence is a normal fallback.
let package = Package(
    name: "CPlatformSecret",
    products: [
        .library(name: "CPlatformSecret", targets: ["CPlatformSecret"])
    ],
    targets: [
        .target(
            name: "CPlatformSecret",
            path: "Sources/CPlatformSecret",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedLibrary("crypt32", .when(platforms: [.windows])),
                .linkedLibrary("dl", .when(platforms: [.linux]))
            ]
        )
    ]
)
