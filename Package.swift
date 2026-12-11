// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Plainsay",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PlainsayCore", targets: ["PlainsayCore"]),
        .executable(name: "PlainsayApp", targets: ["PlainsayApp"]),
        .executable(name: "BenchmarkCLI", targets: ["BenchmarkCLI"]),
        .executable(name: "MiniTranscribeServer", targets: ["MiniTranscribeServer"]),
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit", from: "1.1.0"),
        // Post-v0.18.6 revision used for the M4 benchmark. Includes Cohere's
        // Neural Engine re-export (#1243) and output-lifetime fixes (#1247).
        .package(url: "https://github.com/FluidInference/FluidAudio.git", revision: "21da845be254c736aa7f02e68e0b5e129f8deb6f"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.9.5"),
    ],
    targets: [
        .target(
            name: "PlainsayCore",
            dependencies: [
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            resources: [.process("Resources/CoreLocalizable.xcstrings")]
        ),
        .executableTarget(
            name: "PlainsayApp",
            dependencies: [
                "PlainsayCore",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            resources: [.process("Resources/Localizable.xcstrings")]
        ),
        .testTarget(
            name: "PlainsayCoreTests",
            dependencies: ["PlainsayCore"]
        ),
        .testTarget(
            name: "PlainsayAppTests",
            dependencies: ["PlainsayApp"]
        ),
        .executableTarget(
            name: "BenchmarkCLI",
            dependencies: ["PlainsayCore", .product(name: "FluidAudio", package: "FluidAudio")]
        ),
        .executableTarget(
            name: "MiniTranscribeServer",
            dependencies: ["PlainsayCore"]
        ),
        .testTarget(
            name: "ToolsTests",
            dependencies: ["BenchmarkCLI", "MiniTranscribeServer", "PlainsayCore"]
        ),
    ]
)
