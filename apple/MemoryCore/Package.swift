// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MemoryCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "MemoryCore",
            targets: ["MemoryCore"]
        )
    ],
    targets: [
        .target(
            name: "MemoryCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("Accelerate"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Security"),
                .linkedFramework("Speech")
            ]
        ),
        .testTarget(
            name: "MemoryCoreTests",
            dependencies: ["MemoryCore"]
        )
    ]
)
