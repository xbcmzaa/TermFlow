# MockSSHServer

本机开发/测试用的假 SSH 服务器。它不是 TermFlow 的运行时依赖，不会被链接进 App，
仅作为独立可执行程序供集成测试与手工调试使用。

## 用途

- 让 TermFlow 走完整、真实的跨进程 SSH 链路（认证、shell、exec、SFTP、direct-tcpip 转发），
  复现和诊断 UI / 协议层问题。
- `Tests/TermFlowTests/AIExecTransportIntegrationTests.swift` 会以子进程方式启动它，
  在随机端口上验证 AI 执行通道的真实 SSH 行为。

## 运行

```bash
swift build --product MockSSHServer
.build/debug/MockSSHServer            # 默认 127.0.0.1:2222
MOCK_SSH_PORT=23555 .build/debug/MockSSHServer   # 指定端口（测试使用随机端口）
```

## 认证与通道

| 项目 | 行为 |
|---|---|
| 监听地址 | 仅 `127.0.0.1`（可用 `MOCK_SSH_PORT` 改端口） |
| 密码认证 | 固定 `test` / `test` |
| 公钥认证 | 接受任意公钥（便于验证密钥登录路径，不做身份校验） |
| shell | 代理到本机 `/bin/zsh -i` |
| exec | 以本机用户执行任意命令（`/bin/zsh -c`） |
| direct-tcpip | 允许任意目标转发（隧道调试） |
| 主机密钥 | 每次启动随机生成，不落盘、不提交 |

## 安全边界

- **仅限本机开发**。不要把它暴露到局域网、公网，或运行在共享/多用户机器上。
- 它等同于一个弱口令、可执行任意命令的 SSH 入口；一旦端口可被他人访问，
  对方即可用当前用户权限执行命令或借道转发。
- 不包含任何真实凭据、私钥或主机地址；`test/test` 是公开的测试口令，不代表生产配置。
- 测试结束后应确保进程退出（集成测试使用随机端口并主动 `terminate()`）。
