import Foundation
import os

// MARK: - 网络设备命令知识库仓库（v0.32.0 技术方案 §2.4.1）
//
// 数据源：app bundle 内置 JSON 资源（Sources/TermFlow/Resources/NetworkCommandSpecs/*.json，
// SPM `.process` 打包）。四厂商独立文件、独立维护、不合并（任务书验收红线）。
// 纯本地、零网络；加载失败不致命：返回空树 + 日志，补全自然不出现，不影响终端。
//
// 与 Shell 命令库（CommandSpecRepository）完全独立：
//   - 文件分开、模型分开、加载分开——厂商隔离从数据源头保证，
//     Huawei 引擎物理上拿不到 H3C 的条目。

enum NetworkCommandRepository {

    private static let log = Logger(subsystem: "com.termflow.mac", category: "suggestion")

    /// 四厂商独立知识库文件（与 TargetEnvironment 网络环境一一对应）
    static let vendorFileNames: [DeviceVendor: String] = [
        .cisco: "cisco-ios",
        .huawei: "huawei-vrp",
        .h3c: "h3c-comware",
        .ruijie: "ruijie-rgos",
    ]

    /// 加载指定厂商的知识树（每厂商独立解析；失败返回空树并记日志）
    static func loadCommands(for vendor: DeviceVendor,
                             bundle: Bundle = .module) -> [NetworkCommandNode] {
        guard let fileName = vendorFileNames[vendor] else { return [] }
        guard let url = bundle.url(forResource: fileName, withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            log.error("网络知识库文件缺失或不可读：\(fileName, privacy: .public)")
            return []
        }
        do {
            struct File: Codable {
                let vendor: String
                let commands: [NetworkCommandNode]
            }
            let file = try JSONDecoder().decode(File.self, from: data)
            // 条目自校验：文件内条目厂商必须与归属一致（防串库/防手写 JSON 复制粘贴错位）
            let invalid = file.commands.filter { $0.vendor != vendor }
            if !invalid.isEmpty {
                log.error("知识库厂商字段不一致：\(fileName) 含 \(invalid.count) 条非 \(vendor.rawValue) 条目")
                return []
            }
            log.notice("网络知识库加载：\(vendor.label) \(file.commands.count) 条根层条目")
            return file.commands
        } catch {
            log.error("网络知识库 JSON 解析失败：\(fileName) - \(String(describing: error), privacy: .public)")
            return []
        }
    }

    /// 数据健全性校验（测试用；返回问题描述清单，空数组 = 全部健全）
    ///
    /// 校验项：
    ///   - name 非空且不含空白（树节点由空格切分，节点名内不得再含空格）；
    ///   - summary / knowledgeSource 非空（弹窗描述与资料出处是红线字段）；
    ///   - verified 必须如实标注（本阶段要求全部 false——未实机核实不得标 true）；
    ///   - 同层兄弟节点名不得重复；
    ///   - allowedModes 不得包含 unknown（模式无关用空数组表达，不写 unknown）。
    static func invalidEntries(_ commands: [NetworkCommandNode]) -> [String] {
        var problems: [String] = []
        for node in commands {
            validate(node, path: [], into: &problems)
        }
        return problems
    }

    private static func validate(_ node: NetworkCommandNode,
                                 path: [String],
                                 into problems: inout [String]) {
        let fullPath = (path + [node.name]).joined(separator: " ")
        if node.name.isEmpty || node.name.contains(where: \.isWhitespace) {
            problems.append("非法节点名：\(fullPath)")
        }
        if node.summary.isEmpty { problems.append("「\(fullPath)」缺中文说明") }
        if node.knowledgeSource.isEmpty { problems.append("「\(fullPath)」缺资料来源标注") }
        if node.verified {
            problems.append("「\(fullPath)」标为已验证——未经实机核实不得标 true")
        }
        if node.allowedModes.contains(.unknown) {
            problems.append("「\(fullPath)」allowedModes 含 unknown（模式无关用空数组表达）")
        }
        // 同层兄弟去重
        var seen = Set<String>()
        for child in node.children where !seen.insert(child.name).inserted {
            problems.append("重复子命令：\(fullPath) ▸ \(child.name)")
        }
        for child in node.children {
            validate(child, path: path + [node.name], into: &problems)
        }
    }

    /// 全树统计（条目数 = 根层 + 全部后代；性能基准与验收报告用）
    static func totalNodeCount(_ commands: [NetworkCommandNode]) -> Int {
        commands.reduce(0) { $0 + 1 + totalNodeCount($1.children) }
    }
}
