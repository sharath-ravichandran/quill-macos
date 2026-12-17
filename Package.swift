// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Quill",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Quill",
            path: "Sources/Quill",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "QuillTests",
            dependencies: ["Quill"],
            path: "Tests/QuillTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
