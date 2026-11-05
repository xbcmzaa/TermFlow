// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "XTerm",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "XTerm", targets: ["XTerm"])
    ],
    dependencies: [
        // 终端模拟（GPU 渲染、xterm 兼容、256 色、连字）
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.99.2"),
        // 纯 Swift SSH/SFTP 协议栈（SwiftNIO）
        .package(url: "https://github.com/orlandos-nl/Citadel.git", from: "0.12.1"),
        // 以下为测试目标直接使用的传递依赖，须在顶层显式声明（与 Citadel 版本约束一致）
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.12.3"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),
        .package(url: "https://github.com/Wellz26/swift-nio-ssh.git", "0.3.4" ..< "0.4.0"),
    ],
    targets: [
        // vendored OpenBSD bcrypt_pbkdf（OpenSSH 加密私钥 KDF；符号加 xt_ 前缀避免与 Citadel 内置副本冲突）
        .target(
            name: "XTermCBcrypt",
            path: "Sources/XTermCBcrypt"
        ),
        .executableTarget(
            name: "XTerm",
            dependencies: [
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                .product(name: "Citadel", package: "Citadel"),
                .target(name: "XTermCBcrypt"),
            ],
            path: "Sources/XTerm"
        ),
        // 开发调试用：本地真 SSH 服务器（127.0.0.1:2222，test/test，代理真实 zsh）
        .executableTarget(
            name: "MockSSHServer",
            dependencies: [
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOFoundationCompat", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Sources/MockSSHServer"
        ),
        .testTarget(
            name: "XTermTests",
            dependencies: [
                "XTerm",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOFoundationCompat", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Tests/XTermTests"
        )
    ]
)
