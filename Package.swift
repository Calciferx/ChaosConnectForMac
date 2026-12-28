// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "ChaosConnectForMac",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "ChaosCore", targets: ["ChaosCore"]),
        .executable(name: "chaos", targets: ["ChaosCLI"]),
        .executable(name: "ChaosConnectApp", targets: ["ChaosConnectApp"]),
    ],
    targets: [
        .target(
            name: "ChaosCore",
            linkerSettings: [
                .linkedFramework("IOBluetooth"),
                .linkedFramework("Foundation"),
            ]
        ),
        .executableTarget(
            name: "ChaosCLI",
            dependencies: ["ChaosCore"],
            linkerSettings: [
                .linkedFramework("IOBluetooth"),
                .linkedFramework("Foundation"),
            ]
        ),
        .executableTarget(
            name: "ChaosConnectApp",
            dependencies: ["ChaosCore"],
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("IOBluetooth"),
                .linkedFramework("Foundation"),
                .linkedFramework("UniformTypeIdentifiers"),
            ]
        ),
        .testTarget(
            name: "ChaosCoreTests",
            dependencies: ["ChaosCore"]
        ),
    ]
)
