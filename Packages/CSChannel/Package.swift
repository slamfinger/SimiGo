// swift-tools-version:5.9
import PackageDescription

/// SChannel (secur32) behind a small C surface.
///
/// Swift's WinSDK module has no `sspi.h` or `schannel.h`, so the SSPI entry
/// points and SCHANNEL_CRED layout are not importable from Swift. The C
/// compiler that SwiftPM already uses on Windows can see those headers, so
/// this target is the whole of the Windows TLS dependency: the OS library the
/// OS patches, with no vendored TLS stack.
let package = Package(
    name: "CSChannel",
    products: [
        .library(name: "CSChannel", targets: ["CSChannel"])
    ],
    targets: [
        .target(
            name: "CSChannel",
            path: "Sources/CSChannel",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedLibrary("secur32"),
                .linkedLibrary("crypt32"),
                .linkedLibrary("ncrypt")
            ]
        )
    ]
)
