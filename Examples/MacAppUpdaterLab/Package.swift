// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacAppUpdaterLab",
    platforms: [.macOS(.v15)],
    dependencies: [.package(name: "mac-app-updater", path: "../..")],
    targets: [
        .executableTarget(name: "MacAppUpdaterLab", dependencies: [
            .product(name: "MacAppUpdater", package: "mac-app-updater")
        ])
    ]
)
