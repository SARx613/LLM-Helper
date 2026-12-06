// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "LLMHelper",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "LLMHelper",
            path: "Sources/LLMHelper"
        )
    ]
)
