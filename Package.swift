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
                "LumenBoxSecurity",
                "LumenBoxAuth",
            ]
        ),
    ],
    targets: [
        .target(
            name: "LumenBoxContract"
        ),
        .target(
            name: "LumenBoxRelay",
            dependencies: ["LumenBoxContract"]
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
        .target(
            name: "LumenBoxSecurity",
            dependencies: ["LumenBoxContract", "LumenBoxStorage", "LumenBoxTransport"]
        ),
        .target(
            name: "LumenBoxAuth",
            dependencies: ["LumenBoxContract", "LumenBoxRelay", "LumenBoxStorage", "LumenBoxTransport", "LumenBoxSecurity"]
        ),
        .testTarget(
            name: "LumenBoxKitTests",
            dependencies: [
                "LumenBoxContract",
                "LumenBoxRelay",
                "LumenBoxTransport",
                "LumenBoxStorage",
                "LumenBoxPush",
                "LumenBoxSecurity",
                "LumenBoxAuth",
            ],
            resources: [
                .copy("Fixtures/cacophony-vectors.json"),
                .copy("Fixtures/relay-test-vectors.json"),
                .copy("Fixtures/pairing-offer-vectors.json"),
            ]
        ),
    ]
)
