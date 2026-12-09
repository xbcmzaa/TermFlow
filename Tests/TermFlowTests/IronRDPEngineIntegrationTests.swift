import Foundation
import CoreGraphics
import Testing
@testable import TermFlow

/// IronRDP 运行前置：Rust 动态库产物存在时才执行本套件。
/// 产物缺失时 Package.swift 本会拒绝构建；此门控用于在已构建但产物被清理的环境中显式跳过。
enum IronRDPTestPrereqs {
    static var artifactsPresent: Bool {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()   // 文件名
        root.deleteLastPathComponent()   // TermFlowTests
        root.deleteLastPathComponent()   // Tests
        return FileManager.default.fileExists(
            atPath: root.appendingPathComponent("Rust/termflow-rdp/build/libtermflow_rdp.dylib").path)
    }
}

/// IronRDP 正式会话入口：不访问网络；验证无指纹明确失败、失败原因可见、
/// 未实现能力如实为空。
@MainActor
@Suite("IronRDP 正式会话入口", .enabled(if: IronRDPTestPrereqs.artifactsPresent))
struct IronRDPEngineIntegrationTests {
    @Test("无指纹：明确失败，不回退")
    func explicitIronEntryFailsWithoutFingerprint() async throws {
        var config = SessionConfig()
        config.name = "iron-entry"
        config.host = "127.0.0.1"
        config.port = 3389
        config.proto = .rdp

        let session = RDPNativeSession(
            config: config,
            username: "tester",
            domain: nil,
            password: "pw-placeholder",
            fingerprint: nil,
            initialSize: CGSize(width: 800, height: 600)
        )

        #expect(session.engine.backendName == "IronRDP")
        for _ in 0..<100 where !session.isTerminalState {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(session.phase != .connecting)
        #expect(session.isTerminalState)
        if case .failed(let message) = session.phase {
            #expect(message.contains("指纹"))
        } else {
            Issue.record("无指纹应明确失败，实际 \(session.phase)")
        }
        #expect(session.engine.connectLog.contains { $0.text.contains("指纹") })

        // 未提供驱动器时能力位必须如实为空/不可用，不能伪装。
        #expect(session.engine.audioState == .waiting)
        #expect(session.engine.driveShares.isEmpty)
        #expect(session.engine.displayCapabilities == .unavailable)

        session.close()
        #expect(session.engine.isClosed)
    }
}
