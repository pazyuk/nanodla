// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NanoDLA",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "NanoDLAKit"),
        .executableTarget(name: "NanoDLA", dependencies: ["NanoDLAKit"]),
        .testTarget(name: "NanoDLAKitTests", dependencies: ["NanoDLAKit"]),
    ]
)
