// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Core",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "S3Core", targets: ["S3Core"]),
        .library(name: "KubeCore", targets: ["KubeCore"]),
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
        // Milestone 0 only: runs the S3 and kubeconfig checks from the command line.
        .executableTarget(name: "Checks", dependencies: ["S3Core", "KubeCore"]),
        .testTarget(name: "S3CoreTests", dependencies: ["S3Core"]),
        .testTarget(name: "KubeCoreTests", dependencies: ["KubeCore"]),
    ]
)
