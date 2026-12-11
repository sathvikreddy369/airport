// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TransferReceiver",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "TransferReceiverCore", targets: ["TransferReceiverCore"]),
        .executable(name: "TransferReceiver", targets: ["TransferReceiver"]),
        .executable(name: "TransferReceiverSelfTest", targets: ["TransferReceiverSelfTest"]),
    ],
    dependencies: [
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.0.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.70.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.27.0"),
    ],
    targets: [
        .target(
            name: "TransferReceiverCore",
            dependencies: [
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdTLS", package: "hummingbird"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ]
        ),
        .executableTarget(
            name: "TransferReceiver",
            dependencies: ["TransferReceiverCore"]
        ),
        .executableTarget(
            name: "TransferReceiverSelfTest",
            dependencies: ["TransferReceiverCore"]
        ),
    ]
)
