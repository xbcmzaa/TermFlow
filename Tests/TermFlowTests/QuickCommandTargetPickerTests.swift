import Foundation
import Testing
@testable import TermFlow

// MARK: - 快捷命令填入目标选择（v0.37.0 验收修复回归测试）
//
// 覆盖任务书 §2.2 B「多会话与多分屏目标绑定」与 §2.2 C「无连接目标场景」：
// 目标必须与中央区实际显示的会话一致，禁止误填到上一个会话或其他窗口。

@Suite("快捷命令填入目标选择")
struct QuickCommandTargetPickerTests {

    @Test("多会话：工作区显示的会话优先于 App 激活标签（防误填到未显示会话）")
    func displayedSessionWinsOverActiveTab() {
        let shown = UUID()
        let active = UUID()
        let selection = QuickCommandTargetPicker.select(
            displayedSessionID: shown,
            displayedKind: .ssh,
            displayedConnected: true,
            fallbackSessionID: active,
            fallbackKind: .ssh,
            fallbackConnected: true)
        #expect(selection?.sessionID == shown,
                "一级标签单击只改 activeServerID，目标必须跟着显示的会话走")
        #expect(selection?.isSSH == true)
    }

    @Test("无连接目标：显示的是文件 / RDP / VNC → 不回落，明确无目标")
    func nonTerminalWorkspaceHasNoTarget() {
        let shown = UUID()
        let active = UUID()
        let selection = QuickCommandTargetPicker.select(
            displayedSessionID: shown,
            displayedKind: .other,
            displayedConnected: false,
            fallbackSessionID: active,
            fallbackKind: .ssh,
            fallbackConnected: true)
        #expect(selection == nil,
                "VNC / RDP / 文件工作区不得回落到别的终端会话")
    }

    @Test("无连接目标：显示的终端已断开 → 无目标")
    func disconnectedDisplayedSessionHasNoTarget() {
        let shown = UUID()
        let selection = QuickCommandTargetPicker.select(
            displayedSessionID: shown,
            displayedKind: .ssh,
            displayedConnected: false,
            fallbackSessionID: UUID(),
            fallbackKind: .ssh,
            fallbackConnected: true)
        #expect(selection == nil, "断开的会话不得作为填入目标")
    }

    @Test("未选中任何会话：回落到 App 激活标签（连接后自动聚焦的瞬时窗口）")
    func fallsBackToActiveTabWhenNothingDisplayed() {
        let active = UUID()
        let selection = QuickCommandTargetPicker.select(
            displayedSessionID: nil,
            displayedKind: nil,
            displayedConnected: false,
            fallbackSessionID: active,
            fallbackKind: .ssh,
            fallbackConnected: true)
        #expect(selection?.sessionID == active)
        #expect(selection?.isSSH == true)
    }

    @Test("Telnet / 串口：可填入但不分屏（isSSH = false）")
    func rawSessionIsFillableWithoutPane() {
        let telnet = UUID()
        let selection = QuickCommandTargetPicker.select(
            displayedSessionID: telnet,
            displayedKind: .raw,
            displayedConnected: true,
            fallbackSessionID: nil,
            fallbackKind: nil,
            fallbackConnected: false)
        #expect(selection?.sessionID == telnet)
        #expect(selection?.isSSH == false)
    }

    @Test("显示会话与激活标签类型不一致时，仍以显示会话为准")
    func displayedKindWinsEvenWhenTypesDiffer() {
        let shown = UUID()
        let selection = QuickCommandTargetPicker.select(
            displayedSessionID: shown,
            displayedKind: .raw,
            displayedConnected: true,
            fallbackSessionID: UUID(),
            fallbackKind: .ssh,
            fallbackConnected: true)
        #expect(selection?.sessionID == shown)
        #expect(selection?.isSSH == false)
    }
}
