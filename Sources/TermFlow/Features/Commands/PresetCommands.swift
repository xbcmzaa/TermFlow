import Foundation

// MARK: - 系统预置命令库（v0.31.0）
//
// 首批五套环境独立维护：Linux（POSIX）31 条、Cisco IOS 15 条、Huawei VRP 14 条、
// H3C Comware 14 条、Ruijie RGOS 9 条。全部只读，无删除/格式化/清空配置/重启类命令。
//
// 来源依据：任务书 §5 逐条清单（Linux 参照 coreutils/util-linux/systemd 手册语义；
// 网络设备命令参照各厂商官方文档常用查询命令）。verified = false 的命令未做实机验证，
// UI 标注「待验证」，不得宣称已通过——真机验收后逐条更新。
//
// 后续厂商（Juniper Junos / MikroTik RouterOS / ZTE / Fortinet / Palo Alto / TP-Link）
// 通过新增独立知识包（extension）扩展，核心 UI 只遍历 PresetCommandLibrary.all，
// 不硬编码厂商清单，加数据即出现在管理页与快捷栏，不改核心代码。

// MARK: - 库入口

enum PresetCommandLibrary {

    static var all: [PresetCommand] {
        linuxCommands + ciscoCommands + huaweiCommands + h3cCommands + ruijieCommands
    }

    /// 预置分类（管理页分类浏览；与 Snippet 的用户分类体系相互独立）
    static let categories = ["基础信息", "进程与资源", "网络诊断", "服务与日志",
                             "文件与磁盘", "设备信息", "系统状态", "接口与网络"]

    static func byID(_ id: String) -> PresetCommand? {
        all.first { $0.id == id }
    }

    /// 按上下文过滤的可见预置命令（快捷栏入口）。
    /// enabled 由 CommandPresetStateStore 提供（无记录默认启用）。
    static func visible(in context: CommandCenterContext,
                        isEnabled: (String) -> Bool = { _ in true }) -> [PresetCommand] {
        all.filter { isEnabled($0.id) && $0.matches(context) }
    }

    /// 全局检索（管理页搜索框）
    static func search(_ keyword: String, in commands: [PresetCommand]) -> [PresetCommand] {
        let query = keyword.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return commands }
        return commands.filter {
            $0.name.localizedStandardContains(query)
                || $0.commandTemplate.localizedStandardContains(query)
                || $0.description.localizedStandardContains(query)
                || $0.tags.contains { $0.localizedStandardContains(query) }
        }
    }
}

// MARK: - Linux（POSIX）31 条
//
// 全部只读；systemctl/journalctl 标 systemd 依赖（BusyBox 环境自动过滤）；
// top 标交互式；带占位符的命令发送前经参数面板校验。

extension PresetCommandLibrary {

    static var linuxCommands: [PresetCommand] {
        let envs: Set<TargetEnvironment> = [.linuxPosix]
        let vendors: Set<DeviceVendor> = [.linux]
        let protos: Set<SessionProtocol> = [.ssh, .telnet]

        return [
            // 基础信息（7）
            PresetCommand(id: "linux.posix.uname-a", name: "内核与系统架构",
                          commandTemplate: "uname -a",
                          description: "内核版本、主机名、架构、编译信息",
                          category: "基础信息", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["内核", "系统"]),
            PresetCommand(id: "linux.posix.os-release", name: "发行版信息",
                          commandTemplate: "cat /etc/os-release",
                          description: "发行版名称与版本（PRETTY_NAME 等）",
                          category: "基础信息", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["发行版"]),
            PresetCommand(id: "linux.posix.hostname", name: "主机名",
                          commandTemplate: "hostname",
                          description: "当前主机名",
                          category: "基础信息", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["主机名"]),
            PresetCommand(id: "linux.posix.uptime", name: "运行时长与平均负载",
                          commandTemplate: "uptime",
                          description: "开机时长、登录用户数、1/5/15 分钟平均负载",
                          category: "基础信息", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["负载"]),
            PresetCommand(id: "linux.posix.whoami", name: "当前用户",
                          commandTemplate: "whoami",
                          description: "当前登录用户名",
                          category: "基础信息", protocols: protos, environments: envs,
                          vendors: vendors),
            PresetCommand(id: "linux.posix.who", name: "在线用户",
                          commandTemplate: "who",
                          description: "当前登录的用户、终端与来源 IP",
                          category: "基础信息", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["登录"]),
            PresetCommand(id: "linux.posix.date", name: "系统时间",
                          commandTemplate: "date",
                          description: "当前系统时间与时区",
                          category: "基础信息", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["时间"]),

            // 进程与资源（9）
            PresetCommand(id: "linux.posix.ps-aux", name: "全部进程",
                          commandTemplate: "ps aux",
                          description: "所有用户进程的 CPU、内存与启动命令",
                          category: "进程与资源", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["进程"]),
            PresetCommand(id: "linux.posix.top", name: "资源占用排行（交互）",
                          commandTemplate: "top",
                          description: "交互式查看 CPU/内存占用；进入后按 q 退出",
                          category: "进程与资源", protocols: protos, environments: envs,
                          vendors: vendors, isInteractive: true, tags: ["进程", "交互"]),
            PresetCommand(id: "linux.posix.free-h", name: "内存使用",
                          commandTemplate: "free -h",
                          description: "物理内存与交换分区使用量（人类可读单位）",
                          category: "进程与资源", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["内存"]),
            PresetCommand(id: "linux.posix.df-h", name: "磁盘容量",
                          commandTemplate: "df -h",
                          description: "各挂载点磁盘容量与使用率",
                          category: "进程与资源", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["磁盘"]),
            PresetCommand(id: "linux.posix.du-sh", name: "当前目录大小",
                          commandTemplate: "du -sh",
                          description: "统计当前目录总大小",
                          category: "进程与资源", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["磁盘", "目录"]),
            PresetCommand(id: "linux.posix.lscpu", name: "CPU 规格",
                          commandTemplate: "lscpu",
                          description: "CPU 型号、核数、主频与架构",
                          category: "进程与资源", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["CPU"]),
            PresetCommand(id: "linux.posix.lsblk", name: "块设备列表",
                          commandTemplate: "lsblk",
                          description: "磁盘与分区树、挂载点",
                          category: "进程与资源", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["磁盘"]),
            PresetCommand(id: "linux.posix.meminfo", name: "内存详情",
                          commandTemplate: "cat /proc/meminfo",
                          description: "内核视角的详细内存统计",
                          category: "进程与资源", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["内存"]),
            PresetCommand(id: "linux.posix.loadavg", name: "平均负载",
                          commandTemplate: "cat /proc/loadavg",
                          description: "1/5/15 分钟负载与最近调度任务",
                          category: "进程与资源", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["负载"]),

            // 网络诊断（6）
            PresetCommand(id: "linux.posix.ip-addr", name: "网卡地址",
                          commandTemplate: "ip addr",
                          description: "网卡接口与 IP 地址",
                          category: "网络诊断", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["网络", "IP"]),
            PresetCommand(id: "linux.posix.ip-route", name: "路由表",
                          commandTemplate: "ip route",
                          description: "内核路由表与默认网关",
                          category: "网络诊断", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["网络", "路由"]),
            PresetCommand(id: "linux.posix.ss-tulnp", name: "监听端口",
                          commandTemplate: "ss -tulnp",
                          description: "监听中的 TCP/UDP 端口与对应进程",
                          category: "网络诊断", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["网络", "端口"]),
            PresetCommand(id: "linux.posix.ping", name: "连通性测试",
                          commandTemplate: "ping {IP}",
                          description: "对目标 IP 发起 ping 连通性测试（macOS 终端不自动停止，Ctrl+C 结束）",
                          category: "网络诊断", protocols: protos, environments: envs,
                          vendors: vendors,
                          parameters: [CommandParameter(name: "目标 IP",
                                                        placeholder: "{IP}",
                                                        type: .ip,
                                                        description: "IPv4 或 IPv6 地址")],
                          tags: ["网络"]),
            PresetCommand(id: "linux.posix.resolv-conf", name: "DNS 配置",
                          commandTemplate: "cat /etc/resolv.conf",
                          description: "当前 DNS 服务器配置",
                          category: "网络诊断", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["DNS"]),
            PresetCommand(id: "linux.posix.getent-hosts", name: "域名解析查询",
                          commandTemplate: "getent hosts {HOST}",
                          description: "按系统解析链查询主机名对应的地址",
                          category: "网络诊断", protocols: protos, environments: envs,
                          vendors: vendors,
                          parameters: [CommandParameter(name: "主机名",
                                                        placeholder: "{HOST}",
                                                        type: .host,
                                                        description: "域名或主机名")],
                          tags: ["DNS"]),

            // 服务与日志（4；systemd 依赖，BusyBox 环境自动过滤）
            PresetCommand(id: "linux.posix.systemctl-status", name: "服务状态",
                          commandTemplate: "systemctl status {SERVICE}",
                          description: "查看 systemd 服务运行状态（最近日志一并显示）",
                          category: "服务与日志", protocols: protos, environments: envs,
                          vendors: vendors,
                          parameters: [CommandParameter(name: "服务名",
                                                        placeholder: "{SERVICE}",
                                                        type: .serviceName,
                                                        description: "如 nginx、sshd")],
                          requiresSystemd: true, tags: ["服务"]),
            PresetCommand(id: "linux.posix.systemctl-list-units", name: "服务清单",
                          commandTemplate: "systemctl list-units --type=service",
                          description: "列出全部 service 单元与运行状态",
                          category: "服务与日志", protocols: protos, environments: envs,
                          vendors: vendors, requiresSystemd: true, tags: ["服务"]),
            PresetCommand(id: "linux.posix.journalctl-tail", name: "系统日志（最近 100 行）",
                          commandTemplate: "journalctl -n 100",
                          description: "系统日志最近 100 行",
                          category: "服务与日志", protocols: protos, environments: envs,
                          vendors: vendors, requiresSystemd: true, tags: ["日志"]),
            PresetCommand(id: "linux.posix.journalctl-unit", name: "指定服务日志",
                          commandTemplate: "journalctl -u {SERVICE} -n 100",
                          description: "指定 systemd 服务最近 100 行日志",
                          category: "服务与日志", protocols: protos, environments: envs,
                          vendors: vendors,
                          parameters: [CommandParameter(name: "服务名",
                                                        placeholder: "{SERVICE}",
                                                        type: .serviceName,
                                                        description: "如 nginx、sshd")],
                          requiresSystemd: true, tags: ["日志"]),

            // 文件与磁盘（5）
            PresetCommand(id: "linux.posix.ls-lah", name: "当前目录详单",
                          commandTemplate: "ls -lah",
                          description: "当前目录文件列表（含隐藏文件与大小）",
                          category: "文件与磁盘", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["文件"]),
            PresetCommand(id: "linux.posix.pwd", name: "当前路径",
                          commandTemplate: "pwd",
                          description: "显示当前工作目录",
                          category: "文件与磁盘", protocols: protos, environments: envs,
                          vendors: vendors),
            PresetCommand(id: "linux.posix.find-maxdepth2", name: "查找文件（两层深度）",
                          commandTemplate: "find {PATH} -maxdepth 2 -type f",
                          description: "在指定路径下按最多两层深度查找普通文件",
                          category: "文件与磁盘", protocols: protos, environments: envs,
                          vendors: vendors,
                          parameters: [CommandParameter(name: "起始路径",
                                                        placeholder: "{PATH}",
                                                        type: .path,
                                                        description: "以 / 或 ~ 开头，如 /var/log")],
                          tags: ["文件", "查找"]),
            PresetCommand(id: "linux.posix.mount", name: "挂载表",
                          commandTemplate: "mount",
                          description: "当前所有文件系统挂载信息",
                          category: "文件与磁盘", protocols: protos, environments: envs,
                          vendors: vendors, tags: ["磁盘"]),
            PresetCommand(id: "linux.posix.du-xhd1", name: "子目录大小排行",
                          commandTemplate: "du -xhd1 {PATH}",
                          description: "统计指定路径下各子目录大小（不跨文件系统）",
                          category: "文件与磁盘", protocols: protos, environments: envs,
                          vendors: vendors,
                          parameters: [CommandParameter(name: "目标路径",
                                                        placeholder: "{PATH}",
                                                        type: .path,
                                                        description: "以 / 或 ~ 开头，如 /var")],
                          tags: ["磁盘", "目录"]),
        ]
    }
}
