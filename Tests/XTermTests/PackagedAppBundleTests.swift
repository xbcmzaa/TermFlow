import Testing
import Foundation
@testable import XTerm

/// v0.27.0 发布事故回归防护（2026-11-08 用户反馈：点击连接会话即崩溃）：
/// 根因是打包脚本未分发 SPM 资源 bundle——release .app 内 `Bundle.module`
/// 只查 main bundle，找不到 `XTerm_XTerm.bundle` 时 fatalError（首次连接创建
/// 终端 Pane → CommandSuggestionEngine.shared → loadBuiltins → 崩）。
///
/// 本测试在打包产物存在时验证其内的知识库资源完整可加载（等价于该崩溃路径的排除）；
/// 未打包时自动跳过（swift test 日常运行不依赖打包产物）。
@Suite("打包产物·资源完整性")
struct PackagedAppBundleTests {

    private static func projectRoot() -> URL {
        // #filePath = .../projects/XTerm/Tests/XTermTests/PackagedAppBundleTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // XTermTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent() // XTerm
    }

    @Test("打包 app 内知识库资源可加载（v0.27.0 连接崩溃的回归防护）")
    func packagedCatalogLoads() throws {
        let appBundle = Self.projectRoot()
            .appendingPathComponent("build/TermFlow.app/Contents/Resources/XTerm_XTerm.bundle")
        guard FileManager.default.fileExists(atPath: appBundle.path) else {
            // 打包产物不存在（仅 swift test 日常运行）：跳过——发布前由 package-app.sh 硬校验兜底
            print("⏭️ 未发现打包产物（build/TermFlow.app），跳过资源完整性检查")
            return
        }
        guard let bundle = Bundle(url: appBundle) else {
            Issue.record("XTerm_XTerm.bundle 存在但无法构造 Bundle")
            return
        }
        let specs = CommandSpecRepository.loadBuiltins(bundle: bundle)
        #expect(specs.count == 72, "打包内知识库应完整（72 条），当前 \(specs.count)——资源分发不完整将导致 release 首次连接即崩")
        #expect(CommandSpecRepository.invalidEntries(in: specs).isEmpty)
        // 抽查 v0.27.1 新增能力在包内可用（引号感知/valueType 驱动依赖的数据）
        #expect(specs.contains { $0.name == "tar" && ($0.options?.count ?? 0) >= 8 })
        #expect(specs.contains { spec in
            spec.name == "git" && (spec.options ?? []).contains { $0.valueType == .directory }
        })
    }
}
