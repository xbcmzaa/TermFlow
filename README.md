# TermFlow

TermFlow 是一款面向 macOS 的多协议终端与远程运维工作台，将本地终端、SSH、SFTP、
RDP、VNC 与 AI 辅助整合在同一窗口中，面向开发者、运维与网络工程师的日常服务器管理场景。

**官网：** [xbcmzaa.github.io/TermFlow-Website](https://xbcmzaa.github.io/TermFlow-Website/)

> 源码可见发布，但**不是** OSI 定义的开源软件，许可证为自定义的
> **TermFlow Source Available License (TSAL)**，商业使用需另行授权。
> 安装包与更新日志见 [Releases](https://github.com/xbcmzaa/TermFlow/releases)。

---

## 致谢与跨平台选择

TermFlow 的产品与交互思路借鉴了 [TermX](https://termx.cn/)（[GitHub](https://github.com/termx-dev/termx)）。
TermX 是一款永久免费、跨平台（Windows / macOS / Linux）的 SSH 客户端，集成 SSH 终端多分屏、
SFTP 双栏文件传输、服务器监控、命令片段管理与命令面板。在此向 TermX 及其作者致谢。

TermFlow **仅面向 macOS**。如果你需要 Windows、Linux 或其他跨平台客户端，欢迎前往
[termx.cn](https://termx.cn/) 了解并使用 TermX。

---

## 主要功能

| 模块 | 能力 | 状态说明 |
|---|---|---|
| 本地终端 | 多标签、多视图、分屏、主题、快捷命令、命令补全 | 已实现 |
| SSH | 密码/公钥认证、多会话、多视图、多 Shell 广播 | 已实现；真实生产环境验收持续进行 |
| SFTP | 双栏文件管理、上传/下载/删除/重命名、传输中心、目录缓存与预加载 | 已实现 |
| RDP | 原生 Metal 渲染、认证、键盘映射、文本剪贴板、Local→Remote 文件传输 | 已实现；真实 Windows 环境验收持续进行 |
| VNC | RFB 连接、认证、帧缓冲解码、动态分辨率、多显示器、文件传输 | 已实现；真实服务端验收持续进行 |
| AI 助手 | OpenAI / Anthropic / Gemini / Ollama / OpenAI 兼容提供方，权限模式与上下文管理 | 已实现；真实厂商 API 需自备密钥 |
| 文件预览 | Quick Look、文件编辑、Finder 拖出 | 已实现 |
| 会话监控 | 会话状态、CPU/内存/磁盘/网络/进程采集 | 已实现 |

**已知限制：** RDP 暂不支持 Remote→Local 传输进度/取消、多显示器、Gateway、音频重定向与自动重连；
部分能力已实现但尚未完成真实设备端到端验收。请勿将“代码存在”等同于“已验收”。

---

## 系统要求

- macOS **15.0** 或更高版本
- Apple Silicon 与 Intel Mac：分别提供 `arm64` 与 `x86_64` 两个安装包
- 构建：Swift **6.2** 或更高版本、SwiftPM
- Xcode（含 Metal 编译器）：页签栏着色器需要 `metal`，仅安装 Command Line Tools 无法完成构建
- Rust 工具链（rustup，MSRV 1.94）：仅在需要重新构建 RDP 协议核心时使用
- 运行时依赖：无额外外部运行时（RDP 由随包分发的 IronRDP 动态库提供）

---

## 本地构建

```bash
# 1. 解析 Swift 依赖
Scripts/bootstrap-deps.sh

# 2. 构建 Rust IronRDP 协议核心（产物缺失时 Package.swift 直接失败）
Scripts/build-ironrdp.sh release

# 3. 编译
swift build -c release

# 4. 打包为 DMG（可选，本地验证用）
Scripts/package-app.sh release
```

说明：

- 默认使用 GitHub 官方直连；若所在网络需要镜像，请显式设置
  `TERMFLOW_GIT_MIRROR`（例如 `TERMFLOW_GIT_MIRROR="https://gh-proxy.com/https://github.com/"`），
  不会默认强制使用第三方代理。
- `Rust/termflow-rdp/build/` 不纳入版本库，由 `Scripts/build-ironrdp.sh` 生成；
  `Package.swift` 将其视为硬依赖，干净检出必须先执行该脚本。
- 源码依赖版本见 `Package.resolved` 与 `Rust/termflow-rdp/Cargo.lock`；
  依赖与构建环境说明见 [BUILD-DEPENDENCIES.txt](BUILD-DEPENDENCIES.txt)。
- `docs/` 下的内部开发文档默认不入库；仅 `docs/licensing/` 面向公开仓库。

---

## 第三方依赖

主要依赖包括：

- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)（MIT，含本项目定制扩展）
- [Citadel](https://github.com/orlandos-nl/Citadel)（MIT）
- [SwiftNIO](https://github.com/apple/swift-nio)（Apache-2.0）/ [swift-nio-ssh](https://github.com/Wellz26/swift-nio-ssh)（Apache-2.0，Wellz26 fork）
- [Swift Crypto](https://github.com/apple/swift-crypto)（Apache-2.0）
- [RoyalVNCKit](https://github.com/royalapplications/royalvnc)（MIT，含本项目增量修改）
- [IronRDP](https://github.com/Devolutions/IronRDP)（MIT OR Apache-2.0，Rust 协议核心）
- 以及 OpenBSD bcrypt（ISC / BSD-4-Clause）等。

完整清单、版权声明、修改说明与许可证边界见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
第三方组件按其各自许可证授权，**不受 TSAL 约束**。

---

## 许可证

- 自有代码：**TermFlow Source Available License (TSAL) 1.1**，详见 [LICENSE](LICENSE)。
- TSAL 是自定义的 Source Available 许可证，**不是** MIT / Apache / GPL，也不是 OSI 认证的开源许可证。
- 个人使用、个人修改、个人与组织的**非商业**分享、以及组织内部用于管理自有服务器/网络设备，
  在 TSAL 条款下免费；**商业使用需另行书面授权**，详见
  [COMMERCIAL-LICENSING.md](COMMERCIAL-LICENSING.md)。
- 中文说明见 [docs/licensing/TSAL-中文说明.md](docs/licensing/TSAL-中文说明.md)。
- 当前 `LICENSE` 为 **TSAL 1.1 候选文本**，适用法律与管辖尚待法律审查确认。

---

## 贡献

欢迎通过 Issue 讨论后再提交 Pull Request。提交前请阅读 [CONTRIBUTING.md](CONTRIBUTING.md)；
提交贡献不会自动授予任何无限制的商业再授权权利，贡献需在签署单独的贡献者许可协议（CLA）后方可合并。

---

## 商业使用

商业部署、商业集成、商业分发、SaaS/托管服务、OEM/白标等需取得书面授权。
免费范围与授权流程见 [COMMERCIAL-LICENSING.md](COMMERCIAL-LICENSING.md)。

---

## 安全问题报告

如发现安全漏洞，请**不要**公开提交 Issue。请通过以下方式私下联系维护者：

- 联系方式：**https://github.com/xbcmzaa/TermFlow**（优先使用仓库的 Security 入口）

请在报告中包含复现步骤、影响范围与版本信息。我们会尽快确认并回复。

---

## 免责声明

本软件按“现状”提供，不附带任何担保。使用本软件连接远程系统时，请自行确保遵守相关法律与组织政策。
