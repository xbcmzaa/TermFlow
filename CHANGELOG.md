# 更新日志

版本号与构建号可在 DMG 文件名及应用「关于」面板中查看。
每个安装包的构建号都会递增（`build/.build-number`），**构建号即该包的唯一标记**；
更新日志按构建号逐条记录，便于把用户手里任意一个包对应到具体改动。
本项目为**源码可见**发布，许可证为自定义的 TermFlow Source Available License (TSAL)，
**不是** OSI 定义的开源软件；商业使用需另行授权，详见 `LICENSE` 与 `COMMERCIAL-LICENSING.md`。

## 0.41.1（build 305）— 2026-12-13

### 修复

- 安装包内新增 `INSTALL.txt`：说明首次打开与覆盖安装被 Gatekeeper 拦截的原因，给出右键「打开」与 `xattr -dr com.apple.quarantine /Applications/TermFlow.app` 两种处理方式，并附 DMG 的 SHA-256 校验命令。
- 无功能变更；本次为分发内容重打包，arm64 与 x86_64 安装包同步更新。

### 发布

- 版本号 0.41.1，构建号 305。
- 安装包：`TermFlow-0.41.1-macOS-arm64.dmg`、`TermFlow-0.41.1-macOS-x86_64.dmg`。

## 0.41.0（build 293）— 2026-12-12

### 新增

- 命令补全支持参数与选项：输入 `docker ps -`、`netstat -`、`tar -x` 等时按命令知识库列出可用短选项/长选项并附中文说明；短选项可组合（`-n` + `-t` → `-nt`），已用选项不再重复推荐。
- 补全支持子命令与选项值：`systemctl restart`、`docker`、`git` 等按子命令给候选，`--name=value` 与独立值参数按值类型（端口/数字/布尔/枚举）插入。
- 补全支持动态参数值：服务名、容器、镜像、Git 分支等候选来自远端只读查询（`systemctl list-units`、`docker ps`、`git branch` 等），断线自动清空缓存，不执行任何写操作。
- 命令位置没有知识库候选时，改由 Shell 原生补全（bash `compgen` / zsh `commands`）异步回填，可失败静默回退，不阻塞输入。
- 新增独立光学组件 `TermFlowOpticalGlass`：Liquid Glass 的几何、形变、参数与 Metal 着色器集中在该模块，供 App 与独立实验台共用。

### 改进

- 液态玻璃透镜新增速度驱动形变：拖动时沿运动方向拉伸、停下后回弹收敛；「减弱动态效果」开启时完全不形变。
- 明暗模式改用两套独立光学参数（染色强度、边缘厚度、反射强度分别调校），浅色不再是暗色的取反；「降低透明度」「提高对比度」仍退回实心材质。
- 透镜折射与边缘光照改用 stitchable Metal 片段（distortionEffect 位移 + layerEffect 边缘），随资源包分发；缺失 metallib 时自动退化为无折射，界面不会消失。
- 命令行解析按 Shell 语法上下文（管道/重定向/命令分隔/引号）判断当前位置；`sudo`、`env`、`command`、`nohup`、`timeout` 等包装命令先剥离再识别真实命令，`git -C /tmp status` 这类全局选项不会吞掉子命令。

### 发布

- 同时提供 Apple Silicon（arm64）与 Intel（x86_64）两个安装包，DMG 文件名区分架构。
- 版本号升至 0.41.0，构建号 293。

### 已知限制

- 本构建使用 ad-hoc 签名；首次打开需在 Finder 中右键选择「打开」，或按 README 说明移除隔离属性。
- 动态参数值依赖远端命令输出：服务器未安装对应命令时回退为普通候选。

## 0.40.1（build 285）— 2026-12-11

### 改进

- 暗色模式下分段选择器的选中块改用系统玻璃：保留通透、边缘高光与轻微投影，不再是一块纯灰实心；浅色模式维持原样，「降低透明度」「提高对比度」开启时仍退回实心填充。
- 构建环境：修复 Xcode 27 中 `metal` 启动器找不到已挂载 Metal 工具链的问题，改用持久化覆盖目录转发调用。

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
