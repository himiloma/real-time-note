// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RealTimeNote",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "0.9.0")
    ],
    targets: [
        .executableTarget(
            name: "RealTimeNote",
            dependencies: [
                .product(name: "WhisperKit", package: "WhisperKit")
            ],
            path: "Sources/RealTimeNote",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "RealTimeNoteTests",
            dependencies: ["RealTimeNote"],
            path: "Tests/RealTimeNoteTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
