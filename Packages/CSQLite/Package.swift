// swift-tools-version:5.9

import PackageDescription

/// The sqlite3 shim shared by the runtime contract and the collection bridge.
///
/// One module map instead of one per package: the vendored header exists only
/// because Windows has no sqlite3.h on the compiler's search path, and a second
/// copy of that header would be a second thing to keep in step.
let package = Package(
    name: "CSQLite",
    products: [
        .library(name: "CSQLite", targets: ["CSQLite"])
    ],
    targets: [
        .target(
            name: "CSQLite",
            path: "Sources/CSQLite",
            publicHeadersPath: "."
        )
    ]
)
