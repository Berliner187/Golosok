// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "GolosokUpdates",
    platforms: [.macOS(.v14)],
    products: [.library(name: "GolosokUpdates", targets: ["GolosokUpdates"])],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.10.1")
    ],
    targets: [
        .target(name: "GolosokUpdates", dependencies: ["Sparkle"]),
        .testTarget(name: "GolosokUpdatesTests", dependencies: ["GolosokUpdates"])
    ]
)
