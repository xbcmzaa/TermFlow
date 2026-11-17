import SwiftUI

/// AI 对话历史 Popover（原生浮层，不新增独立页面）
/// 标题 + 最近活动时间，按 updatedAt 倒序；支持单条删除与管理菜单中的“删除全部历史”。
struct AIConversationHistoryPopover: View {

    @ObservedObject var store: AIAssistantStore
    var onClose: () -> Void

    @State private var showDeleteAllConfirm = false

    /// 空对话不进入历史（D2：首条消息后才持久化）
    private var items: [AIAssistantStore.Conversation] {
        store.historyConversations
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(TermFlowPalette.divider)
            content
            Divider().overlay(TermFlowPalette.divider)
            footer
        }
        .frame(width: 300, height: 356)
        .background(TermFlowPalette.panelBackground)
        .alert("删除全部历史？", isPresented: $showDeleteAllConfirm) {
            Button("取消", role: .cancel) {}
            Button("删除全部", role: .destructive) {
                store.deleteAllConversations()
            }
        } message: {
            Text("将删除全部历史对话及消息，且无法恢复。")
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("对话历史")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer(minLength: 4)
            Menu {
                Button("清空当前对话") {
                    store.clearActiveConversation()
                }
                .disabled(store.activeConversation?.messages.isEmpty != false)
                Divider()
                Button("删除全部历史…", role: .destructive) {
                    showDeleteAllConfirm = true
                }
                .disabled(items.isEmpty)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 20)
            .help("管理历史")
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(TermFlowPalette.panelSubBackground)
    }

    @ViewBuilder
    private var content: some View {
        if items.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "clock")
                    .font(.system(size: 18, weight: .light))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text("暂无历史对话")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(items) { conversation in
                        AIConversationHistoryRow(
                            conversation: conversation,
                            isActive: conversation.id == store.activeConversationID,
                            isGenerating: store.isGenerating(in: conversation.id),
                            onSelect: {
                                store.selectConversation(conversation.id)
                                onClose()
                            },
                            onDelete: {
                                store.deleteConversation(conversation.id)
                            }
                        )
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var footer: some View {
        Button {
            store.newConversation()
            onClose()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .medium))
                Text("新建对话")
                    .font(.system(size: 10, weight: .medium))
                Spacer(minLength: 0)
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }
}

private struct AIConversationHistoryRow: View {

    let conversation: AIAssistantStore.Conversation
    let isActive: Bool
    let isGenerating: Bool
    let onSelect: () -> Void
    let onDelete: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: isActive ? "checkmark.circle.fill" : "clock")
                .font(.system(size: 10))
                .foregroundStyle(isActive ? TermFlowPalette.accent : TermFlowPalette.textTertiary)

            VStack(alignment: .leading, spacing: 1) {
                Text(conversation.title)
                    .font(.system(size: 10.5, weight: isActive ? .medium : .regular))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Text(Self.relativeTime(conversation.updatedAt))
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    if isGenerating {
                        Text("生成中")
                            .font(.system(size: 8))
                            .foregroundStyle(TermFlowPalette.statusWarn)
                    }
                }
            }

            Spacer(minLength: 4)

            if hovering || isActive {
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(TermFlowPalette.statusError.opacity(hovering ? 0.9 : 0.45))
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help("删除对话")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isActive
                      ? TermFlowPalette.accent.opacity(0.12)
                      : (hovering ? TermFlowPalette.cardBackground : Color.clear))
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("删除对话", role: .destructive, action: onDelete)
        }
    }

    private static func relativeTime(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
