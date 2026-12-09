import Foundation
import Crypto

// MARK: - 远程文件编辑会话（TF-FMTS Phase 6-D）
//
// 安全边界（都是不可退让的）：
//  1. 编辑期间绝不写原文件：所有保存先写 `<path>.termflow-edit-<8位>` 临时文件；
//  2. 保存前必须重新采集远端身份（大小/mtime/指纹）与打开时比对，不一致就报冲突，
//     由用户选择「覆盖 / 重新加载 / 放弃」，绝不静默覆盖别人的修改；
//  3. 校验临时文件大小与内容摘要后才 rename 覆盖原文件（同目录 rename 为原子操作）；
//  4. 任何一步失败都把当前编辑内容写成本地恢复副本，网络断开也不丢字；
//  5. 编码、BOM、换行符、权限位按打开时的记录还原。
//
// 与传输队列的关系：编辑器不做后台批量传输，它是单文件的交互式读写，
// 但复用同一套端点原语与 32KB 分块上限，不另起协议层。

@MainActor
final class RemoteEditorSession: ObservableObject {

    enum Phase: Equatable {
        case loading
        case editing
        /// 远端在编辑期间被改动：带差异说明，等用户决定
        case conflict(String)
        case saving
        case saved
        case failed(String)
        /// 二进制/超限：只读
        case readOnly(String)
    }

    let session: SFTPSession
    let remotePath: String
    let fileName: String

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var encoding: RemoteTextEncoding = .utf8
    @Published private(set) var lineEnding: RemoteLineEnding = .lf
    @Published private(set) var permissions: UInt32?
    @Published private(set) var statusMessage: String?
    @Published private(set) var hasUnsavedChanges = false
    @Published private(set) var savedAt: Date?
    /// 保存失败后保留的本地副本位置（Finder 可直接打开）
    @Published private(set) var recoveryURL: URL?

    /// 编辑缓冲区（TextEditor 绑定）
    @Published var text: String = "" {
        didSet {
            guard phase == .editing || phase == .conflict("") || isEditingPhase else { return }
            hasUnsavedChanges = (text != originalText)
        }
    }

    private var originalText = ""
    private var baseline: RemoteFileSnapshot?
    private var didLoad = false
    /// 加载时记录的原始字节数（用于「大文件只读」提示与冲突说明）
    private(set) var originalSize: UInt64 = 0
    private var isReadOnly = false

    private var isEditingPhase: Bool {
        if case .editing = phase { return true }
        if case .conflict = phase { return true }
        return false
    }

    init(session: SFTPSession, remotePath: String, fileName: String) {
        self.session = session
        self.remotePath = remotePath
        self.fileName = fileName
    }

    // MARK: - 打开

    func loadIfNeeded() async {
        guard !didLoad else { return }
        didLoad = true
        await load()
    }

    func load() async {
        phase = .loading
        statusMessage = nil
        do {
            // 上次保存若在替换过程中中断（断网/退出），先把远端状态收敛到一个一致点，
            // 否则读到的是「目标缺失」或「目标仍是旧内容」的中间态。
            if let recovery = await remoteReplacement().recoverIfNeeded(target: remotePath) {
                statusMessage = recovery.message
            }

            let size = try await session.transferEndpointSize(path: remotePath) ?? 0
            originalSize = size
            permissions = await session.transferEndpointPermissions(path: remotePath)

            guard size <= UInt64(TransferTuning.maxEditableBytes) else {
                isReadOnly = true
                text = ""
                phase = .readOnly("文件 \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)) 超过编辑上限 \(ByteCountFormatter.string(fromByteCount: Int64(TransferTuning.maxEditableBytes), countStyle: .file))，仅支持下载查看")
                return
            }

            // 按已知大小精确读取：多读一次「EOF 之后的 READ」会被部分服务端
            // （含本地测试服务端）直接断连，代价是整次加载失败。
            let editable = Int(min(size, UInt64(TransferTuning.maxEditableBytes)))
            let data = try await readAll(limit: editable)
            guard UInt64(data.count) == size else {
                // 读取过程中文件被改写：这时的内容既不是完整的旧版本也不是新版本，
                // 不能当作基线（否则保存判定一定错）。
                throw EditorError.unstableRead(expected: size, actual: UInt64(data.count))
            }
            guard let document = RemoteTextCodec.decode(data) else {
                isReadOnly = true
                text = ""
                phase = .readOnly("二进制或不受支持的编码，仅支持只读预览/下载")
                return
            }

            encoding = document.encoding
            lineEnding = document.lineEnding
            text = document.text
            originalText = document.text
            hasUnsavedChanges = false
            // D-1：基线与保存前检查必须用**同一种算法**。编辑上限是 4MB，
            // 全量 SHA-256 的读取代价有界，因此编辑会话一律全量，不再按大小切换口径。
            baseline = RemoteFileSnapshot(size: UInt64(data.count),
                                          modified: try? await session.transferEndpointModified(path: remotePath),
                                          fingerprint: .full(data: data))
            phase = .editing
        } catch {
            phase = .failed("打开失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 保存

    /// - Parameter force: 用户已确认「仍然覆盖」时传 true（仍需走临时文件 + 原子替换）
    @discardableResult
    func save(force: Bool = false) async -> Bool {
        guard !isReadOnly else {
            statusMessage = "当前文件为只读模式，无法保存"
            return false
        }
        guard phase != .saving else { return false }

        // 有未保存改动时的内容快照：保存过程中用户继续输入不影响本次写盘
        let payload = text

        phase = .saving
        statusMessage = nil

        do {
            guard let data = RemoteTextCodec.encode(payload,
                                                    encoding: encoding,
                                                    lineEnding: lineEnding) else {
                throw EditorError.encodingFailed(encoding.displayName)
            }
            guard data.count <= TransferTuning.maxEditableBytes else {
                throw EditorError.tooLarge(data.count)
            }

            // 0. 先收敛上次中断的替换（否则会对着中间态做冲突判定）
            if let recovery = await remoteReplacement().recoverIfNeeded(target: remotePath) {
                statusMessage = recovery.message
            }

            // 1. 冲突检查（force 时跳过比较，但仍重新采集身份）
            let current = try await snapshotRemote()
            if !force, let baseline, !current.matches(baseline) {
                phase = .conflict("远端文件已被其他程序修改（大小 \(baseline.size) → \(current.size)，\(current.fingerprint.algorithmDescription) 不一致）。继续保存会覆盖对方的改动。")
                return false
            }

            // 2. 写临时文件（同目录，保证 rename 原子）
            let temp = remotePath + ".termflow-edit-\(UUID().uuidString.prefix(8))"
            try await writeAll(data, to: temp)

            // 3. 校验大小（内容摘要用本地数据即可，服务端读回要额外一趟且有分块上限）
            let written = try await session.transferEndpointSize(path: temp) ?? 0
            guard written == UInt64(data.count) else {
                // 不清理 temp：它和本地恢复副本是这次修改仅存的两处副本，
                // 清理必须在「确认保存成功」之后（D-2）。
                throw EditorError.sizeMismatch(expected: UInt64(data.count), actual: written, temp: temp)
            }

            // 4. 权限还原（失败不阻断：内容已正确，权限差异只提示）
            // 注意：`session.refresh()` 会清空 statusMessage，所以这里先记下来，最后统一回填。
            var notices: [String] = []
            if let permissions {
                do {
                    try await session.transferEndpointChmod(path: temp, mode: permissions)
                } catch {
                    notices.append("权限位恢复失败（文件内容已保存）：\(error.localizedDescription)")
                }
            }

            // 5. 安全替换：失败即拒绝保存，绝不先删原文件（D-2）
            switch try await remoteReplacement().replace(temp: temp,
                                                          target: remotePath,
                                                          newContentSize: UInt64(data.count),
                                                          newContentDigest: RemoteFileFingerprint.full(data: data).digest) {
            case .atomic:
                break
            case let .backupAssisted(backup, backupRemoved):
                notices.append(backupRemoved
                    ? "服务端不支持原子覆盖，已用备份式替换完成（原文件已备份并清理）"
                    : "服务端不支持原子覆盖，已用备份式替换完成；备份保留在 \(backup)")
            }

            // 6. 刷新会话目录与基线
            session.refresh()
            originalText = payload
            hasUnsavedChanges = (text != originalText)
            baseline = try await snapshotRemote()
            savedAt = Date()
            recoveryURL = nil
            phase = .saved
            statusMessage = notices.isEmpty ? nil : notices.joined(separator: "；")
            return true
        } catch {
            let message = "保存失败：\(error.localizedDescription)"
            let recovery = persistRecoveryCopy(payload)
            recoveryURL = recovery
            if let recovery {
                phase = .failed("\(message)（已保留本地副本：\(recovery.lastPathComponent)）")
            } else {
                phase = .failed(message)
            }
            return false
        }
    }

    /// 用户选择「放弃我的修改」：回到远端当前内容
    func discardChanges() async {
        await load()
    }

    /// 冲突后选择「用我的版本覆盖」：仍走临时文件 + 原子替换
    @discardableResult
    func overwriteResolvingConflict() async -> Bool {
        await save(force: true)
    }

    // MARK: - 远端读写（32KB 分块，带操作超时）

    /// 读取前 `limit` 字节。**必须按精确长度读**：offset 到达 EOF 后再发一次 READ，
    /// 部分服务端（本地测试服务端、个别 sftp-server 配置）会直接断连，
    /// 表现为 `SFTPError.connectionClosed`，把「打开一个普通文本文件」变成加载失败。
    private func readAll(limit: Int) async throws -> Data {
        guard limit > 0 else { return Data() }
        let handle = try await session.transferEndpointOpenRead(path: remotePath)
        defer { Task { try? await handle.close() } }

        var data = Data()
        var offset: UInt64 = 0
        while data.count < limit {
            let want = min(TransferTuning.readChunk, UInt32(limit - data.count))
            let readOffset = offset
            let chunk = try await TransferTimeout.run(seconds: 20) { [handle] in
                try await handle.read(offset: readOffset, length: want)
            }
            if chunk.isEmpty { break }
            data.append(chunk)
            offset += UInt64(chunk.count)
        }
        return data
    }

    private func writeAll(_ data: Data, to path: String) async throws {
        let handle = try await session.transferEndpointOpenWrite(path: path, offset: 0)
        var offset: UInt64 = 0
        var buffer = data
        do {
            while !buffer.isEmpty {
                let slice = buffer.prefix(Int(TransferTuning.readChunk))
                let chunk = Data(slice)
                let writeOffset = offset
                try await TransferTimeout.run(seconds: 20) { [handle] in
                    try await handle.write(chunk, at: writeOffset)
                }
                offset += UInt64(chunk.count)
                buffer.removeFirst(chunk.count)
            }
            try await TransferTimeout.run(seconds: 20) { [handle] in
                try await handle.close()
            }
        } catch {
            try? await handle.close()
            await session.transferEndpointRemove(path: path)
            throw error
        }
    }

    private func snapshotRemote() async throws -> RemoteFileSnapshot {
        let size = try await session.transferEndpointSize(path: remotePath) ?? 0
        let modified = try await session.transferEndpointModified(path: remotePath)

        // D-1：与 `load()` 使用同一口径 —— 可编辑范围内的文件一律全量 SHA-256。
        // 采用采样会把「中间区域改写」漏成静默覆盖，而编辑上限 4MB 让全量读取代价有界。
        guard size <= UInt64(TransferTuning.maxEditableBytes) else {
            // 理论上不可达（超限文件是只读的）；真走到这里说明文件在编辑期间变大了，
            // 保守判定为「已变化」而不是拿采样结果去和全量比。
            return RemoteFileSnapshot(size: size, modified: modified,
                                      fingerprint: .sampled(size: size,
                                                            window: Int(TransferTuning.fingerprintWindow),
                                                            head: Data(), tail: Data()))
        }
        let data = try await readAll(limit: Int(size))
        guard UInt64(data.count) == size else {
            throw EditorError.unstableRead(expected: size, actual: UInt64(data.count))
        }
        return RemoteFileSnapshot(size: size, modified: modified, fingerprint: .full(data: data))
    }

    /// 安全替换器（统一超时口径）
    private func remoteReplacement() -> RemoteReplacement {
        RemoteReplacement(session: session, timeout: 20)
    }

    // MARK: - 本地恢复副本

    /// 保存失败时的兜底：内容写到应用支持目录，避免「网络断了、字没了」
    @discardableResult
    private func persistRecoveryCopy(_ content: String) -> URL? {
        let fm = FileManager.default
        guard let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = base.appendingPathComponent("TermFlow/remote-edit-recovery", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date())
                .replacingOccurrences(of: ":", with: "-")
            let safeName = TransferManager.safeLocalComponent(fileName, fallback: "untitled")
            let url = dir.appendingPathComponent("\(safeName).\(stamp).rec")
            try content.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    enum EditorError: LocalizedError {
        case encodingFailed(String)
        case tooLarge(Int)
        case sizeMismatch(expected: UInt64, actual: UInt64, temp: String)
        /// 读取长度与 stat 大小不一致：文件在读取过程中被改写
        case unstableRead(expected: UInt64, actual: UInt64)

        var errorDescription: String? {
            switch self {
            case .encodingFailed(let name): return "无法用 \(name) 编码保存（内容含该编码不支持的字符）"
            case .tooLarge(let bytes): return "内容过大（\(bytes) 字节），超过编辑上限"
            case let .sizeMismatch(expected, actual, temp):
                return "写入校验失败：期望 \(expected) 字节，服务端实际 \(actual) 字节。原文件未改动，新内容保留在 \(temp)"
            case let .unstableRead(expected, actual):
                return "读取长度（\(actual) 字节）与文件大小（\(expected) 字节）不一致，文件正在被其他程序修改，请重新打开"
            }
        }
    }
}
