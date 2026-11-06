import Darwin

/// 轻量 TCP 可达性探测（「测试连接」用）：
/// 只做 TCP 握手，不进行 SSH 认证——用于在保存前确认主机/端口可达，
/// 不接触密码与主机密钥，因此可在编辑器中安全调用。
enum TCPProbe {

    struct Result: Sendable {
        let reachable: Bool
        let message: String
    }

    /// 非阻塞 connect + poll 超时，避免 DNS/网络异常时界面长时间无响应
    static func probe(host: String, port: Int, timeoutMilliseconds: Int32 = 5000) -> Result {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var info: UnsafeMutablePointer<addrinfo>?
        let status = host.withCString { hostPointer in
            String(port).withCString { portPointer in
                getaddrinfo(hostPointer, portPointer, &hints, &info)
            }
        }
        guard status == 0, let first = info else {
            return Result(reachable: false, message: "无法解析主机：\(String(cString: gai_strerror(status)))")
        }
        defer { freeaddrinfo(info) }

        var lastError = "无法连接"
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let entry = cursor {
            let descriptor = socket(entry.pointee.ai_family, entry.pointee.ai_socktype, entry.pointee.ai_protocol)
            if descriptor >= 0 {
                let flags = fcntl(descriptor, F_GETFL, 0)
                _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)

                let connectResult = connect(descriptor, entry.pointee.ai_addr, entry.pointee.ai_addrlen)
                if connectResult == 0 {
                    close(descriptor)
                    return Result(reachable: true, message: "端口 \(port) 可达")
                }

                if errno == EINPROGRESS {
                    var event = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                    let pollResult = poll(&event, 1, timeoutMilliseconds)
                    if pollResult > 0 {
                        var socketError: Int32 = 0
                        var length = socklen_t(MemoryLayout<Int32>.size)
                        getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &socketError, &length)
                        if socketError == 0 {
                            close(descriptor)
                            return Result(reachable: true, message: "端口 \(port) 可达")
                        }
                        lastError = String(cString: strerror(socketError))
                    } else if pollResult == 0 {
                        lastError = "连接超时（\(timeoutMilliseconds / 1000) 秒）"
                    } else {
                        lastError = String(cString: strerror(errno))
                    }
                } else {
                    lastError = String(cString: strerror(errno))
                }
                close(descriptor)
            } else {
                lastError = String(cString: strerror(errno))
            }
            cursor = entry.pointee.ai_next
        }
        return Result(reachable: false, message: lastError)
    }
}