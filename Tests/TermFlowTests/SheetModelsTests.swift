import Testing
import Foundation
@testable import TermFlow

@MainActor
struct SheetModelsTests {

    private func tempStoreFile() throws -> SQLiteDatabase {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-sheetmodels-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try AppDatabase.openDatabase(at: dir.appendingPathComponent("test.sqlite").path)
    }

    @Test func 端口自由输入校验() throws {
        let model = SessionEditorModel(config: SessionConfig(), isNew: true)

        // 空主机无效
        #expect(!model.isValid)

        // 主机/用户名对：端口留空也合法（不预填值，空=默认 22）
        model.config.host = "10.0.0.1"
        model.config.username = "root"
        model.portText = ""
        #expect(model.isValid)

        // 端口非法
        model.portText = "abc"
        #expect(!model.isValid)

        // 端口超范围
        model.portText = "99999"
        #expect(!model.isValid)

        // 合法
        model.portText = "8022"
        #expect(model.isValid)

        // 留空（含纯空格）保存 → 保持默认 22
        model.portText = "  "
        let saved = model.save(store: SessionStore(database: try tempStoreFile()))
        #expect(saved.port == 22)
    }

    @Test func 保存落库并整理字段() throws {
        let file = try tempStoreFile()
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: file.path)) }

        var config = SessionConfig()
        config.host = " 192.168.1.10 "
        config.name = " 测试机 "
        config.username = " ops "
        let model = SessionEditorModel(config: config, isNew: true)
        model.portText = "2222"

        let saved = model.save(store: SessionStore(database: file))

        #expect(saved.host == "192.168.1.10")
        #expect(saved.name == "测试机")
        #expect(saved.username == "ops")
        #expect(saved.port == 2222)
    }

    @Test func 密码写入加密库() throws {
        // 隔离凭据库（独立 defaults + 独立钥匙串 service），不污染真实数据
        let vault = makeIsolatedSecretVault()

        var config = SessionConfig()
        config.auth = .password
        let model = SessionEditorModel(config: config, isNew: true)
        model.config.host = "h"
        model.passwordInput = "s3cret-密码"
        model.save(store: SessionStore(database: try tempStoreFile()), vault: vault)

        let account = SecretStore.sessionAccount(config.id)
        #expect(vault.read(account: account) == "s3cret-密码")
        #expect(vault.has(account: account))
        vault.delete(account: account)
        #expect(!vault.has(account: account))
        vault.deleteMasterKeyForTesting()
    }

    @Test func 凭据模型默认值() {
        var config = SessionConfig()
        config.host = "h"
        let model = CredentialPromptModel(config: config, intent: .terminal)
        #expect(model.password.isEmpty)
        #expect(model.saveToKeychain)
    }
}
