// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NanoDLA",
    platforms: [.macOS(.v14)],
    // The library is a product so that the Xcode project (project.yml) can link it into the app.
    products: [
        .library(name: "NanoDLAKit", targets: ["NanoDLAKit"]),
    ],
    targets: [
        .target(name: "NanoDLAKit"),
        .executableTarget(name: "NanoDLA", dependencies: ["NanoDLAKit"]),
        .testTarget(name: "NanoDLAKitTests", dependencies: ["NanoDLAKit"]),
    ]
)
