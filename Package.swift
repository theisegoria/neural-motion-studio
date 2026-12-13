// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "NeuralMotionStudio",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "StudioKit", targets: ["StudioKit"]),
        .executable(name: "neural-motion", targets: ["CommandLineTool"])
    ],
    targets: [
        .systemLibrary(name: "CMotion", path: "Runtime"),
        .target(name: "StudioKit", dependencies: ["CMotion"], path: "Sources/Kit"),
        .executableTarget(name: "CommandLineTool", dependencies: ["StudioKit"], path: "Sources/CLI"),
        .testTarget(name: "KitTests", dependencies: ["StudioKit", "CMotion"], path: "Tests/KitTests")
    ]
)
