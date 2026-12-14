// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "NeuralMotionStudio",
    platforms: [.macOS("27.0"), .iOS("27.0")],
    products: [
        .library(name: "StudioKit", targets: ["StudioKit"]),
        .library(name: "CompanionFormat", targets: ["CompanionFormat"]),
        .library(name: "CompanionLink", targets: ["CompanionLink"]),
        .library(name: "MotionCaptureCore", targets: ["MotionCaptureCore"]),
        .executable(name: "neural-motion", targets: ["CommandLineTool"])
    ],
    targets: [
        .systemLibrary(name: "CMotion", path: "Runtime"),
        .target(name: "CompanionFormat", path: "Sources/CompanionFormat"),
        .target(name: "CompanionLink", path: "Sources/CompanionLink"),
        .target(name: "MotionCaptureCore", dependencies: ["CompanionFormat", "CompanionLink"], path: "Sources/MotionCaptureCore"),
        .target(name: "StudioKit", dependencies: ["CMotion", "CompanionFormat"], path: "Sources/Kit"),
        .executableTarget(name: "CommandLineTool", dependencies: ["StudioKit"], path: "Sources/CLI"),
        .testTarget(name: "KitTests", dependencies: ["StudioKit", "CMotion"], path: "Tests/KitTests"),
        .testTarget(name: "CompanionFormatTests", dependencies: ["CompanionFormat", "StudioKit"],
                    path: "Tests/CompanionFormatTests"),
        .testTarget(name: "CompanionLinkTests", dependencies: ["CompanionLink"], path: "Tests/CompanionLinkTests"),
        .testTarget(name: "MotionCaptureCoreTests", dependencies: ["MotionCaptureCore", "CompanionFormat", "CompanionLink"],
                    path: "Tests/MotionCaptureCoreTests")
    ]
)
