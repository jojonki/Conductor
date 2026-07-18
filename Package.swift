// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Conductor",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .executableTarget(
            name: "Conductor",
            path: "Sources/Conductor",
            resources: [
                .process("Resources")
            ]
        )
    ]
)
