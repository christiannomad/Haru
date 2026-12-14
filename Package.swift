// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Haru",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "MusicGlass",
            path: "Sources/Haru",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
