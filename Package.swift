// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Velvet",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "Velvet",
            path: "Sources/Velvet",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "VelvetTests",
            dependencies: ["Velvet"],
            path: "Tests/VelvetTests"
        )
    ]
)
