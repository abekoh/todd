// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "todd",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "ToddCore", targets: ["ToddCore"]),
        .executable(name: "todd", targets: ["ToddCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.12.1"),
        .package(url: "https://github.com/jpsim/Yams", from: "6.4.1"),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.8.2"),
    ],
    targets: [
        .target(
            name: "ToddCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "Yams", package: "Yams"),
            ]
        ),
        .executableTarget(
            name: "ToddCLI",
            dependencies: [
                "ToddCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(name: "ToddCoreTests", dependencies: ["ToddCore"]),
        .testTarget(name: "ToddCLITests", dependencies: ["ToddCLI"]),
    ]
)
