// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SnippingTool",
    platforms: [
        .macOS(.v26),
    ],
    products: [
        .library(name: "SnipCore", targets: ["SnipCore"]),
        .executable(name: "SnippingTool", targets: ["SnippingTool"]),
    ],
    targets: [
        .target(
            name: "SnipCore",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .executableTarget(
            name: "SnippingTool",
            dependencies: ["SnipCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .defaultIsolation(MainActor.self),
            ]
        ),
        .testTarget(
            name: "SnipCoreTests",
            dependencies: ["SnipCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
