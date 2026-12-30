// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "AirSign",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "AirSignCore", targets: ["AirSignCore"]),
        .executable(name: "airsign", targets: ["AirSignCLI"]),
        .executable(name: "AirSignUI", targets: ["AirSignUI"]),
        .executable(name: "AirSignAgent", targets: ["AirSignAgent"])
    ],
    targets: [
        .target(name: "AirSignCore", path: "AirSignCore", resources: [.copy("Signing/Probe")]),
        .executableTarget(name: "AirSignCLI", dependencies: ["AirSignCore"], path: "AirSignCLI"),
        .executableTarget(name: "AirSignUI", dependencies: ["AirSignCore"], path: "AirSignUI",
                          exclude: ["Assets"]),
        .executableTarget(name: "AirSignAgent", dependencies: ["AirSignCore"], path: "AirSignAgent",
                          exclude: ["Packaging"]),
        .testTarget(name: "AirSignTests", dependencies: ["AirSignCore", "AirSignUI"], path: "Tests")
    ]
)
