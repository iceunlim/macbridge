// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacBridgeMac",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "MacBridgeCore", targets: ["MacBridgeCore"]),
        .executable(name: "MacBridgeAgent", targets: ["MacBridgeAgent"])
    ],
    targets: [
        .target(
            name: "TypedStreamUnarchiver",
            path: "Sources/TypedStreamUnarchiver",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("Foundation")
            ]
        ),
        .target(
            name: "MacBridgeCore",
            dependencies: ["TypedStreamUnarchiver"],
            path: "Sources/MacBridgeCore"
        ),
        .executableTarget(
            name: "MacBridgeAgent",
            dependencies: ["MacBridgeCore"],
            path: "Sources/MacBridgeAgent"
        ),
        .testTarget(
            name: "MacBridgeCoreTests",
            dependencies: ["MacBridgeCore", "TypedStreamUnarchiver"],
            path: "Tests/MacBridgeCoreTests"
        )
    ]
)
