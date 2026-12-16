// swift-tools-version: 6.0
import PackageDescription

// Keep this outside the engine package. A client must see only its public API.
let package = Package(
    name: "EngineClient",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../../Packages/BitMatchEngine")],
    targets: [
        .executableTarget(
            name: "EngineClient",
            dependencies: [.product(name: "BitMatchEngine", package: "BitMatchEngine")]
        )
    ]
)
