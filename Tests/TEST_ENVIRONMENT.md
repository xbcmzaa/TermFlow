# 测试环境约定（Test Environment Conventions）

本文件说明 TermFlow 测试代码如何避免依赖开发者个人网络环境。适用于 `Tests/` 下的全部测试。

## 1. 四类测试与网络规则

| 类别 | 网络行为 | 地址规则 |
|---|---|---|
| Snapshot / UI Fixture | **不发起任何网络连接** | 使用 RFC 5737 文档专用地址（`192.0.2.0/24`、`198.51.100.0/24`、`203.0.113.0/24`）或稳定的虚构主机名 |
| 单元测试（Mock/Stub） | 不发起真实连接 | 使用依赖注入的替身、内存存储或纯字符串夹具 |
| 本地集成测试 | 仅连接本机回环 | `127.0.0.1` + **动态/内核分配端口**（或明确的测试端口段 + 冲突重试） |
| 真实设备验收测试 | 连接外部设备 | **必须由环境变量显式配置**，不提供个人 IP 默认值；未配置时整组跳过 |

## 2. Snapshot / UI Fixture

- 不得调用 `start()` / `connect()` 等会建立连接的入口；仅渲染视图与模型。
- 主机名/IP 仅用于展示文本，使用 RFC 5737 文档地址或 `example.com` 等保留域名。
- 不依赖开发者本机的用户名、机器名、串口设备或私网地址。
- 快照断言应保持确定性（固定输入、固定外观设置），不因网络状态变化。

## 3. 本地集成测试

- 服务端一律绑定 `127.0.0.1`。
- 端口必须是动态的：优先让内核分配空闲端口，或在独立端口段内随机并处理 `EADDRINUSE` 重试。
- 禁止使用开发者真实设备的私网 IP 或固定外部端口。
- 测试结束必须关闭服务器并清理临时目录。

## 4. 真实设备验收测试

- 通过环境变量显式提供目标，例如 `Tests/TermFlowTests/Phase6AcceptanceTests.swift` 使用：
  - `TF_ACCEPT_HOST_A` / `TF_ACCEPT_HOST_B`（未设置 → 整组跳过）
  - `TF_ACCEPT_USER`、`TF_ACCEPT_PORT`、`TF_ACCEPT_KEY`、`TF_ACCEPT_BASE`
- 仓库中不得写入任何个人/公司设备的默认 IP、主机名、用户名或证书指纹。
- 未配置时测试必须跳过，而不是伪造成功。

## 5. 不可出现的测试数据

- 真实私网地址、真实公网地址（作为连接目标）。
- 真实主机名、机器名、用户名、主目录路径。
- 真实证书指纹或真实证书主体片段。
- 真实 SSH/RDP/VNC/SFTP 目标与凭据。

历史遗留的通用私有网段示例地址（如 `10.0.0.x`）仅作为无害占位符存在时，应逐步替换为 RFC 5737 地址；
它们不得用于建立连接。

## 6. 与生产代码的边界

上述约定只约束测试代码。**不改变**任何生产连接行为、协议参数或默认配置。

## 7. 前置构建产物与本机环境

部分套件需要额外的本地产物或硬件能力；缺失时应显式跳过，而不是记为失败。

| 套件 | 前置条件 | 缺失时行为 |
|---|---|---|
| `AIExecTransportIntegrationTests` | 先构建 `MockSSHServer`：`swift build --product MockSSHServer` | `.enabled(if:)` 整组跳过（`swift test` 不会自动构建该可执行产物） |
| `IronRDPEngineIntegrationTests` | `Rust/termflow-rdp/build/libtermflow_rdp.dylib` 存在（`Scripts/build-ironrdp.sh release`） | `.enabled(if:)` 整组跳过 |
| `TermFlowIronRDPTests`（XCTest） | IronRDP 产物 + Metal 设备 | 无 Metal 时各用例 `XCTSkip` |
| `Phase6AcceptanceTests` | `TF_ACCEPT_*` 环境变量 | `.enabled(if:)` 整组跳过 |
| `StabilityStressTests` | `TF_STABILITY_SECONDS` | 使用默认短时长，不访问外部服务 |

补充说明：

- `Package.swift` 将 IronRDP 动态库视为硬依赖，产物缺失时 manifest 直接失败；
  此时应先运行 `Scripts/build-ironrdp.sh release`，不存在"测试内跳过可绕过构建"的情况。
- `MockSSHServer` 仅监听 `127.0.0.1`，测试使用随机端口并在结束时终止进程；
  不要把它暴露到局域网/公网（详见 `Sources/MockSSHServer/README.md`）。
