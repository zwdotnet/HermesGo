// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AgentAppCore",
    defaultLocalization: "zh-Hans",
    platforms: [
        .iOS(.v15)
    ],
    products: [
        .library(
            name: "AgentAppCore",
            targets: ["AgentAppCore"]
        )
    ],
    targets: [
        .target(
            name: "AgentAppCore",
            path: "Sources/AgentAppCore",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        )
    ]
)
