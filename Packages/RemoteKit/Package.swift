// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "RemoteKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "RemoteKitCore", targets: ["RemoteKitCore"]),
        .library(name: "RemoteKitSSH", targets: ["RemoteKitSSH"]),
        .library(name: "RemoteKitSession", targets: ["RemoteKitSession"]),
        .library(name: "RemoteKitTransfer", targets: ["RemoteKitTransfer"]),
    ],
    dependencies: [
        // ADR-2：鎖定 0.12.0，升級需先詢問使用者。
        .package(url: "https://github.com/orlandos-nl/Citadel.git", exact: "0.12.0"),
        // 以下皆為 Citadel 的傳遞相依（版本範圍與 Citadel 0.12.0 宣告一致），
        // 因 Citadel 未 re-export、需直接使用其型別而明確宣告；不引入新套件。
        .package(url: "https://github.com/Joannis/swift-nio-ssh.git", "0.3.4" ..< "0.4.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.0.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.12.3"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.0.0"),
    ],
    targets: [
        // 值型別與純邏輯，不依賴任何第三方套件
        .target(name: "RemoteKitCore"),
        // HostCatalog、HostKeyVerifier、SFTPTransport、CitadelTransport
        .target(
            name: "RemoteKitSSH",
            dependencies: [
                "RemoteKitCore",
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        // SessionManager
        .target(name: "RemoteKitSession", dependencies: ["RemoteKitCore", "RemoteKitSSH"]),
        // PreviewCache、預覽與預取（Phase 3）；TransferEngine（Phase 4）
        .target(name: "RemoteKitTransfer", dependencies: ["RemoteKitCore", "RemoteKitSSH", "RemoteKitSession"]),
        // Phase 0 S1 丟棄式 CLI（保留作參考，不再維護）
        .executableTarget(
            name: "spike-cli",
            dependencies: [
                "RemoteKitCore",
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        .testTarget(name: "RemoteKitCoreTests", dependencies: ["RemoteKitCore"]),
        .testTarget(name: "RemoteKitSSHTests", dependencies: ["RemoteKitSSH"]),
        .testTarget(name: "RemoteKitSessionTests", dependencies: ["RemoteKitSession"]),
        .testTarget(name: "RemoteKitTransferTests", dependencies: ["RemoteKitTransfer", "RemoteKitSession"]),
        .testTarget(name: "IntegrationTests", dependencies: ["RemoteKitSSH", "RemoteKitSession", "RemoteKitTransfer"]),
    ]
)
