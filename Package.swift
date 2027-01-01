// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LumenBoxKit",
    platforms: [
        .iOS("17.4"),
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
                "LumenBoxDesktop",
                "LumenBoxHealth",
            ]
        ),
    ],
    targets: [
        .target(name: "LaunchSignal"),
        .target(name: "LumenBoxHealth", dependencies: ["LaunchSignal"]),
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
            dependencies: ["LumenBoxContract", "LumenBoxRelay", "LumenBoxStorage", "LumenBoxHealth"]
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
            dependencies: [
                "LumenBoxHealth",
                "LumenBoxContract", "LumenBoxRelay", "LumenBoxStorage", "LumenBoxTransport", "LumenBoxSecurity", "LumenBoxPush"
            ]
        ),
        .target(
            name: "LumenBoxDesktop",
            dependencies: ["LumenBoxContract", "LumenBoxRelay", "LumenBoxTransport"]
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
                "LumenBoxDesktop",
                "LumenBoxHealth",
            ],
            resources: [
                .copy("Fixtures/cacophony-vectors.json"),
                .copy("Fixtures/relay-test-vectors.json"),
                .copy("Fixtures/pairing-offer-vectors.json"),
                .copy("Fixtures/pairing-code-vectors.json"),
                .copy("Fixtures/mobile-replay.json"),
            ]
        ),
    ]
)
