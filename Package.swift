// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "todd",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "ToddCore", targets: ["ToddCore"]),
        .executable(name: "todd", targets: ["ToddCLI"]),
        .executable(name: "ToddApp", targets: ["ToddApp"]),
        .executable(name: "gmail-plugin", targets: ["GmailPlugin"]),
        .executable(name: "github-plugin", targets: ["GitHubPlugin"]),
        .executable(name: "hc-plugin", targets: ["HcPlugin"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.12.1"),
        .package(url: "https://github.com/jpsim/Yams", from: "6.4.1"),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.8.2"),
    ],
    targets: [
        .binaryTarget(name: "GhosttyKit", path: "Vendor/Ghostty/GhosttyKit.xcframework"),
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
        .target(
            name: "ToddUI",
            dependencies: ["ToddCore", "GhosttyKit"],
            linkerSettings: [.linkedFramework("Carbon"), .linkedLibrary("c++")]
        ),
        // 外部プロセスとして動くので、ToddCoreには依存しない。
        .executableTarget(name: "GmailPlugin"),
        .executableTarget(name: "GitHubPlugin"),
        .executableTarget(name: "HcPlugin"),
        // hcを使わない、テスト専用の端末プラグイン
        .executableTarget(name: "SampleTerminal", path: "Tests/SampleTerminal"),
        .executableTarget(name: "ToddApp", dependencies: ["ToddUI"]),
        .testTarget(name: "ToddUITests", dependencies: ["ToddUI", "ToddCLI", "HcPlugin", "SampleTerminal"]),
        .testTarget(name: "ToddCoreTests", dependencies: ["ToddCore", "GmailPlugin", "GitHubPlugin", "HcPlugin"]),
        .testTarget(name: "ToddCLITests", dependencies: ["ToddCLI"]),
    ]
)
