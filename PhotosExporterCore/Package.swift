// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "PhotosExporterCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PhotosExporterCore", targets: ["PhotosExporterCore"]),
    ],
    targets: [
        .target(name: "PhotosExporterCore"),
        .testTarget(
            name: "PhotosExporterCoreTests",
            dependencies: ["PhotosExporterCore"]
        ),
    ]
)
