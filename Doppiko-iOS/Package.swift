// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "DoppikoPhone",
    platforms: [.iOS(.v17)],
    products: [.executable(name: "DoppikoPhone", targets: ["DoppikoPhone"])],
    targets: [.executableTarget(name: "DoppikoPhone")]
)
