// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BrewAppsCenter",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "BrewAppsCenterCore",
            targets: ["BrewAppsCenterCore"]
        ),
        .executable(
            name: "BrewAppsCenter",
            targets: ["BrewAppsCenterApp"]
        )
    ],
    targets: [
        .target(
            name: "BrewAppsCenterCore",
            path: "Sources/BrewAppsCenterCore"
        ),
        .executableTarget(
            name: "BrewAppsCenterApp",
            dependencies: ["BrewAppsCenterCore"],
            path: "Sources/BrewAppsCenterApp"
        ),
        .testTarget(
            name: "BrewAppsCenterTests",
            dependencies: ["BrewAppsCenterCore"],
            path: "Tests/BrewAppsCenterTests"
        )
    ]
)
