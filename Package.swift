// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Deskhand",
    platforms: [.macOS(.v26)],
    targets: [
        .target(name: "DeskhandCore", resources: [.copy("Resources/checker.py")]),
        .executableTarget(name: "deskhand", dependencies: ["DeskhandCore"]),
        .executableTarget(name: "DeskhandApp", dependencies: ["DeskhandCore"]),
        // A throwaway mail window used by scripts/e2e.sh. Never shipped.
        .executableTarget(name: "FixtureApp", path: "Tests/FixtureApp"),
        .testTarget(name: "DeskhandCoreTests", dependencies: ["DeskhandCore"]),
    ],
    swiftLanguageModes: [.v5]
)
