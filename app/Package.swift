// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VelaStudio",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "VelaStudio", targets: ["VelaStudio"]),
        .executable(name: "vela-probe", targets: ["VelaProbe"]),
        .library(name: "VelaCore", targets: ["VelaCore"]),
    ],
    targets: [
        .target(
            name: "CLittleFS",
            path: "Sources/CLittleFS",
            publicHeadersPath: "include",
            cSettings: [
                .define("LFS_NAME_MAX", to: "96"),
                .headerSearchPath("include"),
            ]
        ),
        .target(name: "VelaCore", dependencies: ["CLittleFS"]),
        .executableTarget(
            name: "VelaStudio",
            dependencies: ["VelaCore"]
        ),
        .executableTarget(name: "VelaProbe", dependencies: ["VelaCore"]),
        .testTarget(name: "VelaCoreTests", dependencies: ["VelaCore"]),
    ]
)
