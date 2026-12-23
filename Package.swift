// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LudportKit",
    platforms: [.iOS(.v15), .macOS(.v12), .visionOS(.v1)],
    products: [
        .library(name: "LudportKit", targets: ["LudportKit"]),
    ],
    targets: [
        .target(
            name: "LudportKit",
            resources: [.copy("PrivacyInfo.xcprivacy")]
        ),
        .testTarget(name: "LudportKitTests", dependencies: ["LudportKit"]),
    ]
)
