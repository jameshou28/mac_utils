// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MenubarAI",
    platforms: [.macOS("26.0")],  // desktop widgets use Liquid Glass
    targets: [.executableTarget(name: "MenubarAI", path: "Sources")]
)
