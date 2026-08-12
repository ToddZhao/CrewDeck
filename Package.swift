// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CrewDeck",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Sparkle — auto-update framework. Pinned to 2.6+ for stable
        // SPUStandardUpdaterController + ed25519 signature verification.
        .package(url: "https://github.com/sparkle-project/Sparkle.git", from: "2.6.0"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.0.0"),
    ],
    targets: [
        .target(
            name: "CrewDeckCore",
            path: "Sources/CrewDeckCore"
        ),
        .executableTarget(
            name: "CrewDeck",
            dependencies: [
                "CrewDeckCore",
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "Yams", package: "Yams"),
            ],
            path: "Sources/CrewDeck",
            resources: [
                .copy("Resources")
            ]
        ),
        .executableTarget(
            name: "crewdeck-bridge",
            dependencies: ["CrewDeckCore"],
            path: "Sources/CrewDeckBridge"
        ),
        .testTarget(
            name: "CrewDeckCoreTests",
            dependencies: ["CrewDeckCore"],
            path: "Tests/CrewDeckCoreTests"
        ),
        .testTarget(
            name: "CrewDeckTests",
            dependencies: [
                "CrewDeck",
                .product(name: "Yams", package: "Yams"),
            ],
            path: "Tests/CrewDeckTests"
        ),
    ]
)
