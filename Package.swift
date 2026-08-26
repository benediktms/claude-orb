// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "claude-orb",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "orb", targets: ["ClaudeOrb"])],
    targets: [
        .executableTarget(
            name: "ClaudeOrb",
            resources: [.process("Shaders")]
        )
    ]
)
