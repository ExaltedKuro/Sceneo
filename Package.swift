// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "SceneoCore", platforms: [.iOS(.v17), .macOS(.v13)],
    targets: [
        .target(name: "SceneoSignal", path: "Signal"),
        .target(name: "SceneoCore", dependencies: ["SceneoSignal"], path: "Core"),
        .testTarget(name: "SceneoTests", dependencies: ["SceneoCore"], path: "Tests")
    ])
