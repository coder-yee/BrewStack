// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DBBrewServer",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "DBBrewServer", targets: ["DBBrewServer"])],
    targets: [
        .target(name: "PortClient"),
        .executableTarget(name: "DBBrewGuard"),
        .target(name: "BrewCore", dependencies: ["PortClient", "DBBrewGuard"]),
        .executableTarget(name: "DBBrewServer", dependencies: ["BrewCore"]),
        .testTarget(name: "BrewCoreTests", dependencies: ["BrewCore"]),
        .testTarget(name: "DBBrewServerTests", dependencies: ["DBBrewServer"])
    ]
)
