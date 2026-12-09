import Testing
import Foundation
@testable import TermFlow

/// TF-NETCATTY-RDP-QUALITY-01：工具栏分档与遥测文案的纯逻辑测试。
/// 渲染/帧调度与真实 RDP 链路需要真机 Windows 服务器，见交付文档的未验证项。
@Suite struct RDPQualityTests {

    @Test func 工具栏宽度分档阈值() {
        #expect(RDPToolbarLayout.density(for: 619) == .narrow)
        #expect(RDPToolbarLayout.density(for: 620) == .compact)
        #expect(RDPToolbarLayout.density(for: 899) == .compact)
        #expect(RDPToolbarLayout.density(for: 900) == .wide)
    }

    @Test func 测不到的遥测显示N_A而不是零() {
        #expect(RDPToolbarLayout.rttLabel(nil) == "N/A")
        #expect(RDPToolbarLayout.rateLabel(nil) == "N/A")
        #expect(RDPToolbarLayout.byteLabel(nil) == "N/A")
        let label = RDPToolbarLayout.compactTelemetryLabel(rttMs: nil, fps: 0)
        #expect(label.contains("RTT N/A"))
        #expect(label.contains("0fps"))
    }

    @Test func 遥测文案使用真实数值() {
        #expect(RDPToolbarLayout.rttLabel(18) == "18 ms")
        #expect(RDPToolbarLayout.fpsLabel(59.6) == "60 fps")
        #expect(RDPToolbarLayout.rateLabel(2048) == "2.0 KB/s")
        #expect(RDPToolbarLayout.byteLabel(1_048_576) == "1.0 MB")
        #expect(RDPToolbarLayout.compactTelemetryLabel(rttMs: 12, fps: 60).contains("12ms"))
    }

    @Test func 帧耗时无样本时显示N_A() {
        #expect(RDPToolbarLayout.msLabel(nil) == "N/A")
        #expect(RDPToolbarLayout.msLabel(.infinity) == "N/A")
        #expect(RDPToolbarLayout.msLabel(12.34) == "12.3 ms")
    }

    @Test func 组合键后重放物理修饰键不改变内部状态() {
        var state = RDPModifierState()
        _ = state.sync(pressed: [.control, .shift], mode: .windowsPhysical)
        let reasserted = state.reassert()
        #expect(reasserted.allSatisfy { $0.down }, "只重发按下，不发送释放")
        #expect(Set(reasserted.map(\.scancode))
                == [RDPKeymap.Scancode(0x1D), RDPKeymap.Scancode(0x2A)])
        // 重复重放是幂等的：不会制造新的集合项，也不会清空
        #expect(state.reassert() == reasserted)
        #expect(state.releaseAll().count == 2)
    }
}
