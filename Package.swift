// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CampusLink",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "CampusLink", targets: ["CampusLink"]),
        .executable(name: "CampusWorker", targets: ["CampusWorker"]),
        .executable(name: "CampusFlowProvider", targets: ["CampusFlowProvider"])
    ],
    targets: [
        .target(name: "CampusNetwork"),
        .executableTarget(name: "CampusLink", dependencies: ["CampusNetwork"]),
        .executableTarget(name: "CampusWorker", dependencies: ["CampusNetwork"]),
        .executableTarget(name: "CampusFlowProvider", dependencies: ["CampusNetwork"]),
        .testTarget(name: "CampusNetworkTests", dependencies: ["CampusNetwork"])
    ]
)
