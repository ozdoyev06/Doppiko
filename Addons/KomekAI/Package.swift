// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "KomekAIHeadControl",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "KomekHead", targets: ["KomekHead"])],
    targets: [
        .executableTarget(name: "KomekHead", path: "Sources/KomekHead"),
        .testTarget(name: "HeadMathTests", dependencies: ["KomekHead"], path: "Tests")
    ]
)
