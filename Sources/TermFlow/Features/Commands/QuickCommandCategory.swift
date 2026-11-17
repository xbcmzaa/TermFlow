import Foundation

// MARK: - 快捷命令面板分类（v0.36.0）
//
// 这是面板的展示层分类，不修改 Snippet.category / PresetCommand.category 的既有数据，
// 也不改变补全知识库的 CommandCategory。两者通过 map(category:tags:isCustom:) 单向映射。
// 分类集中在此定义，UI 代码不散落分类字符串。

enum QuickCommandCategory: String, CaseIterable, Identifiable, Sendable {
    case all
    case recent
    case favorites
    case systemInfo
    case cpuMemory
    case diskFiles
    case network
    case processes
    case services
    case users
    case packages
    case logs
    case docker
    case custom

    var id: String { rawValue }

    /// 面板中显示的分类名
    var label: String {
        switch self {
        case .all: return "全部"
        case .recent: return "最近使用"
        case .favorites: return "收藏"
        case .systemInfo: return "系统信息"
        case .cpuMemory: return "CPU 与内存"
        case .diskFiles: return "磁盘与文件"
        case .network: return "网络诊断"
        case .processes: return "进程管理"
        case .services: return "服务管理"
        case .users: return "用户与权限"
        case .packages: return "软件包管理"
        case .logs: return "日志排查"
        case .docker: return "Docker"
        case .custom: return "自定义"
        }
    }

    /// 分类图标（SF Symbols）
    var icon: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .recent: return "clock.arrow.circlepath"
        case .favorites: return "star.fill"
        case .systemInfo: return "info.circle"
        case .cpuMemory: return "cpu"
        case .diskFiles: return "folder"
        case .network: return "network"
        case .processes: return "gearshape.2"
        case .services: return "server.rack"
        case .users: return "person.2"
        case .packages: return "shippingbox"
        case .logs: return "doc.text.magnifyingglass"
        case .docker: return "cube"
        case .custom: return "pencil.line"
        }
    }

    /// 分类栏展示顺序：常用入口在前
    static let paletteOrder: [QuickCommandCategory] = [
        .all, .recent, .favorites,
        .systemInfo, .cpuMemory, .diskFiles, .network,
        .processes, .services, .users, .packages, .logs, .docker, .custom
    ]

    /// 从既有数据的 category 字符串与 tags 单向映射到面板分类。
    /// 保守策略：无法明确映射时返回 nil（自定义命令由调用方兜底为 .custom）。
    static func map(category: String, tags: [String]) -> QuickCommandCategory? {
        let tagSet = Set(tags.map { $0.lowercased() })

        if tagSet.contains("docker") || tagSet.contains("容器") || tagSet.contains("container") {
            return .docker
        }
        if tagSet.contains("cpu") || tagSet.contains("内存") || tagSet.contains("memory") {
            return .cpuMemory
        }
        if tagSet.contains("日志") || tagSet.contains("log") {
            return .logs
        }
        if tagSet.contains("用户") || tagSet.contains("权限") || tagSet.contains("user") {
            return .users
        }
        if tagSet.contains("包管理") || tagSet.contains("package") || tagSet.contains("apt") {
            return .packages
        }

        switch category {
        case "基础信息", "系统信息", "设备信息", "系统状态", "system", "basic":
            return .systemInfo
        case "进程与资源", "process":
            return .processes
        case "网络诊断", "接口与网络", "network":
            return .network
        case "服务与日志", "service":
            return .services
        case "文件与磁盘", "disk":
            return .diskFiles
        case "devops", "开发和容器":
            return .docker
        default:
            return nil
        }
    }
}
