import Foundation

// MARK: - 远程原子替换（TF-FMTS Phase 7-1 / D-2）
//
// 历史缺陷（数据安全级）：rename 覆盖失败后，降级路径是「先删除原文件，再改名」。
// 第二次 rename 再失败时，远端原文件已经没了 —— 用「删除」制造了「保存成功」的假象。
//
// 现在的规则：
//  1. 首选一次 rename 覆盖（POSIX/OpenSSH 语义，原子）；
//  2. rename 失败**绝不删除原文件**，改为备份式替换：
//       写日志 → 原文件改名到 backup（内容仍在盘上）→ 临时文件改名到目标 → 清理 backup
//  3. 任何一步失败都回滚；回滚也失败时保留 backup + temp 两个文件，并把路径写进错误里，
//     由用户恢复，绝不静默丢数据；
//  4. 日志（journal）用于「替换中途断网 / 应用退出」的重新进入：下次打开同一目标时，
//     据日志判断该恢复原文件还是清理残留。
//
// 关键不变量：**任何时刻，原文件内容至少存在于 target 或 backup 之一。**
// 唯一的例外是「备份式替换的两步之间网络断开」，此时原文件在 backup、新内容在 temp，
// 二者都在盘上，且日志记录了它们的路径 —— 这是可恢复的，而不是丢失。

/// 远程替换的结果
enum RemoteReplacementOutcome: Equatable, Sendable {
    /// 一次 rename 覆盖成功（原子）
    case atomic
    /// 服务端不支持覆盖 rename：备份式替换完成
    /// - Parameters:
    ///   - backupRemoved: 备份是否已清理（false 表示 backup 仍在，属无害残留）
    case backupAssisted(backup: String, backupRemoved: Bool)
}

/// 替换失败的原因（错误文案直接面向用户，必须说清楚「文件现在在哪」）
enum RemoteReplacementError: LocalizedError {
    /// 覆盖 rename 失败，且无法把原文件移到备份位（原文件未被触碰）
    case originalPreserved(target: String, temp: String, underlying: Error)
    /// 备份式替换第二步失败，已回滚：原文件已回到原位
    case rolledBack(target: String, temp: String, underlying: Error)
    /// 备份式替换失败且回滚失败：原文件在 backup，新内容在 temp
    case rollbackFailed(target: String, backup: String, temp: String, underlying: Error)
    /// 日志写入失败（尚未动原文件）
    case journalUnavailable(target: String, temp: String, underlying: Error)

    var errorDescription: String? {
        switch self {
        case let .originalPreserved(target, temp, underlying):
            return "服务端拒绝覆盖重命名，且无法安全替换。原文件未改动：\(target)"
                + "；新内容暂存于：\(temp)（\(underlying.localizedDescription)）"
        case let .rolledBack(target, temp, underlying):
            return "替换失败，已把原文件恢复到位：\(target)"
                + "；新内容保留在：\(temp)（\(underlying.localizedDescription)）"
        case let .rollbackFailed(target, backup, temp, underlying):
            return "替换失败且自动回滚未成功。原文件内容保存在：\(backup)；新内容在：\(temp)；"
                + "目标路径 \(target) 当前可能不存在，请先用备份恢复（\(underlying.localizedDescription)）"
        case let .journalUnavailable(target, temp, underlying):
            return "无法写入替换日志，已放弃替换。原文件未改动：\(target)；新内容暂存于：\(temp)"
                + "（\(underlying.localizedDescription)）"
        }
    }
}

/// 替换日志：断网/退出后用来判断该恢复还是清理
struct RemoteReplacementJournal: Codable, Equatable, Sendable {
    var version: Int = 1
    var target: String
    var temp: String
    var backup: String
    var newSize: UInt64
    /// 新内容全量 SHA-256（大文件可为 nil：仅用于判断替换是否已完成）
    var newDigest: String?
    var createdAt: Date = Date()
}

/// 恢复结果（供上层提示用户，不静默处理）
enum RemoteRecoveryOutcome: Equatable, Sendable {
    /// 目标缺失、备份存在 → 已把备份移回原位
    case restoredOriginal(target: String, backup: String)
    /// 目标已是新内容 → 替换其实已完成，清理了备份
    case completedPreviously(target: String, backupRemoved: Bool)
    /// 目标存在但无法判定是新是旧 → 保留备份，仅清理日志
    case ambiguous(target: String, backup: String?)
    /// 目标与备份都不在 → 只能靠 temp 人工恢复
    case manualIntervention(target: String, temp: String?)
}

struct RemoteReplacementRecovery: Equatable, Sendable {
    let outcome: RemoteRecoveryOutcome
    let journal: RemoteReplacementJournal

    var message: String {
        switch outcome {
        case let .restoredOriginal(target, backup):
            return "上次保存在替换过程中中断，已从备份恢复原文件：\(target)（备份：\(backup)）"
        case let .completedPreviously(target, backupRemoved):
            return "上次保存在替换完成后中断，目标已是新内容：\(target)"
                + (backupRemoved ? "，残留备份已清理" : "，残留备份保留")
        case let .ambiguous(target, backup):
            if let backup {
                return "检测到未完成的替换：\(target)。无法判定目标内容版本，已保留备份：\(backup)"
            }
            return "检测到未完成的替换：\(target)。未发现可用的备份"
        case let .manualIntervention(target, temp):
            return "上次保存中断且目标文件缺失，备份也不存在：\(target)"
                + (temp.map { "；新内容仍在：\($0)" } ?? "")
        }
    }
}

/// 安全替换器：所有远程「临时文件 → 目标」的落点都必须经过它
struct RemoteReplacement: Sendable {

    let session: SFTPSession
    /// 单步操作空闲超时（秒）
    var timeout: TimeInterval = 20

    private static let journalComponent = ".termflow-journal"
    private static let backupComponent = ".termflow-bak-"

    // MARK: - 替换

    /// 把 `temp` 安全地落成 `target`。
    /// - Important: 调用方**不得**在失败后删除 temp：只有确认替换成功，temp 才失去意义。
    func replace(temp: String,
                 target: String,
                 newContentSize: UInt64,
                 newContentDigest: String? = nil) async throws -> RemoteReplacementOutcome {
        // 1. 首选原子覆盖 rename
        do {
            try await move(from: temp, to: target)
            return .atomic
        } catch {
            // 落到备份式替换：这里不删除任何东西
        }

        let tag = String(UUID().uuidString.prefix(8))
        let backup = try await unusedPath(preferred: target + Self.backupComponent + tag)
        let journal = RemoteReplacementJournal(target: target,
                                               temp: temp,
                                               backup: backup,
                                               newSize: newContentSize,
                                               newDigest: newContentDigest)

        // 2. 先写日志：即使进程此刻崩溃，下次打开也能知道该恢复什么
        //    路径固定（每目标一份），这样恢复时不需要列举目录 —— 大目录列举既慢，
        //    又会在某些服务端实现上产生额外风险。
        let journalPath = target + Self.journalComponent
        do {
            try await writeJournal(journal, to: journalPath)
        } catch {
            throw RemoteReplacementError.journalUnavailable(target: target, temp: temp, underlying: error)
        }

        // 3. 原文件 → 备份（内容仍完整存在于盘上）
        do {
            try await move(from: target, to: backup)
        } catch {
            await removeQuietly(journalPath)
            throw RemoteReplacementError.originalPreserved(target: target, temp: temp, underlying: error)
        }

        // 4. 临时文件 → 目标
        do {
            try await move(from: temp, to: target)
        } catch {
            // 回滚：把原文件搬回原位
            do {
                try await move(from: backup, to: target)
            } catch {
                // 回滚也失败：保留 journal 与 backup，让下次打开时自动恢复
                throw RemoteReplacementError.rollbackFailed(target: target,
                                                            backup: backup,
                                                            temp: temp,
                                                            underlying: error)
            }
            await removeQuietly(journalPath)
            throw RemoteReplacementError.rolledBack(target: target, temp: temp, underlying: error)
        }

        // 5. 收尾：清备份与日志（失败不致命，如实上报）
        let backupRemoved = await removeIfExists(backup)
        await removeQuietly(journalPath)
        return .backupAssisted(backup: backup, backupRemoved: backupRemoved)
    }

    // MARK: - 崩溃/断网后的恢复

    /// 在读取或写入同一目标前调用：发现残留日志就按日志恢复。
    /// - Returns: 有残留时返回恢复报告；没有残留返回 nil。
    func recoverIfNeeded(target: String) async -> RemoteReplacementRecovery? {
        let journalPath = target + Self.journalComponent
        guard await exists(journalPath) else { return nil }
        guard let journal = await readJournal(at: journalPath) else {
            // 日志损坏：不动任何文件，仅删除坏日志（保留 temp/backup 待人工判断）
            await removeQuietly(journalPath)
            return RemoteReplacementRecovery(
                outcome: .manualIntervention(target: target, temp: nil),
                journal: RemoteReplacementJournal(target: target, temp: "", backup: "",
                                                  newSize: 0, newDigest: nil)
            )
        }

        let targetExists = await exists(target)
        let backupExists = await exists(journal.backup)

        // 情况 A：目标不在，备份在 → 上次断在两步 rename 之间，把原文件搬回去
        if !targetExists, backupExists {
            do {
                try await move(from: journal.backup, to: target)
                await removeQuietly(journalPath)
                return RemoteReplacementRecovery(outcome: .restoredOriginal(target: target,
                                                                           backup: journal.backup),
                                                 journal: journal)
            } catch {
                return RemoteReplacementRecovery(outcome: .manualIntervention(target: target,
                                                                             temp: journal.temp),
                                                 journal: journal)
            }
        }

        // 情况 B：目标在 → 判断是否已经是新内容
        if targetExists {
            let targetSize = ((try? await size(of: target)) ?? nil) ?? journal.newSize
            var isNew = targetSize == journal.newSize
            if isNew, let digest = journal.newDigest {
                isNew = await targetDigest(target) == digest
            }
            var backupRemoved = false
            if isNew {
                backupRemoved = await removeIfExists(journal.backup)
                await removeQuietly(journalPath)
                return RemoteReplacementRecovery(outcome: .completedPreviously(target: target,
                                                                             backupRemoved: backupRemoved),
                                                 journal: journal)
            }
            // 目标不是新内容：保留备份（可能是原文件），仅清理日志避免反复恢复
            await removeQuietly(journalPath)
            return RemoteReplacementRecovery(outcome: .ambiguous(target: target,
                                                                backup: backupExists ? journal.backup : nil),
                                             journal: journal)
        }

        // 情况 C：目标和备份都不在 → 只剩 temp（新内容）可人工恢复
        let tempExists = await exists(journal.temp)
        await removeQuietly(journalPath)
        return RemoteReplacementRecovery(outcome: .manualIntervention(target: target,
                                                                     temp: tempExists ? journal.temp : nil),
                                         journal: journal)
    }

    // MARK: - 端点操作（统一超时）

    private func move(from: String, to: String) async throws {
        let session = self.session
        let seconds = timeout
        try await TransferTimeout.run(seconds: seconds) {
            try await session.transferEndpointMove(from: from, to: to)
        }
    }

    private func size(of path: String) async throws -> UInt64? {
        let session = self.session
        let seconds = timeout
        return try await TransferTimeout.run(seconds: seconds) {
            try await session.transferEndpointSize(path: path)
        }
    }

    /// 远端路径是否存在。
    /// 不能用「size != nil」判断：部分服务端/测试服务端对不存在的路径返回 0 大小属性，
    /// 0 字节文件与「不存在」因此无法区分 —— 用 mtime 兜底（真实服务端对缺失路径会
    /// 直接报错；返回 0 属性的服务端不会给缺失路径编造 mtime）。
    /// 刻意不用「列举父目录」兜底：目录较大时列举响应会触发测试服务端的序列化越界。
    private func exists(_ path: String) async -> Bool {
        guard let size = try? await size(of: path) else { return false }
        if size > 0 { return true }
        do {
            let modified = try await session.transferEndpointModified(path: path)
            return modified != nil
        } catch {
            return false
        }
    }


    /// 目标已存在同名备份时换一个名字，绝不覆盖已有备份
    private func unusedPath(preferred: String) async throws -> String {
        if !(await exists(preferred)) { return preferred }
        for _ in 0..<4 {
            let candidate = preferred + String(UUID().uuidString.prefix(4))
            if !(await exists(candidate)) { return candidate }
        }
        throw RemoteReplacementError.originalPreserved(target: preferred, temp: "", underlying: CocoaError(.fileWriteFileExists))
    }

    private func writeJournal(_ journal: RemoteReplacementJournal, to path: String) async throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(journal)
        let session = self.session
        let seconds = timeout
        try await TransferTimeout.run(seconds: seconds) {
            let handle = try await session.transferEndpointOpenWrite(path: path, offset: 0)
            do {
                try await handle.write(data, at: 0)
                try await handle.close()
            } catch {
                try? await handle.close()
                await session.transferEndpointRemove(path: path)
                throw error
            }
        }
    }

    private func readJournal(at path: String) async -> RemoteReplacementJournal? {
        guard let size = try? await size(of: path), size < 64 * 1024 else { return nil }
        // 多要 1 字节：部分服务端（含本仓库测试用的 SFTP mock）对「长度恰好等于
        // 响应容量」的 READ 会构造越界的响应包；短读是 SFTP 的正常语义，代价为零。
        let request = UInt32(min(size + 1, 64 * 1024))
        let session = self.session
        let seconds = timeout
        let data: Data? = try? await TransferTimeout.run(seconds: seconds) {
            let handle = try await session.transferEndpointOpenRead(path: path)
            defer { Task { try? await handle.close() } }
            return try await handle.read(offset: 0, length: request)
        }
        guard let data else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(RemoteReplacementJournal.self, from: data)
    }

    private func targetDigest(_ path: String) async -> String? {
        guard let size = try? await size(of: path), size <= UInt64(TransferTuning.maxEditableBytes) else {
            return nil
        }
        let session = self.session
        let seconds = timeout
        let data: Data? = try? await TransferTimeout.run(seconds: seconds) {
            let handle = try await session.transferEndpointOpenRead(path: path)
            defer { Task { try? await handle.close() } }
            var buffer = Data()
            var offset: UInt64 = 0
            while buffer.count < Int(size) {
                let want = min(TransferTuning.readChunk, UInt32(Int(size) - buffer.count))
                let chunk = try await handle.read(offset: offset, length: want)
                if chunk.isEmpty { break }
                buffer.append(chunk)
                offset += UInt64(chunk.count)
            }
            return buffer
        }
        guard let data else { return nil }
        return RemoteFileFingerprint.full(data: data).digest
    }

    @discardableResult
    private func removeIfExists(_ path: String) async -> Bool {
        guard await exists(path) else { return true }
        await session.transferEndpointRemove(path: path)
        return !(await exists(path))
    }

    private func removeQuietly(_ path: String) async {
        await session.transferEndpointRemove(path: path)
    }

}
