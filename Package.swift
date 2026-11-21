// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MacUtils",
    platforms: [.macOS("26.0")],  // desktop widgets use Liquid Glass
    dependencies: [.package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.2")],
    targets: [.executableTarget(name: "MacUtils", dependencies: [.product(name: "SwiftTerm", package: "SwiftTerm")], path: "Sources"),
              .executableTarget(name: "DockWeather", path: "DockTiles")]
)
