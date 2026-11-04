import SwiftUI

// MARK: - 底部快捷命令栏（V2.0 §4.8 / §7.6）
// Phase 2：chips 来自真实片段库（SQLite）；点击"填入当前激活终端，不自动回车"（§7.5）

struct QuickCommandsBar: View {
    @ObservedObject var engine: MockDataEngine
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var snippetStore: SnippetStore
    var onOpenSnippets: () -> Void

    /// 快捷栏最多展示条数（全部片段可在左栏"片段"面板管理）
    private let maxChips = 8

    private var quickSnippets: [Snippet] {
        Array(snippetStore.snippets.prefix(maxChips))
    }

    private var activeTerminalID: UUID? {
        if let id = context.activeTerminalID, engine.terminals.contains(where: { $0.id == id }) { return id }
        return engine.terminals.first(where: { t in
            t.serverID == (context.activeServerID ?? engine.servers.first?.id)
        })?.id ?? engine.terminals.first?.id
    }

    var body: some View {
        HStack(spacing: 0) {
            Label("快捷命令", systemImage: "bolt.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(TermFlowPalette.accent)
                .padding(.horizontal, 10)
                .help("片段库前 \(maxChips) 条；点击填入当前终端，回车后才执行")

            if quickSnippets.isEmpty {
                Text("还没有片段——点右侧按钮管理")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(quickSnippets) { snippet in
                            QuickChip(snippet: snippet) {
                                guard let id = activeTerminalID else { return }
                                engine.typeRaw(into: id, name: snippet.name, command: snippet.content)
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                }
            }

            Button(action: onOpenSnippets) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .help("管理片段（左栏片段面板：新建/编辑/删除）")
        }
        .frame(height: 36)
        .background(
            TermFlowPalette.panelSubBackground
                .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
        )
    }
}

private struct QuickChip: View {
    let snippet: Snippet
    let onTap: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 8))
                    .foregroundStyle(hovering ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                Text(snippet.name)
                    .font(.system(size: 11))
                    .lineLimit(1)
            }
            .foregroundStyle(hovering ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                Capsule().fill(hovering ? TermFlowPalette.rowSelected : TermFlowPalette.cardBackground)
            )
            .overlay(Capsule().strokeBorder(TermFlowPalette.divider, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("「\(snippet.content)」\n点击填入终端，回车后才执行")
    }
}
