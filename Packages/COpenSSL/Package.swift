// swift-tools-version:5.9
import PackageDescription

/// OpenSSL as the system library it is: no sources, no vendoring.
///
/// The point of this package is to keep TLS off the Swift dependency graph. The
/// library that terminates TLS is the one the OS ships and patches; this target
/// only names it. It is built on the platforms whose `SocketTransport` can reach
/// it (Linux today, Windows stays fail-closed until SChannel).
let package = Package(
    name: "COpenSSL",
    products: [
        .library(name: "COpenSSL", targets: ["COpenSSL"])
    ],
    targets: [
        .systemLibrary(name: "COpenSSL", path: "Sources/COpenSSL")
    ]
)
