// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacAppUpdater",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "MacAppUpdater", targets: ["MacAppUpdater"]),
        .executable(name: "MacAppUpdaterHelper", targets: ["MacAppUpdaterHelper"]),
    ],
    targets: [
        .target(name: "UpdaterPOSIX"),
        .target(name: "MacAppUpdaterCore", dependencies: ["UpdaterPOSIX"]),
        .target(name: "MacAppUpdater", dependencies: ["MacAppUpdaterCore"]),
        .executableTarget(name: "MacAppUpdaterHelper", dependencies: ["MacAppUpdaterCore"]),
        .testTarget(name: "MacAppUpdaterTests", dependencies: ["MacAppUpdater", "MacAppUpdaterCore"]),
    ]
)
