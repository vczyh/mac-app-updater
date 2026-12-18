// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TestHost",
    platforms: [.macOS(.v15)],
    dependencies: [.package(name: "mac-app-updater", path: "../..")],
    targets: [.executableTarget(name: "TestHost", dependencies: [
        .product(name: "MacAppUpdater", package: "mac-app-updater")
    ], path: ".", sources: ["UpdateApp.swift"])]
)
