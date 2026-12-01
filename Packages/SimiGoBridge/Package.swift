// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SimiGoBridge",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "SimiGoBridge", targets: ["SimiGoBridge"]),
        .executable(name: "simigo-bridge", targets: ["simigo-bridge"]),
    ],
    targets: [
        .target(name: "SimiGoBridge", path: "Sources/SimiGoBridge"),
        .executableTarget(
            name: "simigo-bridge",
            dependencies: ["SimiGoBridge"],
            path: "Sources/simigo-bridge"
        ),
        .testTarget(
            name: "SimiGoBridgeTests",
            dependencies: ["SimiGoBridge"],
            path: "Tests/SimiGoBridgeTests"
        ),
    ]
)
