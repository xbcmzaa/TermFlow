import XCTest
@testable import TermFlow

@MainActor
final class SecretVaultStatusTests: XCTestCase {

    private func makeVault() -> (vault: SecretVault, suite: String) {
        let suite = "SecretVaultStatusTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-status-\(UUID().uuidString)/master.key")
        let vault = SecretVault(defaults: defaults, keychainService: "test.status",
                                masterKeyFileURL: file)
        return (vault, suite)
    }

    private func cleanup(_ vault: SecretVault, suite: String) {
        vault.defaultsForTesting.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: vault.masterKeyFileURL.deletingLastPathComponent())
    }

    func testNormalSaveIsAvailableAndDeleteResetsStatus() throws {
        let (vault, suite) = makeVault()
        defer { cleanup(vault, suite: suite) }
        let account = "ai.provider:\(UUID().uuidString)"

        XCTAssertEqual(vault.secretStatus(account: account), .notConfigured)
        try vault.save("sk-ok", account: account)
        XCTAssertEqual(vault.secretStatus(account: account), .available)
        XCTAssertEqual(vault.read(account: account), "sk-ok")

        vault.delete(account: account)
        XCTAssertEqual(vault.secretStatus(account: account), .notConfigured)
    }

    func testCorruptedCiphertextIsReportedAndNotOverwritten() throws {
        let (vault, suite) = makeVault()
        defer { cleanup(vault, suite: suite) }
        let account = "ai.provider:\(UUID().uuidString)"
        try vault.save("sk-ok", account: account)
        vault.corruptSealedDataForTesting()

        XCTAssertEqual(vault.secretStatus(account: account), .decryptionFailed)
        let before = vault.defaultsForTesting.data(forKey: "termflow.secrets.v2")
        XCTAssertThrowsError(try vault.save("sk-new", account: account))
        let after = vault.defaultsForTesting.data(forKey: "termflow.secrets.v2")
        XCTAssertEqual(before, after)
    }

    func testCorruptedEnvelopeIsReported() throws {
        let (vault, suite) = makeVault()
        defer { cleanup(vault, suite: suite) }
        let account = "ai.provider:\(UUID().uuidString)"
        try vault.save("sk-ok", account: account)
        vault.defaultsForTesting.set(Data("not-an-envelope".utf8),
                                     forKey: "termflow.secrets.v2")

        XCTAssertEqual(vault.secretStatus(account: account), .corruptedCiphertext)
        XCTAssertThrowsError(try vault.save("sk-new", account: account))
    }

    func testMissingMasterKeyIsReported() throws {
        let (vault, suite) = makeVault()
        defer { cleanup(vault, suite: suite) }
        let account = "ai.provider:\(UUID().uuidString)"
        try vault.save("sk-ok", account: account)
        vault.deleteMasterKeyForTesting()

        XCTAssertEqual(vault.secretStatus(account: account), .masterKeyMissing)
        XCTAssertNil(vault.read(account: account))
    }
}
