// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "LoopsAIChatSDK",
    platforms: [
        .iOS(.v15)
    ],
    products: [
        .library(
            name: "LoopsAIChatSDK",
            targets: ["LoopsAIChatSDK"]
        ),
        .library(
            name: "LoopsAIAnalytics",
            targets: ["LoopsAIAnalytics"]
        )
    ],
    targets: [
        .target(
            name: "LoopsAIAnalytics",
            dependencies: [],
            path: "Sources/LoopsAIAnalytics"
        ),
        .target(
            name: "LoopsAIChatSDK",
            dependencies: ["LoopsAIAnalytics"],
            path: "Sources/LoopsAIChatSDK"
        ),
        .testTarget(
            name: "LoopsAIChatSDKTests",
            dependencies: ["LoopsAIChatSDK", "LoopsAIAnalytics"],
            path: "Tests/LoopsAIChatSDKTests"
        ),
        .testTarget(
            name: "LoopsAIAnalyticsTests",
            dependencies: ["LoopsAIAnalytics"],
            path: "Tests/LoopsAIAnalyticsTests"
        )
    ]
)
