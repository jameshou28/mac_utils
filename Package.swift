// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MenubarAI",
    platforms: [.macOS(.v13)],
    targets: [.executableTarget(name: "MenubarAI", path: "Sources")]
)
