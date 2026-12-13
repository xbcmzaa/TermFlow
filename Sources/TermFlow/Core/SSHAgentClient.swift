import Foundation
import Darwin

// MARK: - TF-OPS-WORKBENCH-02 §5.2：ssh-agent 协议客户端
//
// Citadel / NIO SSH 0.3.7 没有 ssh-agent 通道，但暴露了
// `NIOSSHPrivateKeyProtocol` 扩展点，允许自带签名实现。这里实现 agent 协议
// （draft-miller-ssh-agent）的三个最小消息：
//
//   SSH_AGENTC_REQUEST_IDENTITIES (11) → SSH_AGENT_IDENTITIES_ANSWER (12)
//   SSH_AGENTC_SIGN_REQUEST       (13) → SSH_AGENT_SIGN_RESPONSE      (14)
//   SSH_AGENT_FAILURE             ( 5)
//
// 设计要点：
// - **每次请求建立一条新连接**：agent socket 是本地 unix socket，建连成本极低；
//   一次性连接让并发签名之间没有共享状态，也不需要读循环线程。
// - **只读公钥材料，不触碰私钥**：私钥永不离开 agent 进程。
// - **超时**：SO_RCVTIMEO / SO_SNDTIMEO 5 秒，避免握手线程被卡死的 agent 阻塞。
// - 协议帧是「uint32 长度 + 负载」，读写都必须精确到字节，不能假设一次 read 读满。

/// ssh-agent 交互错误。
enum SSHAgentError: LocalizedError, Equatable {
    /// 进程环境里没有 SSH_AUTH_SOCK。
    case socketUnavailable
    /// unix socket 建连失败（agent 未运行 / 路径失效 / 权限不足）。
    case connectFailed(String)
    /// 读写失败（超时、连接提前关闭）。
    case ioFailed(String)
    /// agent 返回了无法解析或不符合协议的负载。
    case protocolError(String)
    /// agent 明确拒绝（SSH_AGENT_FAILURE），通常是身份不存在或需要用户确认被拒。
    case agentRejected
    /// agent 没有该身份。
    case identityUnavailable

    var errorDescription: String? {
        switch self {
        case .socketUnavailable:
            return "未检测到 ssh-agent（SSH_AUTH_SOCK 为空）；请先启动 agent（如 eval \"$(ssh-agent -s)\"）并 ssh-add 私钥"
        case .connectFailed(let reason):
            return "连接 ssh-agent 失败：\(reason)"
        case .ioFailed(let reason):
            return "与 ssh-agent 通信失败：\(reason)"
        case .protocolError(let reason):
            return "ssh-agent 协议错误：\(reason)"
        case .agentRejected:
            return "ssh-agent 拒绝签名请求（身份不可用或用户拒绝授权）"
        case .identityUnavailable:
            return "ssh-agent 中不存在该身份（可能已被 ssh-add -d 移除）"
        }
    }
}

/// agent 中的一个可用身份（只有公钥，没有私钥）。
struct SSHAgentIdentity: Hashable, Sendable {
    /// 完整 OpenSSH wire blob：`string(type) || key material`。
    let blob: Data
    /// agent 侧的注释（通常是 `user@host`）。
    let comment: String

    init(blob: Data, comment: String = "") {
        self.blob = blob
        self.comment = comment
    }

    /// blob 首段字符串：`ssh-ed25519` / `ecdsa-sha2-nistp256` / `ssh-ed25519-cert-v01@openssh.com`。
    var algorithm: String {
        SSHAgentIdentity.algorithmName(in: blob) ?? ""
    }

    /// 去掉首段算法名之后的密钥材料（写入自定义公钥时使用）。
    var keyMaterial: Data {
        SSHWireString.readString(from: blob).rest ?? Data()
    }

    /// 是否为 OpenSSH 证书身份。
    var isCertificate: Bool {
        algorithm.hasSuffix("-cert-v01@openssh.com")
    }

    /// `SHA256:...` 指纹（对完整 blob 求 SHA256，与 ssh-keygen 一致）。
    var fingerprintSHA256: String {
        SSHPublicKeyFormatter.fingerprintSHA256(forPublicKeyBlob: blob)
    }

    /// 列表展示名：注释优先，否则用算法 + 指纹前缀。
    var displayName: String {
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let fingerprint = fingerprintSHA256
        let short = fingerprint.count > 24
            ? String(fingerprint.prefix(24)) + "…"
            : fingerprint
        return "\(algorithm.isEmpty ? "未知算法" : algorithm) · \(short)"
    }

    /// 该身份能否被当前实现使用（RSA / 未知算法不支持）。
    var isSupported: Bool {
        SSHAgentKeyTags.tag(for: algorithm) != nil
    }
}

/// agent 返回的签名：算法名 + 内层签名字节（已去掉算法串）。
struct SSHAgentSignature: Sendable {
    let algorithm: String
    let bytes: Data
}

// MARK: - 客户端

enum SSHAgentClient {

    /// 当前进程可见的 agent socket 路径。
    static func socketPath() -> String? {
        guard let path = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"],
              !path.isEmpty else { return nil }
        return path.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var isAvailable: Bool { socketPath() != nil }

    /// 列举 agent 中的全部身份。
    /// - Note: agent 不可用或协议失败时抛错；调用方应把它当作「该认证方式当前不可用」，
    ///   而不是连接失败。
    static func identities() throws -> [SSHAgentIdentity] {
        let payload = try request(Data([SSHAgentMessage.requestIdentities]))
        var reader = SSHWireReader(data: payload)
        guard let type = reader.readByte() else {
            throw SSHAgentError.protocolError("响应为空")
        }
        switch type {
        case SSHAgentMessage.identitiesAnswer:
            guard let count = reader.readUInt32() else {
                throw SSHAgentError.protocolError("身份数量缺失")
            }
            // 上限保护：畸形响应不应导致巨量分配。
            guard count <= 4096 else {
                throw SSHAgentError.protocolError("身份数量异常（\(count)）")
            }
            var identities: [SSHAgentIdentity] = []
            identities.reserveCapacity(Int(count))
            for _ in 0..<count {
                guard let blob = reader.readString(), let comment = reader.readString() else {
                    throw SSHAgentError.protocolError("身份条目编码非法")
                }
                identities.append(SSHAgentIdentity(
                    blob: blob,
                    comment: String(decoding: comment, as: UTF8.self)
                ))
            }
            return identities
        case SSHAgentMessage.failure:
            throw SSHAgentError.agentRejected
        default:
            throw SSHAgentError.protocolError("未预期的消息类型 \(type)")
        }
    }

    /// 请求 agent 对 `data` 签名。
    /// - Parameter identityBlob: 目标身份的完整 blob（agent 用它定位私钥）。
    static func sign(identityBlob: Data, data: Data) throws -> SSHAgentSignature {
        var request = Data([SSHAgentMessage.signRequest])
        request.append(SSHWireString.string(identityBlob))
        request.append(SSHWireString.string(data))
        // flags = 0：不要求 RSA SHA-2，也不使用 agent 侧的限制选项。
        request.append(SSHWireString.uint32(0))

        let payload = try self.request(request)
        var reader = SSHWireReader(data: payload)
        guard let type = reader.readByte() else {
            throw SSHAgentError.protocolError("响应为空")
        }
        switch type {
        case SSHAgentMessage.signResponse:
            guard let blob = reader.readString() else {
                throw SSHAgentError.protocolError("签名负载缺失")
            }
            let parsed = SSHWireString.readString(from: blob)
            guard let algorithm = parsed.value.flatMap({ String(data: $0, encoding: .utf8) }),
                  let inner = parsed.rest, !inner.isEmpty else {
                throw SSHAgentError.protocolError("签名 blob 编码非法")
            }
            return SSHAgentSignature(algorithm: algorithm, bytes: inner)
        case SSHAgentMessage.failure:
            throw SSHAgentError.agentRejected
        default:
            throw SSHAgentError.protocolError("未预期的消息类型 \(type)")
        }
    }

    // MARK: - 传输

    /// 发送一条消息并返回响应负载（含首字节类型）。
    private static func request(_ body: Data) throws -> Data {
        let fd = try connect()
        defer { close(fd) }

        var frame = SSHWireString.uint32(UInt32(body.count))
        frame.append(body)
        try write(fd, frame)

        let header = try read(fd, 4)
        guard header.count == 4 else {
            throw SSHAgentError.ioFailed("响应长度缺失")
        }
        let length = header.withUnsafeBytes { raw -> UInt32 in
            raw.loadUnaligned(as: UInt32.self).bigEndian
        }
        // agent 消息上限：签名/身份列表都远小于此；更大的响应视为协议异常。
        guard length > 0, length <= 1 << 20 else {
            throw SSHAgentError.protocolError("响应长度异常（\(length)）")
        }
        return try read(fd, Int(length))
    }

    private static func connect() throws -> Int32 {
        guard let path = socketPath() else { throw SSHAgentError.socketUnavailable }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < capacity else {
            throw SSHAgentError.connectFailed("SSH_AUTH_SOCK 路径过长")
        }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { destination in
                for (index, byte) in pathBytes.enumerated() {
                    destination[index] = CChar(bitPattern: byte)
                }
                destination[pathBytes.count] = 0
            }
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw SSHAgentError.connectFailed(String(cString: strerror(errno)))
        }

        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        let timeoutSize = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, timeoutSize)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, timeoutSize)

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            close(fd)
            throw SSHAgentError.connectFailed(String(cString: strerror(code)))
        }
        return fd
    }

    private static func write(_ fd: Int32, _ data: Data) throws {
        var offset = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw SSHAgentError.ioFailed(String(cString: strerror(errno)))
                }
                offset += written
            }
        }
    }

    private static func read(_ fd: Int32, _ count: Int) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let readCount = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: offset), count - offset)
            }
            if readCount < 0 {
                if errno == EINTR { continue }
                throw SSHAgentError.ioFailed(String(cString: strerror(errno)))
            }
            if readCount == 0 {
                throw SSHAgentError.ioFailed("ssh-agent 提前关闭连接")
            }
            offset += readCount
        }
        return Data(buffer)
    }
}

// MARK: - 协议常量

enum SSHAgentMessage {
    static let failure: UInt8 = 5
    static let requestIdentities: UInt8 = 11
    static let identitiesAnswer: UInt8 = 12
    static let signRequest: UInt8 = 13
    static let signResponse: UInt8 = 14
}

// MARK: - SSH wire 编解码（仅本文件与自定义密钥类型使用）

/// RFC 4251 §5 风格的最小 wire 编解码。
enum SSHWireString {

    static func uint32(_ value: UInt32) -> Data {
        var bigEndian = value.bigEndian
        return withUnsafeBytes(of: &bigEndian) { Data($0) }
    }

    /// `uint32 长度 + 字节`。
    static func string(_ value: Data) -> Data {
        var out = uint32(UInt32(value.count))
        out.append(value)
        return out
    }

    static func string(_ value: String) -> Data {
        string(Data(value.utf8))
    }

    /// 读取首段字符串：返回 (值, 剩余字节)。
    static func readString(from data: Data) -> (value: Data?, rest: Data?) {
        guard data.count >= 4 else { return (nil, nil) }
        let head = data.prefix(4)
        let length = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        let start = 4
        let end = start + Int(length)
        guard data.count >= end else { return (nil, nil) }
        return (data.subdata(in: start..<end), data.subdata(in: end..<data.count))
    }
}

/// 顺序读取器（越界即返回 nil，由调用方给出明确的协议错误）。
struct SSHWireReader {
    private let data: Data
    private var index: Int = 0

    init(data: Data) {
        self.data = data
    }

    mutating func readByte() -> UInt8? {
        guard index < data.count else { return nil }
        defer { index += 1 }
        return data[data.startIndex + index]
    }

    mutating func readUInt32() -> UInt32? {
        guard index + 4 <= data.count else { return nil }
        let value = data.withUnsafeBytes { raw -> UInt32 in
            raw.loadUnaligned(fromByteOffset: index, as: UInt32.self).bigEndian
        }
        index += 4
        return value
    }

    mutating func readString() -> Data? {
        guard let length = readUInt32() else { return nil }
        let count = Int(length)
        guard index + count <= data.count else { return nil }
        let start = data.startIndex + index
        index += count
        return data.subdata(in: start..<(start + count))
    }
}

// MARK: - 便捷构造

extension SSHAgentIdentity {
    /// 从 base64 blob 还原（身份选择结果持久化在 `ops_identity.agentIdentity`）。
    init?(base64: String) {
        guard let blob = Data(base64Encoded: base64), !blob.isEmpty else { return nil }
        guard !SSHAgentIdentity(blob: blob).algorithm.isEmpty else { return nil }
        self.init(blob: blob, comment: "")
    }

    var base64Blob: String { blob.base64EncodedString() }

    /// blob 首段字符串的 UTF-8 解码结果。
    static func algorithmName(in blob: Data) -> String? {
        guard let raw = SSHWireString.readString(from: blob).value else { return nil }
        return String(data: raw, encoding: .utf8)
    }
}
