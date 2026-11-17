import Foundation

// MARK: - 网络设备厂商预置库（v0.31.0）
//
// 四家厂商各自独立维护知识条目：Huawei VRP 与 H3C Comware 部分命令文本相似，
// 但绝不合并为同一厂商配置——ID、环境、厂商映射全部独立。
// CLI 模式标注与风险等级为两个独立维度，互不推断。
// Ruijie 条目未做实机验证（verified = false，说明含「待验证」），
// 不得将 Cisco 命令直接当作 Ruijie 命令使用。

extension PresetCommandLibrary {

    // MARK: Cisco IOS / IOS XE（15 条）
    //
    // 模式划分（保守）：running-config / startup-config 需特权 EXEC；
    // 其余 show 在用户 EXEC 普遍可用，具体以设备实际权限为准（说明中注明）。

    static var ciscoCommands: [PresetCommand] {
        let envs: Set<TargetEnvironment> = [.ciscoIOS]
        let vendors: Set<DeviceVendor> = [.cisco]
        let protos: Set<SessionProtocol> = [.ssh, .telnet, .serial]

        return [
            // 设备信息（5）
            PresetCommand(id: "cisco.ios.show-version", name: "系统版本",
                          commandTemplate: "show version",
                          description: "IOS/IOS XE 版本、型号、运行时长（普通模式可用，以设备实际权限为准）",
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["版本"]),
            PresetCommand(id: "cisco.ios.show-clock", name: "设备时钟",
                          commandTemplate: "show clock",
                          description: "设备当前时间与时区状态",
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["时间"]),
            PresetCommand(id: "cisco.ios.show-inventory", name: "硬件清单",
                          commandTemplate: "show inventory",
                          description: "机框、模块、序列号清单",
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["硬件"]),
            PresetCommand(id: "cisco.ios.show-running-config", name: "运行配置",
                          commandTemplate: "show running-config",
                          description: "当前运行配置（需特权 EXEC；输出含账号、SNMP 团体字等敏感信息）",
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, outputSensitivity: .sensitive,
                          requiredCLIMode: .privilegedView, tags: ["配置", "敏感"]),
            PresetCommand(id: "cisco.ios.show-startup-config", name: "启动配置",
                          commandTemplate: "show startup-config",
                          description: "下次重启加载的保存配置（需特权 EXEC；输出含敏感信息）",
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, outputSensitivity: .sensitive,
                          requiredCLIMode: .privilegedView, tags: ["配置", "敏感"]),

            // 系统状态（3）
            PresetCommand(id: "cisco.ios.show-processes-cpu", name: "CPU 占用",
                          commandTemplate: "show processes cpu",
                          description: "各进程 CPU 占用与 5 秒/1 分钟/5 分钟平均",
                          category: "系统状态", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["CPU"]),
            PresetCommand(id: "cisco.ios.show-processes-memory", name: "内存占用",
                          commandTemplate: "show processes memory",
                          description: "各进程内存占用与池统计",
                          category: "系统状态", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["内存"]),
            PresetCommand(id: "cisco.ios.show-environment", name: "环境状态",
                          commandTemplate: "show environment",
                          description: "电源、风扇、温度等环境告警状态",
                          category: "系统状态", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["电源"]),

            // 接口与网络（7）
            PresetCommand(id: "cisco.ios.show-ip-interface-brief", name: "接口地址简表",
                          commandTemplate: "show ip interface brief",
                          description: "三层接口的地址与 up/down 状态简表",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["接口"]),
            PresetCommand(id: "cisco.ios.show-interfaces", name: "接口详情",
                          commandTemplate: "show interfaces",
                          description: "全部接口的速率、错包、流量统计",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["接口"]),
            PresetCommand(id: "cisco.ios.show-ip-route", name: "路由表",
                          commandTemplate: "show ip route",
                          description: "IP 路由表与路由来源",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["路由"]),
            PresetCommand(id: "cisco.ios.show-arp", name: "ARP 表",
                          commandTemplate: "show arp",
                          description: "ARP 地址解析表",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["ARP"]),
            PresetCommand(id: "cisco.ios.show-mac-address-table", name: "MAC 地址表",
                          commandTemplate: "show mac address-table",
                          description: "二层 MAC 地址表与所在 VLAN/端口",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["MAC"]),
            PresetCommand(id: "cisco.ios.show-cdp-neighbors", name: "CDP 邻居",
                          commandTemplate: "show cdp neighbors",
                          description: "Cisco 设备发现协议邻居清单",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["邻居"]),
            PresetCommand(id: "cisco.ios.show-lldp-neighbors", name: "LLDP 邻居",
                          commandTemplate: "show lldp neighbors",
                          description: "标准 LLDP 邻居清单（跨厂商发现）",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["邻居"]),
        ]
    }

    // MARK: Huawei VRP（14 条）
    //
    // VRP 的 display 命令在用户视图执行（权限等级不足时设备自行拒绝，
    // 不影响命令本身所属模式）；current/saved-configuration 输出标注敏感。

    static var huaweiCommands: [PresetCommand] {
        let envs: Set<TargetEnvironment> = [.huaweiVRP]
        let vendors: Set<DeviceVendor> = [.huawei]
        let protos: Set<SessionProtocol> = [.ssh, .telnet, .serial]

        return [
            // 设备信息（5）
            PresetCommand(id: "huawei.vrp.display-version", name: "系统版本",
                          commandTemplate: "display version",
                          description: "VRP 版本、型号、运行时长（用户视图）",
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["版本"]),
            PresetCommand(id: "huawei.vrp.display-clock", name: "设备时钟",
                          commandTemplate: "display clock",
                          description: "设备当前时间与时区",
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["时间"]),
            PresetCommand(id: "huawei.vrp.display-device", name: "硬件状态",
                          commandTemplate: "display device",
                          description: "单板/电源/风扇在位与状态",
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["硬件"]),
            PresetCommand(id: "huawei.vrp.display-current-configuration", name: "当前配置",
                          commandTemplate: "display current-configuration",
                          description: "当前生效配置（用户视图可执行；输出含账号、SNMP 团体字等敏感信息）",
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, outputSensitivity: .sensitive,
                          requiredCLIMode: .userView, tags: ["配置", "敏感"]),
            PresetCommand(id: "huawei.vrp.display-saved-configuration", name: "保存配置",
                          commandTemplate: "display saved-configuration",
                          description: "已保存的启动配置（输出含敏感信息）",
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, outputSensitivity: .sensitive,
                          requiredCLIMode: .userView, tags: ["配置", "敏感"]),

            // 系统状态（3）
            PresetCommand(id: "huawei.vrp.display-cpu-usage", name: "CPU 占用",
                          commandTemplate: "display cpu-usage",
                          description: "CPU 占用率统计",
                          category: "系统状态", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["CPU"]),
            PresetCommand(id: "huawei.vrp.display-memory-usage", name: "内存占用",
                          commandTemplate: "display memory-usage",
                          description: "内存占用与分区统计",
                          category: "系统状态", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["内存"]),
            PresetCommand(id: "huawei.vrp.display-health", name: "健康状态",
                          commandTemplate: "display health",
                          description: "系统整体健康度汇总",
                          category: "系统状态", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["健康"]),

            // 接口与网络（6）
            PresetCommand(id: "huawei.vrp.display-interface-brief", name: "接口简表",
                          commandTemplate: "display interface brief",
                          description: "接口链路层状态简表",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["接口"]),
            PresetCommand(id: "huawei.vrp.display-ip-interface-brief", name: "接口地址简表",
                          commandTemplate: "display ip interface brief",
                          description: "三层接口地址与协议状态简表",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["接口"]),
            PresetCommand(id: "huawei.vrp.display-ip-routing-table", name: "路由表",
                          commandTemplate: "display ip routing-table",
                          description: "IP 路由表与路由来源",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["路由"]),
            PresetCommand(id: "huawei.vrp.display-arp", name: "ARP 表",
                          commandTemplate: "display arp",
                          description: "ARP 地址解析表",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["ARP"]),
            PresetCommand(id: "huawei.vrp.display-mac-address", name: "MAC 地址表",
                          commandTemplate: "display mac-address",
                          description: "二层 MAC 地址表与 VLAN/端口",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["MAC"]),
            PresetCommand(id: "huawei.vrp.display-lldp-neighbor-brief", name: "LLDP 邻居简表",
                          commandTemplate: "display lldp neighbor brief",
                          description: "LLDP 邻居简要清单（跨厂商发现）",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["邻居"]),
        ]
    }

    // MARK: H3C Comware（14 条）
    //
    // 与 Huawei VRP 部分命令文本相似，但独立维护条目与 ID，不合并厂商配置。

    static var h3cCommands: [PresetCommand] {
        let envs: Set<TargetEnvironment> = [.h3cComware]
        let vendors: Set<DeviceVendor> = [.h3c]
        let protos: Set<SessionProtocol> = [.ssh, .telnet, .serial]

        return [
            // 设备信息（5）
            PresetCommand(id: "h3c.comware.display-version", name: "系统版本",
                          commandTemplate: "display version",
                          description: "Comware 版本、型号、运行时长（用户视图）",
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["版本"]),
            PresetCommand(id: "h3c.comware.display-clock", name: "设备时钟",
                          commandTemplate: "display clock",
                          description: "设备当前时间与时区",
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["时间"]),
            PresetCommand(id: "h3c.comware.display-device", name: "硬件状态",
                          commandTemplate: "display device",
                          description: "单板/电源/风扇在位与状态",
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["硬件"]),
            PresetCommand(id: "h3c.comware.display-current-configuration", name: "当前配置",
                          commandTemplate: "display current-configuration",
                          description: "当前生效配置（用户视图可执行；输出含敏感信息）",
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, outputSensitivity: .sensitive,
                          requiredCLIMode: .userView, tags: ["配置", "敏感"]),
            PresetCommand(id: "h3c.comware.display-saved-configuration", name: "保存配置",
                          commandTemplate: "display saved-configuration",
                          description: "已保存的启动配置（输出含敏感信息）",
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, outputSensitivity: .sensitive,
                          requiredCLIMode: .userView, tags: ["配置", "敏感"]),

            // 系统状态（3）
            PresetCommand(id: "h3c.comware.display-cpu-usage", name: "CPU 占用",
                          commandTemplate: "display cpu-usage",
                          description: "CPU 占用率统计",
                          category: "系统状态", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["CPU"]),
            PresetCommand(id: "h3c.comware.display-memory", name: "内存占用",
                          commandTemplate: "display memory",
                          description: "内存占用与使用率",
                          category: "系统状态", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["内存"]),
            PresetCommand(id: "h3c.comware.display-environment", name: "环境状态",
                          commandTemplate: "display environment",
                          description: "电源、风扇、温度等环境状态",
                          category: "系统状态", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["电源"]),

            // 接口与网络（6）
            PresetCommand(id: "h3c.comware.display-interface-brief", name: "接口简表",
                          commandTemplate: "display interface brief",
                          description: "接口链路层状态简表",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["接口"]),
            PresetCommand(id: "h3c.comware.display-ip-interface-brief", name: "接口地址简表",
                          commandTemplate: "display ip interface brief",
                          description: "三层接口地址与协议状态简表",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["接口"]),
            PresetCommand(id: "h3c.comware.display-ip-routing-table", name: "路由表",
                          commandTemplate: "display ip routing-table",
                          description: "IP 路由表与路由来源",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["路由"]),
            PresetCommand(id: "h3c.comware.display-arp", name: "ARP 表",
                          commandTemplate: "display arp",
                          description: "ARP 地址解析表",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["ARP"]),
            PresetCommand(id: "h3c.comware.display-mac-address", name: "MAC 地址表",
                          commandTemplate: "display mac-address",
                          description: "二层 MAC 地址表与 VLAN/端口",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["MAC"]),
            PresetCommand(id: "h3c.comware.display-lldp-neighbor-information", name: "LLDP 邻居",
                          commandTemplate: "display lldp neighbor-information",
                          description: "LLDP 邻居详情（跨厂商发现）",
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["邻居"]),
        ]
    }

    // MARK: Ruijie RGOS（9 条，全部待验证）
    //
    // 任务书仅收录明确列出的命令；verified = false，未实机验证，
    // 说明均注「待验证」，不将 Cisco 命令直接当作 Ruijie 命令使用。

    static var ruijieCommands: [PresetCommand] {
        let envs: Set<TargetEnvironment> = [.ruijieRGOS]
        let vendors: Set<DeviceVendor> = [.ruijie]
        let protos: Set<SessionProtocol> = [.ssh, .telnet, .serial]
        let unverified = "（待验证：需按实际产品系列与软件版本核实）"

        return [
            PresetCommand(id: "ruijie.rgos.show-version", name: "系统版本",
                          commandTemplate: "show version",
                          description: "RGOS 版本与硬件信息" + unverified,
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["版本"]),
            PresetCommand(id: "ruijie.rgos.show-clock", name: "设备时钟",
                          commandTemplate: "show clock",
                          description: "设备当前时间" + unverified,
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["时间"]),
            PresetCommand(id: "ruijie.rgos.show-running-config", name: "运行配置",
                          commandTemplate: "show running-config",
                          description: "当前运行配置（需特权模式；输出含敏感信息）" + unverified,
                          category: "设备信息", protocols: protos, environments: envs,
                          vendors: vendors, outputSensitivity: .sensitive,
                          requiredCLIMode: .privilegedView, tags: ["配置", "敏感"]),
            PresetCommand(id: "ruijie.rgos.show-interfaces-status", name: "接口状态",
                          commandTemplate: "show interfaces status",
                          description: "端口连接状态与速率" + unverified,
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["接口"]),
            PresetCommand(id: "ruijie.rgos.show-ip-interface-brief", name: "接口地址简表",
                          commandTemplate: "show ip interface brief",
                          description: "三层接口地址与状态简表" + unverified,
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["接口"]),
            PresetCommand(id: "ruijie.rgos.show-ip-route", name: "路由表",
                          commandTemplate: "show ip route",
                          description: "IP 路由表" + unverified,
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["路由"]),
            PresetCommand(id: "ruijie.rgos.show-arp", name: "ARP 表",
                          commandTemplate: "show arp",
                          description: "ARP 地址解析表" + unverified,
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["ARP"]),
            PresetCommand(id: "ruijie.rgos.show-mac-address-table", name: "MAC 地址表",
                          commandTemplate: "show mac address-table",
                          description: "二层 MAC 地址表" + unverified,
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["MAC"]),
            PresetCommand(id: "ruijie.rgos.show-lldp-neighbors", name: "LLDP 邻居",
                          commandTemplate: "show lldp neighbors",
                          description: "LLDP 邻居清单" + unverified,
                          category: "接口与网络", protocols: protos, environments: envs,
                          vendors: vendors, requiredCLIMode: .userView, tags: ["邻居"]),
        ]
    }
}
