// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "Tuner",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Tuner", targets: ["Tuner"]),
        .library(name: "TunerCore", targets: ["TunerCore"])
    ],
    targets: [
        .binaryTarget(
            name: "VLCKit",
            url: "https://download.videolan.org/cocoapods/prod/VLCKit-4.0-20261217-1231.zip",
            checksum: "e591ce378ebcb8ee3f8d1317b880cfd9aa40d52a5572a1cf322c8b90de681270"
        ),
        .target(
            name: "TunerCore",
            path: "Sources/TunerCore"
        ),
        .executableTarget(
            name: "Tuner",
            dependencies: ["TunerCore", "VLCKit"],
            path: "Sources/Tuner"
        ),
        .testTarget(
            name: "TunerCoreTests",
            dependencies: ["TunerCore"],
            path: "Tests/TunerCoreTests"
        )
    ]
)
