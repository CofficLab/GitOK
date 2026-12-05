// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PluginGitConflictResolver",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "PluginGitConflictResolver",
            targets: ["PluginGitConflictResolver"]
        ),
    ],
    dependencies: [
        .package(path: "../KitGitOKLocalization"),
        .package(url: "https://github.com/lumi-softworks/LumiKernel.git", from: "1.1.3"),
        .package(path: "../KitGit"),
        .package(path: "../KitOpenIn"),
        .package(url: "https://github.com/lumi-softworks/LumiLogging.git", from: "1.0.4"),
        .package(url: "https://github.com/lumi-softworks/LumiUI.git", from: "1.23.0"),
        .package(path: "../ProviderGitRepositoryWatch"),
        .package(path: "../ProviderGit"),
        .package(path: "../ProviderProjects"),
        .package(path: "../ProviderRootView"),
        .package(path: "../ProviderWorkspaceScene"),
        .package(path: "../ProviderGitConflictResolver"),
        .package(url: "https://github.com/lumi-softworks/LumiProviders.git", from: "1.28.4")
    ],
    targets: [
        .target(
            name: "PluginGitConflictResolver",
            dependencies: [
                .product(name: "KitGitOKLocalization", package: "KitGitOKLocalization"),
                .product(name: "KernelCore", package: "LumiKernel"),
                .product(name: "KitGit", package: "KitGit"),
                .product(name: "KitOpenIn", package: "KitOpenIn"),
                .product(name: "LumiLoggingKit", package: "LumiLogging"),
                .product(name: "LumiUI", package: "LumiUI"),
                .product(name: "ProviderGitRepositoryWatch", package: "ProviderGitRepositoryWatch"),
                .product(name: "ProviderGit", package: "ProviderGit"),
                .product(name: "ProviderProjects", package: "ProviderProjects"),
                .product(name: "GitOKProviderRootView", package: "ProviderRootView"),
                .product(name: "ProviderRootView", package: "LumiProviders"),
                .product(name: "ProviderStatusBar", package: "LumiProviders"),
                .product(name: "ProviderWorkspaceScene", package: "ProviderWorkspaceScene"),
                .product(name: "ProviderDocsView", package: "LumiProviders"),
                .product(name: "ProviderGitConflictResolver", package: "ProviderGitConflictResolver"),
            ],
            path: "Sources/PluginGitConflictResolver",
            resources: [
                .process("../../Resources/Localizable.xcstrings")
            ]
        ),
        .testTarget(
            name: "PluginGitConflictResolverTests",
            dependencies: [
                "PluginGitConflictResolver",
                .product(name: "KernelCore", package: "LumiKernel"),
                .product(name: "KitGit", package: "KitGit"),
                .product(name: "LumiUI", package: "LumiUI"),
                .product(name: "ProviderGit", package: "ProviderGit"),
                .product(name: "ProviderProjects", package: "ProviderProjects"),
                .product(name: "ProviderGitRepositoryWatch", package: "ProviderGitRepositoryWatch"),
                .product(name: "ProviderGitConflictResolver", package: "ProviderGitConflictResolver"),
                .product(name: "GitOKProviderRootView", package: "ProviderRootView"),
                .product(name: "ProviderRootView", package: "LumiProviders"),
                .product(name: "ProviderWorkspaceScene", package: "ProviderWorkspaceScene"),
                .product(name: "ProviderStatusBar", package: "LumiProviders"),
                .product(name: "ProviderDocsView", package: "LumiProviders"),
            ],
            path: "Tests/PluginGitConflictResolverTests"
        ),
    ]
)
