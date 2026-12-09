import Foundation

/// 粘贴私钥内容的受管存储（v0.28.133）
/// SSH 认证链路只接受密钥文件路径（`.keyFile(path, passphrase:)`），
/// 因此把用户直接粘贴的 PEM 原文落到应用支持目录（目录 0700 / 文件 0600），
/// 再由 keyPath 引用。同一会话重复保存时覆盖同一文件，避免残留旧密钥。
enum ManagedKeyFile {

    /// ~/Library/Application Support/TermFlow/Keys（不存在则创建）
    static var directory: URL {
        let dir = URL.applicationSupportDir.appendingPathComponent("Keys", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // 若目录是旧版本以更宽权限创建的，收敛到 0700（幂等、失败不阻塞）。
        try? FileManager.default.setAttributes([.posixPermissions: 0o700],
                                               ofItemAtPath: dir.path)
        return dir
    }

    static func url(for sessionID: UUID) -> URL {
        directory.appendingPathComponent("session-\(sessionID.uuidString).key")
    }

    /// 该路径是否为本应用托管的粘贴密钥文件
    static func isManaged(path: String) -> Bool {
        path.hasPrefix(directory.path + "/")
    }

    @discardableResult
    static func write(_ pem: String, sessionID: UUID) throws -> URL {
        let target = url(for: sessionID)
        var text = pem
        if !text.hasSuffix("\n") { text += "\n" }
        try text.write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: target.path)
        return target
    }
}
