// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VelaCore",
    defaultLocalization: "en",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
        .watchOS(.v10)
    ],
    products: [
        .library(
            name: "VelaCore",
            targets: ["VelaCore"]
        )
    ],
    targets: [
        .target(
            name: "VelaCore",
            path: "Sources/VelaCore",
            resources: [
                .process("Resources")
            ]
        ),
        .testTarget(
            name: "VelaCoreTests",
            dependencies: ["VelaCore"],
            path: "Tests/VelaCoreTests"
        )
    ]
)
