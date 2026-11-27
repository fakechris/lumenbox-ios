// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LumenBoxKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "LumenBoxKit",
            targets: [
                "LumenBoxContract",
                "LumenBoxRelay",
                "LumenBoxTransport",
                "LumenBoxStorage",
                "LumenBoxPush",
            ]
        ),
    ],
    targets: [
        .target(
            name: "LumenBoxContract"
        ),
        .target(
            name: "LumenBoxRelay"
        ),
        .target(
            name: "LumenBoxStorage",
            dependencies: ["LumenBoxContract"]
        ),
        .target(
            name: "LumenBoxTransport",
            dependencies: ["LumenBoxContract", "LumenBoxRelay", "LumenBoxStorage"]
        ),
        .target(
            name: "LumenBoxPush",
            dependencies: ["LumenBoxContract", "LumenBoxTransport", "LumenBoxStorage"]
        ),
        .testTarget(
            name: "LumenBoxKitTests",
            dependencies: [
                "LumenBoxContract",
                "LumenBoxRelay",
                "LumenBoxTransport",
                "LumenBoxStorage",
                "LumenBoxPush",
            ],
            resources: [
                .copy("Fixtures/relay-test-vectors.json"),
            ]
        ),
    ]
)
