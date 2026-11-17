import Testing
import Foundation
import Darwin
@testable import TermFlow

/// 串口路径控件改造回归：设备枚举契约 + 三态判定 + 配置兼容
@Suite("串口枚举与路径状态")
struct SerialPortEnumeratorTests {

    @Test("空路径与不存在路径 → .missing")
    func missingState() {
        #expect(SerialPortEnumerator.state(for: "") == .missing)
        #expect(SerialPortEnumerator.state(for: "   ") == .missing)
        #expect(SerialPortEnumerator.state(for: "/dev/cu.termflow-does-not-exist") == .missing)
        #expect(SerialPortEnumerator.state(for: "/dev/termflow-does-not-exist") == .missing)
        #expect(!SerialPortEnumerator.isAvailable("/dev/cu.termflow-does-not-exist"))
    }

    @Test("枚举只推荐 /dev/cu.*，路径唯一且显示名非空")
    func enumerateContract() {
        let devices = SerialPortEnumerator.enumerate()
        #expect(devices.allSatisfy { $0.path.hasPrefix("/dev/cu.") })
        #expect(devices.allSatisfy { !$0.path.hasPrefix("/dev/tty.") })
        #expect(Set(devices.map(\.path)).count == devices.count, "同一设备不应重复出现")
        #expect(devices.allSatisfy { !$0.displayName.isEmpty })
        #expect(devices.allSatisfy { $0.id == $0.path })
        // 兼容接口与 enumerate 同源同序
        #expect(SerialPortEnumerator.availablePorts() == devices.map(\.path))
    }

    @Test("元数据缺失时回退节点名，不猜测型号")
    func metadataHonesty() {
        for device in SerialPortEnumerator.enumerate() {
            if device.usbVID == nil && device.usbPID == nil {
                #expect(!device.isUSB, "无 VID/PID 不应标记为 USB 设备")
            }
            #expect(!device.displayName.isEmpty, "显示名至少回退为设备节点名")
        }
    }

    @Test("节点存在但非串口：不判定为未连接")
    func existingNodeIsNotMissing() {
        #expect(SerialPortEnumerator.state(for: "/dev/null") != .missing)
    }

    @Test("节点存在但打开失败 → .inaccessible")
    func inaccessibleState() {
        // 目录无法以 O_RDWR 打开，稳定复现「存在但不可访问」分支
        #expect(SerialPortEnumerator.state(for: "/dev") == .inaccessible)
    }

    @Test("符号链接路径可用（手动输入自定义路径不设限）")
    func symlinkPath() throws {
        let link = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-serial-link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/dev/null")
        defer { try? FileManager.default.removeItem(at: link) }
        #expect(SerialPortEnumerator.state(for: link.path) != .missing)
    }
}

/// 串口数据链路：PTY 上验证实际波特率确认与字节原样透传
@Suite("串口数据链路")
@MainActor
struct SerialSessionLoopbackTests {

    @Test("PTY：115200 生效并经驱动回读确认，字节不受编码改写")
    func ptyBaudAndBytes() async throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        var name = [CChar](repeating: 0, count: 256)
        let rc = openpty(&master, &slave, &name, nil, nil)
        try #require(rc == 0, "openpty 失败: \(String(cString: strerror(errno)))")
        defer {
            close(master)
            close(slave)
        }

        var config = SessionConfig()
        config.proto = .serial
        config.protoSettings.serialPath = String(cString: name)
        config.protoSettings.baudRate = 115_200
        config.protoSettings.flowControl = "none"

        let session = SerialSession(config: config)
        session.start()
        for _ in 0..<100 where session.phase != .connected {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try #require(session.phase == .connected, "PTY 未进入已连接状态")
        #expect(session.appliedBaudRate == 115_200, "驱动应确认 115200，避免静默沿用旧速率导致乱码")

        var received: [UInt8] = []
        session.attachOutputSink { received.append(contentsOf: $0) }
        let payload: [UInt8] = Array("hello 串口 115200\n".utf8)
        payload.withUnsafeBytes { pointer in
            _ = Darwin.write(master, pointer.baseAddress, payload.count)
        }
        for _ in 0..<100 where received.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(received == payload, "串口接收字节必须原样进入终端，不做编码转换")
        // v0.33.9：「已连接但空白」需要可自证——接收计数必须真实反映驱动读到的字节
        #expect(session.receivedByteCount == payload.count,
                "接收计数应与实际读入字节一致（当前 \(session.receivedByteCount) / \(payload.count)）")
        #expect(session.hasReceivedData)
        #expect(session.lastReceiveAt != nil)

        session.disconnect()
    }
}

/// 串口配置兼容性：类型不变、旧 JSON 可导入、复制/编辑保留路径
@Suite("串口配置兼容性")
@MainActor
struct SerialConfigCompatibilityTests {

    private struct Fixture {
        let dir: URL
        let dbPath: String
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-serial-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return Fixture(dir: dir, dbPath: dir.appendingPathComponent("test.sqlite").path)
    }

    private func teardown(_ f: Fixture) {
        try? FileManager.default.removeItem(at: f.dir)
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: f.dbPath + suffix)
        }
    }

    private func makeStore(_ f: Fixture) throws -> SessionStore {
        SessionStore(database: try AppDatabase.openDatabase(at: f.dbPath))
    }

    @Test("serialPath 编解码字符串类型不变且逐字保留")
    func jsonRoundTrip() throws {
        var config = SessionConfig()
        config.proto = .serial
        config.protoSettings.serialPath = "/dev/tty.usbserial-CUSTOM-01"
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(SessionConfig.self, from: data)
        #expect(decoded.protoSettings.serialPath == "/dev/tty.usbserial-CUSTOM-01")
        #expect(decoded.proto == .serial)
    }

    @Test("旧版 sessions.json（无 protoSettings）可导入，路径为空且不报错")
    func legacyJSONImport() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let raw = """
        [{"id":"11111111-1111-1111-1111-111111111111",
          "name":"老会话","host":"10.0.0.1","port":22,
          "username":"root","auth":"password"}]
        """
        try Data(raw.utf8).write(to: f.dir.appendingPathComponent("sessions.json"))

        let store = SessionStore(database: try AppDatabase.openDatabase(at: f.dbPath, legacyJSONDir: f.dir))
        #expect(store.sessions.count == 1)
        #expect(store.sessions.first?.proto == .ssh)
        #expect(store.sessions.first?.protoSettings.serialPath == "")
    }

    @Test("串口会话持久化、复制、编辑均保留原路径")
    func storeKeepsSerialPath() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let store = try makeStore(f)
        var config = SessionConfig()
        config.proto = .serial
        config.name = "机房串口"
        config.protoSettings.serialPath = "/dev/cu.usbserial-0001"
        store.upsert(config)

        let reloaded = try makeStore(f)
        #expect(reloaded.sessions.first?.protoSettings.serialPath == "/dev/cu.usbserial-0001")

        // 复制会话：新 ID，路径原样保留
        let copy = try #require(reloaded.duplicate(config.id))
        #expect(copy.id != config.id)
        #expect(copy.proto == .serial)
        #expect(copy.protoSettings.serialPath == "/dev/cu.usbserial-0001")

        // 编辑已保存会话（改名）：路径不丢失
        var edited = try #require(reloaded.sessions.first(where: { $0.id == config.id }))
        edited.name = "机房串口（改名）"
        reloaded.upsert(edited)
        let again = try makeStore(f)
        let saved = again.sessions.first(where: { $0.id == config.id })
        #expect(saved?.name == "机房串口（改名）")
        #expect(saved?.protoSettings.serialPath == "/dev/cu.usbserial-0001")
    }
}
