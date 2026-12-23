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
        .target(
            name: "TunerCore",
            path: "Sources/TunerCore"
        ),
        .executableTarget(
            name: "Tuner",
            dependencies: ["TunerCore"],
            path: "Sources/Tuner"
        ),
        .testTarget(
            name: "TunerCoreTests",
            dependencies: ["TunerCore"],
            path: "Tests/TunerCoreTests"
        )
    ]
)
