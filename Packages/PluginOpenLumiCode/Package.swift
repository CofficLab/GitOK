// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PluginOpenLumiCode",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "PluginOpenLumiCode",
            targets: ["PluginOpenLumiCode"]
        ),
    ],
    dependencies: [
        .package(path: "../KitOpenIn"),
    ],
    targets: [
        .target(
            name: "PluginOpenLumiCode",
            dependencies: [
                .product(name: "KitOpenIn", package: "KitOpenIn"),
            ],
            path: "Sources/PluginOpenLumiCode"
        ),
        .testTarget(
            name: "PluginOpenLumiCodeTests",
            dependencies: ["PluginOpenLumiCode"],
            path: "Tests/PluginOpenLumiCodeTests"
        ),
    ]
)
