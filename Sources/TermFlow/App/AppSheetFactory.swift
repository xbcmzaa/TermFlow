import SwiftUI

/// App 级 Sheet 内容统一工厂（TermFlowApp 单一 sheet 入口专用）
///
/// v0.10.1 修正（用户实测"新建会话"必崩根因）：
/// TermFlowApp 中 `.sheet` 挂载点位于 `MainWorkspaceView.environmentObject(appState)` 修饰的
/// **外侧**，sheet 内容继承不到窗口根注入的 AppState——SessionEditorView 等读取
/// `@EnvironmentObject` 时 SwiftUI 以 `EnvironmentObject.error()` 断言直接崩溃
/// （EXC_BREAKPOINT / SIGTRAP，23:13 两次闪退日志实锤）。
///
/// 修复契约：**sheet 内容一律经本工厂构造，且工厂内对每个分支显式注入 appState**。
/// 回归护栏：SnapshotRenderTests 对工厂产物做离屏渲染——任一分支漏注入，
/// 渲染时会以同一断言使测试进程崩溃暴露，而非等到用户点击。
enum AppSheetFactory {

    @ViewBuilder
    static func content(_ sheet: ActiveSheet, appState: AppState) -> some View {
        switch sheet {
        case .editor(let model):
            SessionEditorView(model: model)
                .environmentObject(appState)   // 不可移除：见本文件头部说明
                .frame(minWidth: 600, minHeight: 700)
        case .credentials(let model):
            CredentialPromptView(model: model)
                .environmentObject(appState)
        case .hostKey(let model):
            HostKeyPromptView(model: model)
                .environmentObject(appState)
        }
    }
}
