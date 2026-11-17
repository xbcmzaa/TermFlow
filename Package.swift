// swift-tools-version:6.2
import PackageDescription
import Foundation

// Phase 2：FreeRDP 3.33.0 进程内客户端——链接随包分发的核心 dylib（与 sdl-freerdp
// 同源同版本；unsafeFlags 仅限根包使用）。dylib 安装名为 @loader_path 形态，
// 打包脚本负责主二进制 install_name_tool -change 重写；sdl-freerdp 探针不受影响。
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let freerdpVendorLib = packageRoot.appendingPathComponent("Vendor/FreeRDP/lib")

let package = Package(
    name: "TermFlow",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "TermFlow", targets: ["TermFlow"])
    ],
    dependencies: [
        // 终端模拟：vendored SwiftTerm 1.99.2（a183c15）+ 语义高亮渲染扩展（Vendor/SwiftTerm）
        // 纯 Swift SSH/SFTP 协议栈（SwiftNIO）
        .package(url: "https://github.com/orlandos-nl/Citadel.git", from: "0.12.1"),
        // 以下为测试目标直接使用的传递依赖，须在顶层显式声明（与 Citadel 版本约束一致）
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.12.3"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),
        .package(url: "https://github.com/Wellz26/swift-nio-ssh.git", "0.3.4" ..< "0.4.0"),
        // VNC/RFB 协议实现（MIT）：连接、认证、帧缓冲解码与 macOS 视图。
        // 本地 Vendor：在保留上游全部实现的前提下，增量补充 SetDesktopSize(251)、
        // 能力推断与 ExtendedDesktopSize 结果回传（上游 main 分支无这些能力）。
        .package(path: "Vendor/royalvnc"),
    ],
    targets: [
        // vendored OpenBSD bcrypt_pbkdf（OpenSSH 加密私钥 KDF；符号加 xt_ 前缀避免与 Citadel 内置副本冲突）
        .target(
            name: "TermFlowCBcrypt",
            path: "Sources/TermFlowCBcrypt"
        ),
        // Phase 2：FreeRDP 3.33.0 进程内客户端 C shim——vendored 头（Apache-2.0，与
        // Vendor/FreeRDP dylib 同版本；含 bottle 生成的 config/buildflags/settings_keys）
        // + 精简公开接口 TermFlowFreeRDP.h
        .target(
            name: "TermFlowFreeRDP",
            path: "Sources/TermFlowFreeRDP",
            cSettings: [
                .headerSearchPath("vendor"),
            ],
            linkerSettings: [
                .unsafeFlags([
                    "\(freerdpVendorLib.path)/libfreerdp3.3.dylib",
                    "\(freerdpVendorLib.path)/libfreerdp-client3.3.dylib",
                    "\(freerdpVendorLib.path)/libwinpr3.3.dylib",
                ]),
            ]
        ),
        // vendored SwiftTerm（含语义高亮渲染钩子；见 Vendor/SwiftTerm/README）
        .executableTarget(
            name: "SwiftTermBuildInfoGenerator",
            path: "Vendor/SwiftTerm/Sources/SwiftTermBuildInfoGenerator"
        ),
        .plugin(
            name: "SwiftTermBuildInfoPlugin",
            capability: .buildTool(),
            dependencies: ["SwiftTermBuildInfoGenerator"],
            path: "Vendor/SwiftTerm/Plugins/SwiftTermBuildInfoPlugin"
        ),
        .target(
            name: "SwiftTerm",
            path: "Vendor/SwiftTerm/Sources/SwiftTerm",
            exclude: [
                "Mac/README.md",
                "Apple/Metal/Shaders.metal",
            ],
            plugins: [
                .plugin(name: "SwiftTermBuildInfoPlugin")
            ]
        ),
        .executableTarget(
            name: "TermFlow",
            dependencies: [
                .product(name: "RoyalVNCKit", package: "royalvnc"),
                "SwiftTerm",
                .product(name: "Citadel", package: "Citadel"),
                .target(name: "TermFlowCBcrypt"),
                .target(name: "TermFlowFreeRDP"),
            ],
            path: "Sources/TermFlow",
            resources: [
                // 命令补全知识库（任务书 §七 Resources/CommandSpecs）
                .process("Resources/CommandSpecs"),
                // 网络设备补全知识库（v0.32.0：四厂商独立维护，不与 Shell 命令库合并）
                .process("Resources/NetworkCommandSpecs"),
                // 服务商官方 Logo（128pt PNG，仅用于「模型管理」的服务商宫格）
                .process("Resources/ProviderLogos"),
                // Phase 9：页签栏液态玻璃透镜的折射着色器（编译为 default.metallib）
                .process("Resources/Shaders.metal")
            ]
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
            name: "TermFlowTests",
            dependencies: [
                "TermFlow",
                "SwiftTerm",
                // 协议编解码测试（SetDesktopSize / ExtendedDesktopSize）
                .product(name: "RoyalVNCKit", package: "royalvnc"),
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOFoundationCompat", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Tests/TermFlowTests"
        )
    ]
)
