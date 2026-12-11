# 更新日志

版本号与构建号可在 DMG 文件名及应用「关于」面板中查看。
本项目为**源码可见**发布，许可证为自定义的 TermFlow Source Available License (TSAL)，
**不是** OSI 定义的开源软件；商业使用需另行授权，详见 `LICENSE` 与 `COMMERCIAL-LICENSING.md`。

## 0.40.1（build 284）— 2026-12-11

### 新增

- AI 助手支持将 RDP 会话作为视觉目标：发送提问时自动附带该会话当前画面，用于界面、报错与状态分析；该模式下不执行远端命令。
- RDP 工具栏提供统一的截图与 AI 读屏入口，方便把远程画面送入右侧 AI 面板。

### 改进

- RDP 协议核心迁移至 Rust IronRDP，动态库随应用分发，不再依赖 FreeRDP 运行时。
- RDP 工具栏图标统一为单层 SF Symbols 风格（剪贴板、截图、AI 读屏），视觉语言保持一致。
- 构建文档更新：明确 Xcode（含 Metal 编译器）与 Rust 工具链要求，补充 IronRDP 产物构建步骤。

### 已知限制

- RDP 暂不支持 Remote→Local 传输进度/取消、多显示器、Gateway、音频重定向与自动重连。
- 本构建使用 ad-hoc 签名；首次打开需在 Finder 中右键选择「打开」，或按 README 说明移除隔离属性。
- 部分能力已实现但尚未完成真实设备端到端验收，请勿将「代码存在」等同于「已验收」。

### 说明

- 许可证：TermFlow Source Available License (TSAL)，源码可见、非 OSI 开源；商业使用需另行授权。
- 第三方组件与许可证清单见 `THIRD_PARTY_NOTICES.md`。
