// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "TokenEfficiencyCore",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "TokenEfficiencyCore", targets: ["TokenEfficiencyCore"]),
        .executable(name: "tecli", targets: ["tecli"]),
    ],
    targets: [
        .target(name: "TokenEfficiencyCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "tecli", dependencies: ["TokenEfficiencyCore"]),
        .testTarget(name: "TokenEfficiencyCoreTests", dependencies: ["TokenEfficiencyCore"]),
    ]
)
