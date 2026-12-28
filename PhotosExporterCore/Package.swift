// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "PhotosExporterCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PhotosExporterCore", targets: ["PhotosExporterCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.0"),
    ],
    targets: [
        .target(name: "PhotosExporterCore", dependencies: ["Yams"]),
        .testTarget(
            name: "PhotosExporterCoreTests",
            dependencies: ["PhotosExporterCore"]
        ),
    ]
)
