// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "HomeVideoStudio",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DiscCore", targets: ["DiscCore"]),
        .executable(name: "HomeVideoStudio", targets: ["HomeVideoStudio"]),
        .executable(name: "discstudio", targets: ["DiscStudioCLI"]),
        .executable(name: "DiscWriteHelper", targets: ["DiscWriteHelper"]),
        .executable(name: "backlog-checks", targets: ["BacklogCoreTests"]),
        .executable(name: "verified-writer-checks", targets: ["VerifiedWriterTests"]),
        .executable(name: "chapter-navigation-checks", targets: ["ChapterNavigationTests"]),
        .executable(name: "page-asset-checks", targets: ["PageAssetTests"]),
        .executable(name: "format-preparation-checks", targets: ["FormatPreparationTests"]),
        .executable(name: "automatic-preparation-checks", targets: ["AutomaticPreparationTests"]),
        .executable(name: "disc-template-checks", targets: ["DiscTemplateTests"]),
        .executable(name: "deinterlace-policy-checks", targets: ["DeinterlacePolicyTests"]),
        .executable(name: "iso-cleanup-checks", targets: ["ISOImageCleanupTests"]),
        .executable(name: "discstudio-checks", targets: ["DiscCoreTests"])
    ],
    targets: [
        .target(name: "DiscCore", resources: [.process("Resources")]),
        .target(name: "BacklogCore", dependencies: ["DiscCore"]),
        .target(name: "StudioSession", dependencies: ["DiscCore"], path: "Sources/HomeVideoStudio/Session"),
        .executableTarget(name: "HomeVideoStudio", dependencies: ["DiscCore", "StudioSession", "BacklogCore"], exclude: ["Session"]),
        .executableTarget(name: "DiscStudioCLI", dependencies: ["DiscCore", "BacklogCore"]),
        .executableTarget(name: "DiscWriteHelper", dependencies: ["DiscCore", "BacklogCore"]),
        .executableTarget(name: "BacklogCoreTests", dependencies: ["DiscCore", "BacklogCore"], path: "Tests/BacklogCoreTests"),
        .executableTarget(name: "VerifiedWriterTests", dependencies: ["DiscCore", "BacklogCore"], path: "Tests/VerifiedWriterTests"),
        .executableTarget(name: "ChapterNavigationTests", dependencies: ["DiscCore"], path: "Tests/ChapterNavigationTests"),
        .executableTarget(name: "PageAssetTests", dependencies: ["DiscCore"], path: "Tests/PageAssetTests"),
        .executableTarget(name: "FormatPreparationTests", dependencies: ["DiscCore"], path: "Tests/FormatPreparationTests"),
        .executableTarget(name: "AutomaticPreparationTests", dependencies: ["DiscCore"], path: "Tests/AutomaticPreparationTests"),
        .executableTarget(name: "DiscTemplateTests", dependencies: ["DiscCore"], path: "Tests/DiscTemplateTests"),
        .executableTarget(name: "DeinterlacePolicyTests", dependencies: ["DiscCore"], path: "Tests/DeinterlacePolicyTests"),
        .executableTarget(name: "ISOImageCleanupTests", dependencies: ["DiscCore"], path: "Tests/ISOImageCleanupTests"),
        .executableTarget(name: "DiscCoreTests", dependencies: ["DiscCore", "StudioSession"], path: "Tests/DiscCoreTests")
    ]
)
