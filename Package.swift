// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "CamDeck",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "CamDeck", targets: ["CamDeck"]),
        .executable(name: "camdeckctl", targets: ["camdeckctl"]),
    ],
    targets: [
        .target(
            name: "CUVC",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]
        ),
        .target(name: "CamDeckKit", dependencies: ["CUVC"]),
        .executableTarget(
            name: "CamDeck",
            dependencies: ["CamDeckKit"],
            linkerSettings: [.linkedFramework("Carbon"), .linkedFramework("ServiceManagement")]
        ),
        .executableTarget(name: "camdeckctl", dependencies: ["CamDeckKit"]),
    ]
)
