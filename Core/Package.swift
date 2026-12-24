// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Core",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "S3Core", targets: ["S3Core"]),
        .library(name: "KubeCore", targets: ["KubeCore"]),
        .library(name: "PreviewCore", targets: ["PreviewCore"]),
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
        // Runs checks against real servers from the command line.
        .executableTarget(name: "Checks", dependencies: ["S3Core", "KubeCore"]),
        .testTarget(name: "S3CoreTests", dependencies: ["S3Core"]),
        .testTarget(name: "KubeCoreTests", dependencies: ["KubeCore"]),
        .testTarget(name: "PreviewCoreTests", dependencies: ["PreviewCore"]),
    ]
)
