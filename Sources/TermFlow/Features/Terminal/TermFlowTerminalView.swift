import AppKit
import SwiftTerm

// MARK: - TermFlow 终端视图（语义交互层 / v0.17.0）
//
// 在 SwiftTerm TerminalView 基础上叠加：
// - 语义右键菜单：命中 IP/URL/路径/哈希/时间戳等识别片段时提供
//   「打开链接」「复制 IP/路径/链接…」等上下文操作；
//   识别范围与屏幕着色共用同一开关（TerminalSettings.enabledHighlightCategories）
// - 标准终端菜单：复制（有选区时）/ 粘贴 / 全选
// - URL 交互（悬停高亮 + 单击打开）由 RealTerminalSurface 设 linkHighlightMode 实现，
//   打开动作走 SwiftTerm 内置安全校验（http/https 放行，自定义 scheme 需确认）

final class TermFlowTerminalView: TerminalView {

    // MARK: - 命令补全（P2）：keyDown 分流点

    /// 本格的补全控制器（RealTerminalSurface 挂载时注入）
    var suggestionController: SuggestionController?

    /// 终端获得键盘焦点时回调（TF-WORKSPACE-MULTISESSION：多视图反向聚焦）。
    /// SwiftTerm 自己处理 mouseDown，祖先 SwiftUI TapGesture 收不到点击——
    /// 这里在 NSView 层捕获 mouseDown（becomeFirstResponder 在 SwiftTerm 里是
    /// public 非 open，无法覆写），通知 Workspace 更新 focusedViewID。
    var onFocusGained: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        onFocusGained?()
    }

    /// 补全弹窗激活时先给控制器消费（↑↓/Enter/Tab/Esc），其余全部透传 Shell。
    /// 控制器内部有 IME 合成 / 修饰键 / 光标位置守卫，不可靠场景一律返回 false 放行。
    override func keyDown(with event: NSEvent) {
        if let controller = suggestionController, controller.handleKeyDown(event) {
            return
        }
        super.keyDown(with: event)
    }

    // MARK: - 右键菜单入口

    override func menu(for event: NSEvent) -> NSMenu? {
        buildContextMenu(at: convert(event.locationInWindow, from: nil),
                         enabled: TerminalSettings.shared.enabledHighlightCategories)
    }

    /// 构建右键菜单（独立出来便于测试，无需合成 NSEvent；开关由调用方注入）。
    func buildContextMenu(at point: CGPoint, enabled: Set<HighlightCategory>) -> NSMenu {
        let menu = NSMenu(title: "TermFlowTerminal")

        if !enabled.isEmpty,
           let hit = termFlowHitTest(at: point),
           let fragment = semanticFragment(at: hit, enabled: enabled) {
            appendSemanticItems(to: menu, fragment: fragment)
            menu.addItem(.separator())
        }

        // 标准终端菜单
        if let selection = getSelection(), !selection.isEmpty {
            let copy = NSMenuItem(title: "复制", action: #selector(copy(_:)), keyEquivalent: "")
            copy.target = self
            menu.addItem(copy)
        }
        let paste = NSMenuItem(title: "粘贴", action: #selector(paste(_:)), keyEquivalent: "")
        paste.target = self
        menu.addItem(paste)
        let selectAll = NSMenuItem(title: "全选", action: #selector(selectAll(_:)), keyEquivalent: "")
        selectAll.target = self
        menu.addItem(selectAll)

        return menu
    }

    // MARK: - 语义命中

    struct SemanticFragment {
        let category: HighlightCategory
        let text: String
    }

    /// 命中测试 + 识别引擎：返回 point 位置所在的语义片段，未命中返回 nil。
    private func semanticFragment(at hit: TermFlowHit, enabled: Set<HighlightCategory>) -> SemanticFragment? {
        let spans = SemanticHighlighter.spans(in: hit.lineText, enabled: enabled)
        guard let span = spans.first(where: { NSLocationInRange(hit.utf16Offset, $0.range) }) else {
            return nil
        }
        let ns = hit.lineText as NSString
        guard NSMaxRange(span.range) <= ns.length else { return nil }
        let text = ns.substring(with: span.range)
        guard !text.isEmpty else { return nil }
        return SemanticFragment(category: span.category, text: text)
    }

    // MARK: - 菜单项构建

    private func appendSemanticItems(to menu: NSMenu, fragment: SemanticFragment) {
        switch fragment.category {
        case .url:
            if URL(string: fragment.text)?.scheme != nil {
                let open = NSMenuItem(title: "打开链接", action: #selector(openSemanticLink(_:)),
                                      keyEquivalent: "")
                open.target = self
                open.representedObject = fragment.text
                open.toolTip = fragment.text
                menu.addItem(open)
            }
            appendCopyItem(to: menu, label: "复制链接", value: fragment.text)
        case .ip:
            appendCopyItem(to: menu, label: "复制 IP", value: fragment.text)
        case .path:
            appendCopyItem(to: menu, label: "复制路径", value: fragment.text)
        case .hash:
            appendCopyItem(to: menu, label: "复制哈希", value: fragment.text)
        case .timestamp:
            appendCopyItem(to: menu, label: "复制时间戳", value: fragment.text)
        case .error, .warning, .success:
            appendCopyItem(to: menu, label: "复制关键词", value: fragment.text)
        }
    }

    private func appendCopyItem(to menu: NSMenu, label: String, value: String) {
        let item = NSMenuItem(title: "\(label) \(Self.abbreviated(value))",
                              action: #selector(copySemanticFragment(_:)),
                              keyEquivalent: "")
        item.target = self
        item.representedObject = value
        item.toolTip = value
        menu.addItem(item)
    }

    /// 菜单标题里的片段缩写（超长截断，完整内容在 toolTip 与复制动作里）
    private static func abbreviated(_ text: String) -> String {
        guard text.count > 32 else { return "\"\(text)\"" }
        let head = text.prefix(29)
        return "\"\(head)…\""
    }

    // MARK: - 动作

    @objc private func copySemanticFragment(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }

    @objc private func openSemanticLink(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String,
              let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }
        // 语义识别的 URL 只可能是 http/https（识别引擎正则限定），直接交系统打开
        NSWorkspace.shared.open(url)
    }
}
