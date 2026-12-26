// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PhysioCore",
    platforms: [.iOS(.v17), .watchOS(.v10), .macOS(.v14)],
    products: [
        .library(name: "PhysioCore", targets: ["PhysioCore"])
    ],
    targets: [
        .target(name: "PhysioCore"),
        .testTarget(name: "PhysioCoreTests", dependencies: ["PhysioCore"])
    ]
)
