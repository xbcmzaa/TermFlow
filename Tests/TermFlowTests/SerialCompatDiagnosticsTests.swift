import Testing
import Foundation
import Darwin
@testable import TermFlow

// MARK: - 芯片识别（§3）

@Suite("串口芯片识别")
struct SerialChipIdentificationTests {

    @Test("PL2303：VID/PID 只能确认系列，必须标注无法区分版本")
    func pl2303Family() {
        let chip = SerialChipDatabase.identify(vid: 0x067B, pid: 0x2303,
                                               vendorName: nil, productName: "USB-Serial Controller")
        #expect(chip.vendor == .prolific)
        #expect(chip.isPL2303Family)
        #expect(chip.confidence == .family)
        #expect(chip.modelName == "PL2303 系列")
        #expect(chip.detail?.contains("HXA") == true)
    }

    @Test("不允许用产品名猜芯片：名称像 PL2303 但 VID/PID 未知 → 无法确定")
    func nameIsNotEvidence() {
        let chip = SerialChipDatabase.identify(vid: 0x1234, pid: 0x5678,
                                               vendorName: "Prolific", productName: "PL2303 USB-to-Serial")
        #expect(chip.vendor == .unknown)
        #expect(chip.confidence == .unknown)
        #expect(!chip.isPL2303Family)
    }

    @Test("FTDI / CP210x / CH340 识别表")
    func knownChips() {
        let ftdi = SerialChipDatabase.identify(vid: 0x0403, pid: 0x6001, vendorName: nil, productName: nil)
        #expect(ftdi.vendor == .ftdi)
        #expect(ftdi.modelName == "FT232R")
        #expect(ftdi.confidence == .confirmed)

        let cp = SerialChipDatabase.identify(vid: 0x10C4, pid: 0xEA60, vendorName: nil, productName: nil)
        #expect(cp.vendor == .siliconLabs)
        #expect(cp.modelName == "CP210x")
        #expect(cp.confidence == .family)

        let ch = SerialChipDatabase.identify(vid: 0x1A86, pid: 0x7523, vendorName: nil, productName: nil)
        #expect(ch.vendor == .wch)
        #expect(ch.modelName == "CH340/CH341")

        let ch343 = SerialChipDatabase.identify(vid: 0x1A86, pid: 0x55D3, vendorName: nil, productName: nil)
        #expect(ch343.modelName == "CH343")
        #expect(ch343.confidence == .confirmed)
    }

    @Test("缺少 VID/PID 时明确 unknown，厂商名回退不冒充型号")
    func missingVIDPID() {
        let chip = SerialChipDatabase.identify(vid: nil, pid: nil, vendorName: nil, productName: nil)
        #expect(chip.vendor == .unknown)
        #expect(chip.modelName == nil)
        #expect(chip.detail != nil)
    }
}

// MARK: - 兼容性风险等级（§4.1）

@Suite("串口兼容性风险")
struct SerialCompatibilityRiskTests {

    private func chip(_ vid: Int?, _ pid: Int?) -> SerialChipIdentity {
        SerialChipDatabase.identify(vid: vid, pid: pid, vendorName: nil, productName: nil)
    }

    @Test("PL2303 未验证数据通信 → 兼容性风险（不判不可用）")
    func pl2303Unverified() {
        let assessment = SerialCompatibilityAssessor.assess(
            chip: chip(0x067B, 0x2303), nodeExists: true, linkState: .configured,
            rxBytes: 0, txBytes: 0)
        #expect(assessment.risk == .compatibilityRisk)
        #expect(assessment.headline.contains("PL2303"))
        #expect(!assessment.detail.contains("驱动故障已确认"))
        #expect(assessment.actions.count >= 4)
    }

    @Test("收到字节后即使 PL2303 也判定正常（唯一可信证据）")
    func verifiedByRX() {
        let assessment = SerialCompatibilityAssessor.assess(
            chip: chip(0x067B, 0x2303), nodeExists: true, linkState: .receiving,
            rxBytes: 12, txBytes: 1)
        #expect(assessment.risk == .normal)
    }

    @Test("发送测试超时 → 通信异常")
    func suspectedFailure() {
        let assessment = SerialCompatibilityAssessor.assess(
            chip: chip(0x0403, 0x6001), nodeExists: true,
            linkState: .suspectedFailure(reason: "无回应"), rxBytes: 0, txBytes: 1)
        #expect(assessment.risk == .communicationFailure)
    }

    @Test("节点不存在 / 打开失败 → 设备异常")
    func unavailable() {
        let missing = SerialCompatibilityAssessor.assess(
            chip: chip(0x1A86, 0x7523), nodeExists: false, linkState: .disconnected,
            rxBytes: 0, txBytes: 0)
        #expect(missing.risk == .deviceUnavailable)

        let openFailure = SerialCompatibilityAssessor.assess(
            chip: chip(0x1A86, 0x7523), nodeExists: true, linkState: .error("权限不足"),
            rxBytes: 0, txBytes: 0)
        #expect(openFailure.risk == .deviceUnavailable)
        #expect(openFailure.detail.contains("权限不足"))
    }

    @Test("未知芯片且无数据 → 未验证，而不是风险或故障")
    func unknownChip() {
        let assessment = SerialCompatibilityAssessor.assess(
            chip: chip(nil, nil), nodeExists: true, linkState: .configured,
            rxBytes: 0, txBytes: 0)
        #expect(assessment.risk == .unverified)
    }
}

// MARK: - 链路状态与零接收（§5）

@Suite("串口链路状态")
struct SerialLinkStateTests {

    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    private func connected(at now: Date,
                           rx: Int = 0, tx: Int = 0,
                           lastRx: Date? = nil, lastTx: Date? = nil,
                           awaiting: Date? = nil,
                           observation: TimeInterval = 15,
                           timeout: TimeInterval = 5) -> SerialLinkInput {
        SerialLinkInput(phase: .connected,
                        openedAt: now.addingTimeInterval(-60),
                        configuredAt: now,
                        lastReceiveAt: lastRx,
                        lastTransmitAt: lastTx,
                        receivedBytes: rx,
                        transmittedBytes: tx,
                        awaitingResponseSince: awaiting,
                        observationSeconds: observation,
                        responseTimeoutSeconds: timeout)
    }

    @Test("阶段映射：未连接 / 打开中 / 已打开 / 错误")
    func phaseMapping() {
        var idle = SerialLinkInput()
        idle.phase = .idle
        #expect(SerialLinkDiagnostics.resolve(idle, now: base) == .disconnected)

        var connecting = SerialLinkInput()
        connecting.phase = .connecting
        #expect(SerialLinkDiagnostics.resolve(connecting, now: base) == .opening)

        connecting.openedAt = base
        #expect(SerialLinkDiagnostics.resolve(connecting, now: base) == .opened)

        var failed = SerialLinkInput()
        failed.phase = .failed("permission denied")
        #expect(SerialLinkDiagnostics.resolve(failed, now: base) == .error("permission denied"))
    }

    @Test("已连接无收发 → 已配置；有近期收发 → 接收中/发送中；其后 → 空闲")
    func activityStates() {
        #expect(SerialLinkDiagnostics.resolve(connected(at: base), now: base) == .configured)

        let receiving = connected(at: base, rx: 3, lastRx: base.addingTimeInterval(-0.3))
        #expect(SerialLinkDiagnostics.resolve(receiving, now: base) == .receiving)

        let transmitting = connected(at: base, tx: 3, lastTx: base.addingTimeInterval(-0.3))
        #expect(SerialLinkDiagnostics.resolve(transmitting, now: base) == .transmitting)

        let idle = connected(at: base, rx: 3, tx: 3,
                             lastRx: base.addingTimeInterval(-30),
                             lastTx: base.addingTimeInterval(-30))
        #expect(SerialLinkDiagnostics.resolve(idle, now: base) == .idle)
    }

    @Test("只有明确发送测试超时无回应才判疑似异常；收到字节立即恢复")
    func awaitingResponse() {
        let pending = connected(at: base, tx: 1, lastTx: base.addingTimeInterval(-1),
                                awaiting: base.addingTimeInterval(-6), timeout: 5)
        switch SerialLinkDiagnostics.resolve(pending, now: base) {
        case .suspectedFailure: break
        default: Issue.record("发送测试超时应进入疑似通信异常")
        }

        let answered = connected(at: base, rx: 2, tx: 1,
                                 lastRx: base.addingTimeInterval(-0.2),
                                 lastTx: base.addingTimeInterval(-1),
                                 awaiting: base.addingTimeInterval(-6), timeout: 5)
        #expect(SerialLinkDiagnostics.resolve(answered, now: base) == .receiving)

        let withinTimeout = connected(at: base, tx: 1, lastTx: base.addingTimeInterval(-1),
                                      awaiting: base.addingTimeInterval(-1), timeout: 5)
        #expect(SerialLinkDiagnostics.resolve(withinTimeout, now: base) == .transmitting)
    }

    @Test("观察窗口：连接后静默超过阈值才提醒，RX 有字节后不再提醒")
    func zeroReceiveObservation() {
        let settings = SerialDiagnosticsSettings(enabled: true, observationSeconds: 15, responseTimeoutSeconds: 5)
        let quiet = connected(at: base.addingTimeInterval(-20))
        #expect(SerialLinkDiagnostics.noActivityElapsed(quiet, now: base) == 20)
        #expect(SerialLinkDiagnostics.shouldWarnNoActivity(quiet, settings: settings, now: base))

        let tooEarly = connected(at: base.addingTimeInterval(-5))
        #expect(!SerialLinkDiagnostics.shouldWarnNoActivity(tooEarly, settings: settings, now: base))

        let hasData = connected(at: base.addingTimeInterval(-20), rx: 1,
                                lastRx: base.addingTimeInterval(-19))
        #expect(!SerialLinkDiagnostics.shouldWarnNoActivity(hasData, settings: settings, now: base))

        let disabled = SerialDiagnosticsSettings(enabled: false, observationSeconds: 15, responseTimeoutSeconds: 5)
        #expect(!SerialLinkDiagnostics.shouldWarnNoActivity(quiet, settings: disabled, now: base))
    }

    @Test("RX 长期为 0 不能被解析成错误状态（不得自动断开）")
    func zeroRXIsNotFailure() {
        let quiet = connected(at: base.addingTimeInterval(-3600))
        let state = SerialLinkDiagnostics.resolve(quiet, now: base)
        #expect(state == .configured)
        #expect(!state.isFailure)
    }
}

// MARK: - 诊断设置持久化

@Suite("串口诊断设置")
struct SerialDiagnosticsSettingsTests {

    @Test("默认值 / 非法值回退 / 保存后重载")
    func persistence() throws {
        let suite = "termflow.serial.diag.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let standard = SerialDiagnosticsSettings.load(from: defaults)
        #expect(standard == .standard)

        var custom = SerialDiagnosticsSettings.standard
        custom.enabled = false
        custom.observationSeconds = 30
        custom.responseTimeoutSeconds = 10
        custom.save(to: defaults)
        #expect(SerialDiagnosticsSettings.load(from: defaults) == custom)

        defaults.set(7.0, forKey: "termflow.serial.diagnostics.observationSeconds")
        #expect(SerialDiagnosticsSettings.load(from: defaults).observationSeconds == 15)
    }
}

// MARK: - 诊断报告（§7）

@Suite("串口诊断报告")
struct SerialDiagnosticReportTests {

    @Test("报告结构完整、序列号脱敏、不含通信内容字段")
    func reportShape() {
        let snapshot = SerialDeviceSnapshot(
            path: "/dev/cu.usbserial-110", nodeExists: true,
            vendorName: "Prolific", productName: "USB-Serial Controller",
            usbVID: 0x067B, usbPID: 0x2303, usbSerialNumber: "AB12345678CD",
            interfaceNumber: 0, driverClass: "AppleUSBPLCOM",
            driverBundleID: "com.apple.DriverKit-AppleUSBPLCOM",
            fetchedAt: Date(), failureReason: nil
        )
        let input = SerialLinkInput(phase: .connected,
                                    openedAt: Date(timeIntervalSince1970: 1_700_000_000),
                                    configuredAt: Date(timeIntervalSince1970: 1_700_000_010),
                                    receivedBytes: 0, transmittedBytes: 1)
        let chip = snapshot.chip
        let assessment = SerialCompatibilityAssessor.assess(
            chip: chip, nodeExists: true, linkState: .suspectedFailure(reason: "无回应"),
            rxBytes: 0, txBytes: 1)
        let settings = SerialDiagnosticsSettings.standard

        let text = SerialDiagnosticReport.render(
            device: snapshot, link: .suspectedFailure(reason: "无回应"), input: input,
            configuration: SerialLineConfiguration(baudRate: 115_200, dataBits: 8,
                                                   stopBits: 1, parity: "none", flowControl: "none"),
            assessment: assessment, settings: settings,
            now: Date(timeIntervalSince1970: 1_700_000_020),
            appVersion: "0.34.0", osVersion: "macOS 测试版")

        #expect(text.hasPrefix("TermFlow Serial Diagnostic Report"))
        for section in ["System:", "USB Device:", "Serial:", "Communication:", "Diagnosis:"] {
            #expect(text.contains(section), "缺少段落 \(section)")
        }
        #expect(text.contains("0x067B"))
        #expect(text.contains("0x2303"))
        #expect(text.contains("PL2303"))
        #expect(text.contains("Apple 系统 PL2303 驱动"))
        #expect(text.contains("115200"))
        #expect(text.contains("TX Bytes: 1"))
        #expect(text.contains("RX Bytes: 0"))
        #expect(!text.contains("AB12345678CD"), "序列号必须脱敏")
        #expect(text.contains("•"))
        #expect(!text.contains("payload"), "报告不应包含通信内容")
    }

    @Test("元数据缺失如实写入未知，不伪造驱动")
    func missingMetadata() {
        let snapshot = SerialDeviceSnapshot.unavailable(path: "/dev/cu.custom-01", nodeExists: true,
                                                        reason: "IOKit 未找到该节点")
        let chip = snapshot.chip
        let assessment = SerialCompatibilityAssessor.assess(
            chip: chip, nodeExists: true, linkState: .configured, rxBytes: 0, txBytes: 0)
        let text = SerialDiagnosticReport.render(
            device: snapshot, link: .configured, input: SerialLinkInput(),
            configuration: SerialLineConfiguration(baudRate: 9_600, dataBits: 8,
                                                   stopBits: 1, parity: "none", flowControl: "none"),
            assessment: assessment, settings: .standard,
            appVersion: "0.34.0", osVersion: "macOS 测试版")
        #expect(text.contains("- Driver: 未知"))
        #expect(text.contains("VID: 未知"))
        #expect(text.contains("IOKit 未找到该节点"))
    }
}

// MARK: - 设备检查（IOKit 只读）

@Suite("串口设备检查")
struct SerialDeviceInspectorTests {

    @Test("不存在路径：如实返回节点缺失，不抛错")
    func missingPath() {
        let snapshot = SerialDeviceInspector.inspect(path: "/dev/cu.termflow-missing-\(UUID().uuidString)")
        #expect(!snapshot.nodeExists)
        #expect(snapshot.failureReason != nil)
        #expect(snapshot.usbVID == nil)
        #expect(snapshot.chip.vendor == .unknown)
    }

    @Test("非串口节点：不崩溃，识别失败不伪造驱动")
    func nonSerialNode() {
        let snapshot = SerialDeviceInspector.inspect(path: "/dev/null")
        #expect(snapshot.nodeExists)
        #expect(snapshot.driverBundleID == nil)
        #expect(snapshot.driverDisplayName == nil)
    }

    @Test("本机真实 PL2303（存在时）：能读到 USB 标识与驱动绑定")
    func realDeviceIfPresent() {
        let path = "/dev/cu.usbserial-110"
        guard FileManager.default.fileExists(atPath: path) else { return }
        let snapshot = SerialDeviceInspector.inspect(path: path)
        #expect(snapshot.nodeExists)
        if snapshot.chip.vendor == .prolific {
            #expect(snapshot.chip.isPL2303Family)
            #expect(snapshot.driverBundleID != nil, "PL2303 应由系统驱动绑定并上报 bundle id")
        }
    }
}

// MARK: - PTY 数据链路（TX/RX 计数、应答超时、接收恢复）

@Suite("串口诊断数据链路")
@MainActor
struct SerialDiagnosticsLoopbackTests {

    @Test("PTY：发送计数、应答超时、收到字节后链路恢复正常")
    func ptyLinkLifecycle() async throws {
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
        try #require(session.phase == .connected)

        let settings = SerialDiagnosticsSettings(enabled: true, observationSeconds: 0.1,
                                                 responseTimeoutSeconds: 0.3)
        #expect(session.linkState(settings: settings) == .configured)

        // 发送测试：写入应计入 TX，超时后进入疑似通信异常
        session.sendProbe()
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(session.transmittedByteCount == 1, "应记录实际写入的 1 字节 CR")
        #expect(session.lastWriteFailure == nil)
        guard case .suspectedFailure = session.linkState(settings: settings) else {
            Issue.record("发送测试后无回应应判定疑似通信异常，实际 \(session.linkState(settings: settings))")
            return
        }

        // 设备回包：RX 计数增加、等待标记清除、状态恢复为接收中
        let payload = Array("ok\n".utf8)
        payload.withUnsafeBytes { pointer in
            _ = Darwin.write(master, pointer.baseAddress, payload.count)
        }
        for _ in 0..<100 where session.receivedByteCount == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(session.receivedByteCount == payload.count)
        #expect(session.awaitingResponseSince == nil)
        #expect(session.linkState(settings: settings) == .receiving)

        // RX 长期为 0 不得自动断开：断开只能由用户或设备侧事件触发
        #expect(session.phase == .connected)
        session.disconnect()
    }
}
