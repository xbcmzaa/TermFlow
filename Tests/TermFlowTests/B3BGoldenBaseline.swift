import Testing
import Foundation
@testable import TermFlow

// MARK: - B3-B 迁移前行为基线（冻结）
//
// 本文件是 **Phase A 的审计产物**，与迁移实现完全独立。
//
// 任务书 §7.3：「迁移前参照实现应冻结在测试目标中。禁止让新旧实现共用同一套映射代码
// 后再宣称两者等价。」
//
// 冻结了两层参照：
//
// | 参照 | 实现方式 | 独立性 |
// |---|---|---|
// | `FrozenLegacyKnowledgeBase` | 自己读源 JSON、自己的文件清单、自己的合并去重 | 不调用 `CommandSpecRepository.loadBuiltins()`，不经统一层，不与新实现共用代码 |
// | `GoldenCandidates` | 纯字面量（`b7364ac` 实测记录） | 不调用任何实现 |
//
// 交叉验证：字面量盯住「用户可见结果没变」，冻结知识库盯住「数据没变」，
// 迁移后实现分别与两者比对 —— 任何一侧退化成「自己和自己比」都会立刻暴露。

// MARK: - 冻结的迁移前知识库（独立实现）

enum FrozenLegacyKnowledgeBase {

    /// 迁移前的文件顺序（历史值，冻结；`CommandSpecRepository` 改动不影响这里）
    static let fileNames = ["core", "linux", "network", "devops", "security"]

    /// 直接读仓库源文件（不经 bundle、不经 Repository、不去重合并复用）
    static func specs() throws -> [CommandSpec] {
        var all: [CommandSpec] = []
        var seen = Set<String>()
        for file in fileNames {
            let url = root().appendingPathComponent(
                "Sources/TermFlow/Resources/CommandSpecs/\(file).json")
            let data = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode(File.self, from: data)
            for spec in decoded.commands where seen.insert(spec.name).inserted {
                all.append(spec)
            }
        }
        return all
    }

    private struct File: Decodable { let commands: [CommandSpec] }

    private static func root() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // TermFlowTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repo
    }
}

// MARK: - 迁移前行为字面量（Golden）

enum GoldenCandidates {

    /// 命令位置候选（`b7364ac` 实测，`maxCandidates == 10`）
    /// 格式 `"命令名:匹配类型"`，顺序即弹窗展示顺序。
    static let commandPosition: [(token: String, expected: [String])] = [
        ("docker", ["docker:exact", "docker-compose:prefix"]),
        ("systemctl", ["systemctl:exact"]),
        ("journalctl", ["journalctl:exact"]),
        ("find", ["find:exact"]),
        ("ls", ["ls:exact", "lsof:prefix", "lsblk:prefix", "lscpu:prefix", "lsmod:prefix",
                "lspci:prefix", "lsusb:prefix", "last:fuzzy", "less:fuzzy", "openssl:keyword"]),
        ("grep", ["grep:exact", "pgrep:fuzzy"]),
        ("ssh", ["ssh:exact", "ssh-keygen:prefix", "ssh-copy-id:prefix", "scp:keyword"]),
        ("tar", ["tar:exact", "traceroute:fuzzy"]),
        ("df", ["df:exact"]),
        ("ps", ["ps:exact", "passwd:fuzzy", "openssl:fuzzy", "docker-compose:fuzzy"]),
        // 边界与形态
        ("doc", ["docker:prefix", "docker-compose:prefix"]),
        ("sys", ["systemctl:prefix", "systemd-analyze:prefix", "service:keyword", "journalctl:keyword"]),
        ("DOCKER", ["docker:keyword", "docker-compose:keyword"]),
        ("  ls", ["ls:exact", "lsof:prefix", "lsblk:prefix", "lscpu:prefix", "lsmod:prefix",
                  "lspci:prefix", "lsusb:prefix", "last:fuzzy", "less:fuzzy", "openssl:keyword"]),
        ("docker  ", ["docker:exact", "docker-compose:prefix"]),
        ("", []),
        (" ", []),
        ("zzzz", []),
        ("zz", []),
        ("-", ["ssh-keygen:fuzzy", "ssh-copy-id:fuzzy", "docker-compose:fuzzy", "systemd-analyze:fuzzy"]),
    ]

    /// 子命令 / 参数位置（格式 `"子命令或选项名:匹配类型"`）
    static let otherPositions: [(line: String, expected: [String])] = [
        ("docker p", ["ps:prefix", "pull:prefix", "push:prefix",
                      "stop:fuzzy", "compose:fuzzy", "inspect:fuzzy"]),
        ("docker ps", ["ps:exact", "push:fuzzy", "compose:fuzzy"]),
        ("git ch", ["checkout:prefix", "fetch:fuzzy", "branch:fuzzy"]),
        ("docker -", ["-H:prefix"]),
        // TF-COMPLETION-02：短选项组合候选（exact 当前 token + 仍可追加的短选项）
        ("tar -x", ["-x:exact", "-C:prefix", "-c:prefix", "-z:prefix", "-j:prefix",
                    "-J:prefix", "-v:prefix", "-f:prefix", "-t:prefix"]),
        ("systemctl --", ["--now:prefix", "--user:prefix", "--no-pager:prefix"]),
        // TF-COMPLETION-02：短选项候选在前，长选项在后（± 父命令参数合并）
        ("docker ps -", ["-a:prefix", "-q:prefix", "-H:prefix", "--format:prefix"]),
    ]

    static func label(_ kind: MatchKind) -> String {
        switch kind {
        case .exact: return "exact"
        case .prefix: return "prefix"
        case .aliasPrefix: return "aliasPrefix"
        case .fuzzy: return "fuzzy"
        case .aliasFuzzy: return "aliasFuzzy"
        case .keyword: return "keyword"
        }
    }
}
