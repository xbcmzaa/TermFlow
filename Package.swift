// swift-tools-version:6.2
import PackageDescription
import Foundation

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

// IronRDP 协议核心（Rust，MIT OR Apache-2.0）。产物由
// `Scripts/build-ironrdp.sh` 生成。INTEGRATION-03 起为硬依赖：产物缺失时
// manifest 直接失败，不做静默回退（下方 fatalError）。
let ironRdpBuildDir = packageRoot.appendingPathComponent("Rust/termflow-rdp/build")
let ironRdpDylib = ironRdpBuildDir.appendingPathComponent("libtermflow_rdp.dylib")
let hasIronRdp = FileManager.default.fileExists(atPath: ironRdpDylib.path)

var ironProducts: [Product] = []
var ironTargets: [Target] = []
var ironTestTargets: [Target] = []

// TF-RDP-IRONRDP-INTEGRATION-03：IronRDP 是正式会话引擎，缺失产物必须
// 构建期明确失败。先运行 Scripts/build-ironrdp.sh release。
if !hasIronRdp {
    fatalError("""
        IronRDP artifacts missing at \(ironRdpDylib.path).
        Run `Scripts/build-ironrdp.sh release` before building TermFlow.
        """)
}

ironProducts = [
    .library(name: "TermFlowIronRDPAdapter", type: .dynamic, targets: ["TermFlowIronRDPAdapter"])
]
ironTargets = [
        // C ABI 载体：公开 Rust 侧头文件，链接 Rust 产物（@rpath 由安装名决定）。
        .target(
            name: "TermFlowIronRDP",
            path: "Rust/termflow-rdp",
            exclude: ["src", "Cargo.toml", "Cargo.lock", "target", "build"],
            sources: ["swiftpm/TermFlowIronRDPShim.c"],
            publicHeadersPath: "include",
            linkerSettings: [
                .unsafeFlags([
                    "-L\(ironRdpBuildDir.path)",
                    "-ltermflow_rdp",
                    "-Xlinker", "-rpath", "-Xlinker", ironRdpBuildDir.path,
                ]),
            ]
        ),
        // Swift 适配层：RDPIronEngine（会话/帧通道）+ RDPIronMetalPresenter。
        .target(
            name: "TermFlowIronRDPAdapter",
            dependencies: ["TermFlowIronRDP"],
            path: "Sources/TermFlowIronRDPAdapter"
        ),
    ]
    ironTestTargets = [
        .testTarget(
            name: "TermFlowIronRDPTests",
            dependencies: ["TermFlowIronRDP", "TermFlowIronRDPAdapter"],
            path: "Tests/TermFlowIronRDPTests"
        ),
    ]
    // Phase 1 真机探针：无 Metal/UI，连接 Windows 并保存首帧，供用户复现验收。
    ironProducts.append(
        .executable(name: "TermFlowIronRDPProbe", targets: ["TermFlowIronRDPProbe"])
    )
    ironTargets.append(
        .executableTarget(
            name: "TermFlowIronRDPProbe",
            dependencies: ["TermFlowIronRDPAdapter"],
            path: "Sources/TermFlowIronRDPProbe"
        )
    )

let package = Package(
    name: "TermFlow",
    platforms: [
        .macOS(.v15)
    ],
    products: ironProducts + [
        .executable(name: "TermFlow", targets: ["TermFlow"]),
        // TF-LIQUID-GLASS-02：Liquid Glass 光学实验台（开发期视觉验收，不随正式 App 发布）
        .executable(name: "TermFlowOpticalGlassLab", targets: ["TermFlowOpticalGlassLab"])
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
        // TF-AUTO-UPDATE-01：Sparkle 2 应用内更新（EdDSA 签名 / Appcast / 安装重启）。
        // 仅使用官方稳定版；更新包签名与 Apple Developer ID 代码签名相互独立。
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1"),
    ],
    targets: ironTargets + [
        // vendored OpenBSD bcrypt_pbkdf（OpenSSH 加密私钥 KDF；符号加 xt_ 前缀避免与 Citadel 内置副本冲突）
        .target(
            name: "TermFlowCBcrypt",
            path: "Sources/TermFlowCBcrypt"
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
                "TermFlowIronRDPAdapter",
                // TF-LIQUID-GLASS-02：独立 Liquid Glass 光学组件（与业务 UI 解耦）
                "TermFlowOpticalGlass",
                // TF-AUTO-UPDATE-01：应用内更新框架
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/TermFlow",
            resources: [
                // 命令补全知识库（任务书 §七 Resources/CommandSpecs）
                .process("Resources/CommandSpecs"),
                // 网络设备补全知识库（v0.32.0：四厂商独立维护，不与 Shell 命令库合并）
                .process("Resources/NetworkCommandSpecs"),
                // AI 服务商官方 Logo（SVG 矢量，随包内置、离线可用、Retina 清晰）
                .process("Resources/ProviderLogos")
            ]
        ),
        // TF-LIQUID-GLASS-02：Liquid Glass 光学实验组件（独立模块，可被 App 与实验台共用）
        .target(
            name: "TermFlowOpticalGlass",
            path: "Sources/TermFlowOpticalGlass",
            resources: [
                // 折射（distortionEffect）与边缘光照（layerEffect）着色器 → default.metallib
                .process("Resources/OpticalGlass.metal")
            ]
        ),
        // TF-LIQUID-GLASS-02：独立的视觉验收实验台（仅开发期使用，不进入正式界面）
        .executableTarget(
            name: "TermFlowOpticalGlassLab",
            dependencies: ["TermFlowOpticalGlass"],
            path: "Sources/TermFlowOpticalGlassLab"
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
            path: "Sources/MockSSHServer",
            exclude: ["README.md"]
        ),
        .testTarget(
            name: "TermFlowTests",
            dependencies: [
                "TermFlow",
                "SwiftTerm",
                // TF-LIQUID-GLASS-02：光学组件的形变/参数测试
                "TermFlowOpticalGlass",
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
    ] + ironTestTargets
)
