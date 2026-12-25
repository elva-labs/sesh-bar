// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "sesh-bar",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/elva-labs/KeyboardShortcuts", exact: "2.4.0-elva.1"),
    ],
    targets: [
        .target(name: "AwseshCore", path: "Sources/AwseshCore"),
        .executableTarget(
            name: "SeshBar",
            dependencies: [
                "AwseshCore",
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
            ],
            path: "Sources/SeshBar"
        ),
        .testTarget(name: "AwseshCoreTests", dependencies: ["AwseshCore"], path: "Tests/AwseshCoreTests"),
        .testTarget(name: "SeshBarTests", dependencies: ["SeshBar", "AwseshCore"], path: "Tests/SeshBarTests"),
    ]
)
