import Testing
import Foundation
@testable import TermFlow

/// 远端条目名 → 本地路径的安全边界（恶意 SFTP 服务端可用 `../` 逃逸下载目录）。
@Suite
struct TransferPathSafetyTests {

    @Test func 普通文件名保持不变() {
        #expect(TransferManager.safeLocalComponent("report.pdf") == "report.pdf")
        #expect(TransferManager.safeLocalComponent("配置 备份.tar.gz") == "配置 备份.tar.gz")
    }

    @Test func 父目录穿越被裁剪为单一组件() {
        #expect(TransferManager.safeLocalComponent("../../Library/LaunchAgents/evil.plist")
                == "evil.plist")
        #expect(TransferManager.safeLocalComponent("a/b/c.txt") == "c.txt")
        #expect(TransferManager.safeLocalComponent("/etc/passwd") == "passwd")
    }

    @Test func 空名与点段使用回退名() {
        #expect(TransferManager.safeLocalComponent("..") == "download")
        #expect(TransferManager.safeLocalComponent("../") == "download")
        #expect(TransferManager.safeLocalComponent(".") == "download")
        #expect(TransferManager.safeLocalComponent("") == "download")
        #expect(TransferManager.safeLocalComponent("  ") == "download")
    }

    @Test func 拼接后仍位于目标目录内() {
        let base = URL(fileURLWithPath: "/tmp/termflow-download", isDirectory: true)
        let target = base.appendingPathComponent(
            TransferManager.safeLocalComponent("../../.zshrc"))
        #expect(target.path == "/tmp/termflow-download/.zshrc")
    }
}
