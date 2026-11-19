import SwiftUI

// MARK: - 单栏搜索 / 排序控件（P8-A）
//
// 左右两栏各持一份 `FilePaneQuery`，这里的控件只改自己那份状态，
// 不做任何跨栏同步——这正是「两栏状态独立」的实现位置。

struct FilePaneQueryControls: View {
    @Binding var query: FilePaneQuery

    @FocusState private var searchFocused: Bool

    var body: some View {
        HStack(spacing: 3) {
            HStack(spacing: 3) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                TextField("筛选", text: $query.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 10))
                    .focused($searchFocused)
                    .frame(width: 72)
                if !query.searchText.isEmpty {
                    Button {
                        query.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                    .help("清空筛选")
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(
                RoundedRectangle(cornerRadius: 5).fill(TermFlowPalette.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(searchFocused ? TermFlowPalette.accent.opacity(0.5) : TermFlowPalette.divider,
                                  lineWidth: 0.5)
            )

            Menu {
                ForEach(FileSortKey.allCases, id: \.self) { key in
                    Button {
                        if query.sortKey == key {
                            query.ascending.toggle()
                        } else {
                            query.sortKey = key
                            query.ascending = true
                        }
                    } label: {
                        if query.sortKey == key {
                            Label("\(key.label)（\(query.ascending ? "升序" : "降序")）",
                                  systemImage: query.ascending ? "chevron.up" : "chevron.down")
                        } else {
                            Label(key.label, systemImage: key.icon)
                        }
                    }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 10))
                    .frame(width: TermFlowControlTokens.hitCompact, height: TermFlowControlTokens.hitCompact)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .menuIndicator(.hidden)
            .clickableCursor()
            .help("排序：\(query.sortKey.label) · \(query.ascending ? "升序" : "降序")")
        }
    }
}
