import Testing
import Darwin
@testable import TermFlow

/// 「测试连接」底层 TCP 探测的回归护栏：
/// 探针只做 TCP 握手（不发送凭据），必须能区分“端口在监听”与“端口关闭”。
@Suite(.serialized)
struct TCPProbeTests {

    @Test("监听中的端口探测为可达")
    func reachablePort() throws {
        let listener = try makeListener()
        defer { close(listener.descriptor) }

        let result = TCPProbe.probe(host: "127.0.0.1", port: listener.port, timeoutMilliseconds: 1000)
        #expect(result.reachable, "监听端口应判定可达（实际：\(result.message)）")
    }

    @Test("端口关闭时探测失败并给出原因")
    func closedPort() throws {
        let listener = try makeListener()
        let port = listener.port
        close(listener.descriptor)   // 立即释放，端口不再监听

        let result = TCPProbe.probe(host: "127.0.0.1", port: port, timeoutMilliseconds: 1000)
        #expect(!result.reachable, "关闭端口不应判定可达")
        #expect(!result.message.isEmpty)
    }

    // MARK: - 辅助

    private struct Listener {
        let descriptor: Int32
        let port: Int
    }

    /// 绑定 127.0.0.1 的随机空闲端口并开始监听
    private func makeListener() throws -> Listener {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #expect(descriptor >= 0, "socket 创建失败")
        guard descriptor >= 0 else { throw ProbeTestError.socket }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bindResult == 0, "bind 失败")
        guard bindResult == 0 else {
            close(descriptor)
            throw ProbeTestError.bind
        }

        #expect(listen(descriptor, 1) == 0, "listen 失败")

        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        guard nameResult == 0 else {
            close(descriptor)
            throw ProbeTestError.bind
        }

        return Listener(descriptor: descriptor, port: Int(UInt16(bigEndian: bound.sin_port)))
    }

    private enum ProbeTestError: Error {
        case socket
        case bind
    }
}