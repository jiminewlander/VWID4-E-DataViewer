// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ID4Core",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "ID4Core", targets: ["ID4Core"])],
    targets: [
        .target(name: "ID4Core", resources: [.process("Resources")]),
        .testTarget(name: "ID4CoreTests", dependencies: ["ID4Core"]),
    ]
)
