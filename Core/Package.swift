// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Core",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "S3Core", targets: ["S3Core"]),
        .library(name: "KubeCore", targets: ["KubeCore"]),
        .library(name: "PreviewCore", targets: ["PreviewCore"]),
        .library(name: "FinderCore", targets: ["FinderCore"]),
        .library(name: "InsightCore", targets: ["InsightCore"]),
        .library(name: "AssistantCore", targets: ["AssistantCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/awslabs/aws-sdk-swift", exact: "1.8.55"),
        .package(url: "https://github.com/jpsim/Yams", exact: "6.4.1"),
    ],
    targets: [
        .target(name: "S3Core", dependencies: [
            .product(name: "AWSS3", package: "aws-sdk-swift"),
            .product(name: "AWSSDKIdentity", package: "aws-sdk-swift"),
        ]),
        .target(name: "KubeCore", dependencies: ["S3Core", .product(name: "Yams", package: "Yams")]),
        // What a file is and how to show it. Knows nothing about S3.
        .target(name: "PreviewCore", dependencies: [.product(name: "Yams", package: "Yams")]),
        // What Finder knows about buckets, and how changes go both ways. Knows nothing about File Provider.
        .target(name: "FinderCore", dependencies: ["S3Core"]),
        // Lets AI assistants read the chosen buckets, through the Model Context Protocol. Reads only.
        .target(name: "AssistantCore", dependencies: ["S3Core", "PreviewCore", "InsightCore"]),
        // What is in a bucket: scan, search, compare, versions and new objects.
        .target(name: "InsightCore", dependencies: ["S3Core", "PreviewCore"]),
        // Runs checks against real servers from the command line.
        .executableTarget(name: "Checks", dependencies: ["S3Core", "KubeCore", "FinderCore", "InsightCore"]),
        .testTarget(name: "FinderCoreTests", dependencies: ["FinderCore"]),
        .testTarget(name: "InsightCoreTests", dependencies: ["InsightCore"]),
        .testTarget(name: "AssistantCoreTests", dependencies: ["AssistantCore"]),
        .testTarget(name: "S3CoreTests", dependencies: ["S3Core"]),
        .testTarget(name: "KubeCoreTests", dependencies: ["KubeCore"]),
        .testTarget(name: "PreviewCoreTests", dependencies: ["PreviewCore"]),
    ]
)
