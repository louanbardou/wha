// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BraceletCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "BraceletCore", targets: ["BraceletCore"])],
    targets: [
        .target(name: "BraceletCore"),
        .testTarget(name: "BraceletCoreTests", dependencies: ["BraceletCore"], resources: [.copy("Fixtures")]),
    ]
)
