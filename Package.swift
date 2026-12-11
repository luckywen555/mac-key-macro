// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MacKeyMacro",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "MacKeyMacro", targets: ["MacKeyMacro"])
    ],
    targets: [
        .executableTarget(name: "MacKeyMacro")
    ]
)
