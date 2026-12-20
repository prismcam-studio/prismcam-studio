// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PrismCamStudio",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "PrismCamCore", targets: ["PrismCamCore"]),
        .library(name: "PrismCamSources", targets: ["PrismCamSources"]),
        .library(name: "PrismCamRender", targets: ["PrismCamRender"]),
        .library(name: "PrismCamMedia", targets: ["PrismCamMedia"]),
        .library(name: "PrismCamVirtualCam", targets: ["PrismCamVirtualCam"]),
        .executable(name: "PrismCamStudio", targets: ["PrismCamApp"])
    ],
    targets: [
        .target(
            name: "PrismCamCore",
            path: "Sources/PrismCamCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "PrismCamSources",
            dependencies: ["PrismCamCore"],
            path: "Sources/PrismCamSources",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "PrismCamRender",
            dependencies: ["PrismCamCore"],
            path: "Sources/PrismCamRender",
            exclude: ["PrismCamShaders.metal"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "PrismCamMedia",
            dependencies: ["PrismCamCore"],
            path: "Sources/PrismCamMedia",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "PrismCamVirtualCam",
            dependencies: ["PrismCamCore"],
            path: "Sources/PrismCamVirtualCam",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "PrismCamApp",
            dependencies: [
                "PrismCamCore",
                "PrismCamSources",
                "PrismCamRender",
                "PrismCamMedia",
                "PrismCamVirtualCam"
            ],
            path: "Sources/PrismCamApp",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "PrismCamTests",
            dependencies: [
                "PrismCamCore",
                "PrismCamSources",
                "PrismCamRender",
                "PrismCamMedia",
                "PrismCamVirtualCam"
            ],
            path: "Tests/PrismCamTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
