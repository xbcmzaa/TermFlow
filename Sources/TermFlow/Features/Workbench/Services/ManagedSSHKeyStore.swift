import Foundation

/// 钥匙串受管 SSH 私钥文件（Application Support/TermFlow/Keys/sshkey-<uuid>.key，0600）
enum ManagedSSHKeyStore {

    static var directory: URL { ManagedKeyFile.directory }

    static func url(for keyID: UUID, in directory: URL = ManagedSSHKeyStore.directory) -> URL {
        directory.appendingPathComponent("sshkey-\(keyID.uuidString).key")
    }

    static func publicKeyURL(for keyID: UUID,
                             in directory: URL = ManagedSSHKeyStore.directory) -> URL {
        url(for: keyID, in: directory).appendingPathExtension("pub")
    }

    /// 把外部私钥复制进受管目录；调用方负责校验内容与清理
    @discardableResult
    static func importFile(from source: URL, keyID: UUID,
                           in directory: URL = ManagedSSHKeyStore.directory) throws -> URL {
        try ensureDirectory(directory)
        let target = url(for: keyID, in: directory)
        let data = try Data(contentsOf: source)
        try data.write(to: target, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: target.path)
        return target
    }

    @discardableResult
    static func write(_ pem: String, keyID: UUID,
                      in directory: URL = ManagedSSHKeyStore.directory) throws -> URL {
        try ensureDirectory(directory)
        let target = url(for: keyID, in: directory)
        var text = pem
        if !text.hasSuffix("\n") { text += "\n" }
        try text.write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: target.path)
        return target
    }

    /// 首次导入可能发生在生成密钥之前：目录必须由这里保证存在，且权限为 0700。
    private static func ensureDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700],
                                               ofItemAtPath: directory.path)
    }

    static func delete(keyID: UUID, in directory: URL = ManagedSSHKeyStore.directory) {
        try? FileManager.default.removeItem(at: url(for: keyID, in: directory))
        try? FileManager.default.removeItem(at: publicKeyURL(for: keyID, in: directory))
    }

    static func exists(keyID: UUID, in directory: URL = ManagedSSHKeyStore.directory) -> Bool {
        FileManager.default.fileExists(atPath: url(for: keyID, in: directory).path)
    }
}
