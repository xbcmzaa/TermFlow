import Foundation
import Testing
@testable import TermFlow

// MARK: - Phase A 事实等级投影测试
//
// 覆盖架构 §5.2 / §5.3（ADR-014 / ADR-017）：
//   - 四个维度的事实等级由 `CommandCenterContext` **纯计算投影**得出
//   - `unknown` 不得被当成 `observed` 或 `probed`
//   - `inferred` / `unknown` 不得用于确定性过滤

@Suite("事实等级投影")
struct CommandFactLevelsTests {

    private func context(sessionProtocol: SessionProtocol = .ssh,
                         environment: TargetEnvironment,
                         vendor: DeviceVendor,
                         shell: ShellType = .bash,
                         detection: DetectionSource,
                         cliMode: CLIMode = .privilegedView,
                         systemd: Bool = true) -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: sessionProtocol,
                             environment: environment,
                             vendor: vendor,
                             shell: shell,
                             sessionID: UUID(),
                             isConnected: true,
                             detectionSource: detection,
                             currentCLIMode: cliMode,
                             systemdAvailable: systemd)
    }

    @Test("手动指定：环境与厂商均为 observed")
    func manualDetectionIsObserved() {
        let levels = CommandFactLevels.project(from: context(environment: .linuxPosix,
                                                             vendor: .linux,
                                                             detection: .manual))
        #expect(levels.environment == .observed)
        #expect(levels.vendor == .observed)
    }

    @Test("SSH 自动识别：环境 probed，厂商 inferred（osName 推不出网络厂商）")
    func automaticDetectionLevels() {
        let levels = CommandFactLevels.project(from: context(environment: .linuxPosix,
                                                             vendor: .linux,
                                                             detection: .automatic))
        #expect(levels.environment == .probed)
        #expect(levels.vendor == .inferred,
                "osName 只能推出 Linux 主机，推不出网络设备厂商 → inferred")
        #expect(levels.vendor != .probed)
    }

    @Test("未能识别环境（generic.terminal）→ 环境 unknown")
    func genericTerminalIsUnknown() {
        let levels = CommandFactLevels.project(from: context(environment: .genericTerminal,
                                                             vendor: .unknown,
                                                             detection: .none))
        #expect(levels.environment == .unknown)
        #expect(levels.vendor == .unknown)
    }

    @Test("厂商未识别时，即使有探测信号也判 unknown（不得升格）")
    func unknownVendorStaysUnknown() {
        let levels = CommandFactLevels.project(from: context(environment: .linuxPosix,
                                                             vendor: .unknown,
                                                             detection: .automatic))
        #expect(levels.vendor == .unknown)
        #expect(levels.vendor != .probed)
        #expect(levels.vendor != .observed)
    }

    @Test("无识别来源（.none）不产生 observed / probed")
    func noDetectionIsUnknown() {
        let levels = CommandFactLevels.project(from: context(environment: .linuxPosix,
                                                             vendor: .linux,
                                                             detection: .none))
        #expect(levels.environment == .unknown)
        #expect(levels.vendor == .unknown)
    }

    @Test("shell / cliMode / systemd 恒为 unknown（双生产字段 + 无写入通道）")
    func doubleProducedFieldsAlwaysUnknown() {
        // 即便字段值看起来「明确」，事实等级仍是 unknown
        let levels = CommandFactLevels.project(from: context(environment: .linuxPosix,
                                                             vendor: .linux,
                                                             shell: .bash,
                                                             detection: .manual,
                                                             cliMode: .privilegedView,
                                                             systemd: true))
        #expect(levels.shell == .unknown, "commandShell 双生产者 → 来源不可辨")
        #expect(levels.cliMode == .unknown, "当前无写入通道")
        #expect(levels.systemd == .unknown, "commandInit 双生产者")
    }

    @Test("值 unknown 与等级 unknown 是两件事（不得混用）")
    func valueVersusLevel() {
        let knownShell = context(environment: .linuxPosix, vendor: .linux,
                                 shell: .bash, detection: .manual)
        let unknownShell = context(environment: .linuxPosix, vendor: .linux,
                                   shell: .unknown, detection: .manual)

        // 值不同，等级相同（都不可辨来源）
        #expect(knownShell.shell != unknownShell.shell)
        #expect(CommandFactLevels.project(from: knownShell).shell
                == CommandFactLevels.project(from: unknownShell).shell)
    }

    @Test("确定性过滤边界：仅 observed / probed 允许")
    func deterministicFilteringBoundary() {
        #expect(ContextFactLevel.observed.supportsDeterministicFiltering)
        #expect(ContextFactLevel.probed.supportsDeterministicFiltering)
        #expect(!ContextFactLevel.inferred.supportsDeterministicFiltering)
        #expect(!ContextFactLevel.unknown.supportsDeterministicFiltering)
    }

    @Test("投影结果可用于消费者自查（inferred 不作强制过滤）")
    func permitsDeterministicFilteringHelper() {
        let levels = CommandFactLevels.project(from: context(environment: .linuxPosix,
                                                             vendor: .linux,
                                                             detection: .automatic))
        #expect(levels.permitsDeterministicFiltering(\.environment))
        #expect(!levels.permitsDeterministicFiltering(\.vendor))
        #expect(!levels.permitsDeterministicFiltering(\.shell))
    }

    @Test("投影不新增存储：同一上下文两次投影结果相同")
    func projectionIsPure() {
        let ctx = context(environment: .huaweiVRP, vendor: .huawei, detection: .manual)
        #expect(CommandFactLevels.project(from: ctx) == CommandFactLevels.project(from: ctx))
    }
}
