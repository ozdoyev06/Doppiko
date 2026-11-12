// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Doppiko",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Doppiko", targets: ["Doppiko"])],
    targets: [
        .executableTarget(name: "Doppiko", resources: [.copy("Resources")]),
        .testTarget(name: "DoppikoTests", dependencies: ["Doppiko"])
    ]
)
