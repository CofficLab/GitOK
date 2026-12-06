// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ProviderWorkspaceScene",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(
            name: "ProviderWorkspaceScene",
            targets: ["ProviderWorkspaceScene"]
        ),
    ],
    dependencies: [
        .package(path: "../KitGitOKLocalization"),
        .package(url: "https://github.com/lumi-softworks/LumiUI.git", from: "1.23.0"),
    ],
    targets: [
        .target(
            name: "ProviderWorkspaceScene",
            dependencies: [
                .product(name: "KitGitOKLocalization", package: "KitGitOKLocalization"),
                .product(name: "LumiUI", package: "LumiUI"),
            ],
            path: "Sources/ProviderWorkspaceScene",
            resources: [
                .process("../../Resources/Localizable.xcstrings")
            ]
        ),
        .testTarget(
            name: "ProviderWorkspaceSceneTests",
            dependencies: ["ProviderWorkspaceScene"]
        ),
    ]
)
