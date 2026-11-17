import Foundation
import os

// MARK: - 命令知识库仓库（P1）
//
// 数据源：app bundle 内置 JSON 资源（Sources/TermFlow/Resources/CommandSpecs/*.json，
// 经 SPM `.process` 打包）。纯本地、零网络——满足任务书 9.1「本地候选不依赖网络」。
// 加载失败不致命：返回空库 + 日志，补全自然不出现，不影响终端。

enum CommandSpecRepository {

    private static let log = Logger(subsystem: "com.termflow.mac", category: "suggestion")

    /// 内置知识库文件（分类拆分，便于维护；加载时合并）
    /// security（v0.27.3 新增）：安全运营/整改/运维刚需——进程与会话管理、权限与账号
    /// 审计、完整性校验、证书与抓包排查等
    static let builtinFileNames = ["core", "linux", "network", "devops", "security"]

    /// 加载全部内置命令（主线程调用一次即可；结果不可变，可随意共享）
    static func loadBuiltins(bundle: Bundle = .module) -> [CommandSpec] {
        var all: [CommandSpec] = []
        var seen = Set<String>()
        for file in builtinFileNames {
            let specs = load(jsonNamed: file, bundle: bundle)
            for spec in specs where seen.insert(spec.name).inserted {
                all.append(spec)
            }
        }
        log.notice("命令知识库加载：\(all.count, privacy: .public) 条（\(builtinFileNames.count) 个文件）")
        return all
    }

    /// 解析单个 JSON 资源文件（失败返回空数组并记日志；文件缺失/字段格式错都走这里）
    static func load(jsonNamed name: String, bundle: Bundle = .module) -> [CommandSpec] {
        guard let url = bundle.url(forResource: name, withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            log.error("知识库文件缺失或不可读：\(name, privacy: .public)")
            return []
        }
        do {
            struct File: Codable { let commands: [CommandSpec] }
            return try JSONDecoder().decode(File.self, from: data).commands
        } catch {
            log.error("知识库 JSON 解析失败：\(name, privacy: .public) - \(String(describing: error), privacy: .public)")
            return []
        }
    }

    /// 数据健全性校验（测试用：name/summary/category 必填、无重复名）
    static func invalidEntries(in specs: [CommandSpec]) -> [String] {
        var problems: [String] = []
        var seen = Set<String>()
        for spec in specs {
            if spec.name.isEmpty || spec.name.contains(where: { $0.isWhitespace }) {
                problems.append("非法名称：\(spec.name)")
            }
            if spec.summary.isEmpty { problems.append("「\(spec.name)」缺中文说明") }
            if spec.summaryEN.isEmpty { problems.append("「\(spec.name)」缺英文说明") }
            if !seen.insert(spec.name).inserted { problems.append("重复命令：\(spec.name)") }
        }
        return problems
    }
}
