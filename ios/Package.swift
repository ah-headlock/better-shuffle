// swift-tools-version:5.9
// Lets the core logic and its tests run natively on the Mac with `swift test`,
// so no iPhone Simulator is needed. The app itself is built from project.yml.
import PackageDescription

let package = Package(
    name: "BetterShuffleCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    targets: [
        .target(name: "BetterShuffle", path: "BetterShuffle/Core"),
        .testTarget(name: "BetterShuffleTests", dependencies: ["BetterShuffle"], path: "BetterShuffleTests"),
    ]
)
