// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Tools",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Tools", targets: ["Tools"]),
        .executable(name: "SleepHelper", targets: ["SleepHelper"])
    ],
    targets: [
        .target(name: "ClipboardKit"),
        .target(name: "SleepKit"),
        .executableTarget(name: "Tools", dependencies: ["ClipboardKit", "SleepKit"]),
        .executableTarget(name: "SleepHelper", dependencies: ["SleepKit"]),
        .testTarget(name: "ClipboardKitTests", dependencies: ["ClipboardKit"]),
        .testTarget(name: "SleepKitTests", dependencies: ["SleepKit"]),
        .testTarget(name: "ToolsTests", dependencies: ["Tools", "ClipboardKit"])
    ],
    swiftLanguageModes: [.v5]
)
