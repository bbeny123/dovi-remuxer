// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "DoviRemuxer",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "dovi_remuxer", targets: ["DoviRemuxerApp"])
    ],
    targets: [
        .executableTarget(name: "dovi_remuxer_process", path: "Sources/DoviRemuxerProcess"),
        .target(name: "DoviRemuxerCore", resources: [.process("Resources")]),
        .executableTarget(name: "DoviRemuxerIntegrationDriver", dependencies: ["DoviRemuxerCore"], path: "Tests/DoviRemuxerIntegrationDriver"),
        .executableTarget(name: "DoviRemuxerApp", dependencies: ["DoviRemuxerCore"]),
        .executableTarget(name: "DoviRemuxerCoreChecks", dependencies: ["DoviRemuxerCore"], path: "Tests/DoviRemuxerCoreChecks")
    ]
)
