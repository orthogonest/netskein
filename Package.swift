// swift-tools-version: 6.2.3
import PackageDescription

let package = Package(
    name: "netskein",
    platforms: [
        .macOS(.v12), .iOS(.v15), .tvOS(.v15), .watchOS(.v8), .visionOS(.v1), .macCatalyst(.v15),
    ],
    products: [
        .library(name: "NetSkein", targets: ["NetSkein"]),
        .library(name: "NetSkeinTesting", targets: ["NetSkeinTesting"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swift-server/async-http-client.git", "1.34.0"..<"1.36.2"),
        .package(url: "https://github.com/apple/swift-log", from: "1.6.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        .package(url: "https://github.com/apple/swift-nio-extras.git", from: "1.26.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.30.0"),
        .package(url: "https://github.com/apple/swift-distributed-tracing.git", from: "1.3.0"),
    ],
    targets: [
        .target(
            name: "NetSkein",
            dependencies: [
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOFoundationCompat", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOHTTPCompression", package: "swift-nio-extras"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "Tracing", package: "swift-distributed-tracing"),
            ],
            path: "Sources/NetSkein",
        ),
        .target(
            name: "NetSkeinTesting",
            dependencies: [
                "NetSkein",
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "Tracing", package: "swift-distributed-tracing"),
            ],
            path: "Sources/NetSkeinTesting",
        ),
        .testTarget(
            name: "NetSkeinTests",
            dependencies: [
                "NetSkein",
                "NetSkeinTesting",
                .product(name: "NIOHTTPCompression", package: "swift-nio-extras"),
                .product(name: "InMemoryTracing", package: "swift-distributed-tracing"),
            ],
            path: "Tests/NetSkeinTests",
        ),
        .testTarget(
            name: "NetSkeinTestingTests",
            dependencies: [
                "NetSkein",
                "NetSkeinTesting",
                .product(name: "InMemoryTracing", package: "swift-distributed-tracing"),
            ],
            path: "Tests/NetSkeinTestingTests",
        ),
    ]
)

// Every file must import the modules whose extensions it uses, so code that compiles on one
// platform cannot depend on extensions that only leak in there through another dependency
for target in package.targets {
    target.swiftSettings =
        (target.swiftSettings ?? []) + [
            .enableUpcomingFeature("MemberImportVisibility")
        ]
}
