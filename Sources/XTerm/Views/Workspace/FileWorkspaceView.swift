import SwiftUI

// MARK: - 左侧 File Workspace（V2.0 §3：常驻远程文件导航，非完整 SFTP）
// 顶部：标题/服务器/刷新/更多 → 面包屑（跟随终端 cwd）→ SFTP 入口 → 文件树
// Phase 3 接 OSC 7 真实目录跟随；Phase 4（v0.11.0）：「打开 SFTP 浏览器」在中央区
// 打开真实 SFTP 标签（起始目录自动取同配置终端 OSC 7 目录）；下树仍为演示数据

struct FileWorkspaceView: View {
    @ObservedObject var engine: MockDataEngine
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var appState: AppState
    /// 打开 SFTP 浏览器（活跃终端配置）；返回 false = 无可用会话
    var onOpenSFTP: () -> Bool

    @State private var expanded: Set<UUID> = []
    @State private var selectedNodeID: UUID?
    @State private var showHidden = false
    @State private var searchText = ""
    @State private var hint: String?

    /// 活跃真实终端会话（OSC 7 真实目录跟随；Phase 3）
    private var activeRealSession: TerminalSession? {
        appState.openTabs.compactMap { if case .terminal(let s) = $0 { return s } else { return nil } }
            .first { $0.id == context.activeServerID }
    }

    /// 面包屑跟随的终端：真实会话优先（OSC 7），否则 Mock 演示 shell
    private var followedTerminal: MockTerminalSession? {
        guard activeRealSession == nil else { return nil }
        let serverID = context.activeServerID ?? engine.servers.first?.id
        let candidates = engine.terminals.filter { $0.serverID == serverID }
        return candidates.first { $0.title == "shell 1" } ?? candidates.first
    }

    private var followedCWD: String {
        if let real = activeRealSession {
            return real.currentDirectory ?? "（等待远端 OSC 7 上报…）"
        }
        return followedTerminal?.cwd ?? "/home/user"
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            breadcrumb
            sftpEntry
            searchBar
            if let hint {
                hintBar(hint)
            }
            fileTree
        }
        .onAppear {
            // 默认展开 home / user（演示）
            for root in engine.fileRoots { expanded.insert(root.id) }
            if let user = rootChildren.first { expanded.insert(user.id) }
        }
    }

    // MARK: 头部

    private var header: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 1) {
                Text("文件")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                if let real = activeRealSession {
                    Text("\(real.config.username)@\(real.config.host)（OSC 7 目录跟随）")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                } else if let server = activeServer {
                    Text("\(server.username)@\(server.host)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
            }
            Spacer()
            Button {
                hint = "已刷新（下树为演示数据；真实目录在中央区 SFTP 浏览器刷新）"
                dismissHintSoon()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 26, height: 24)
            }
            .buttonStyle(.plain)
            .help("刷新")

            Menu {
                Toggle("显示隐藏文件", isOn: $showHidden)
                Button("固定面板") { hint = "面板已固定（Mock 演示）"; dismissHintSoon() }
                Divider()
                Button("折叠面板") { context.toggleLeftPanel() }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 26, height: 24)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .menuIndicator(.hidden)
            .help("更多")
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
    }

    private var activeServer: MockServer? {
        guard let id = context.activeServerID ?? engine.servers.first?.id else { return nil }
        return engine.servers.first { $0.id == id }
    }

    // MARK: 面包屑（目录跟随：始终显示终端上报的真实路径，树内不存在不伪造高亮）

    private var breadcrumb: some View {
        let segments = breadcrumbSegments
        return HStack(spacing: 2) {
            ForEach(Array(segments.enumerated()), id: \.offset) { index, seg in
                if index > 0 {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                Text(seg)
                    .font(.system(size: 11))
                    .foregroundStyle(index == segments.count - 1 ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if !cwdInTree {
                Image(systemName: "location.slash")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .help("当前目录不在文件树内（保留终端上报值，不伪造）")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(TermFlowPalette.panelSubBackground)
        .help("跟随终端工作目录（OSC 7 · Phase 3 接入）")
    }

    private var breadcrumbSegments: [String] {
        var segs: [String] = ["首页"]
        segs.append(contentsOf: followedCWD.split(separator: "/").map(String.init))
        if segs.count == 1 { segs.append("/") }
        return segs
    }

    /// cwd 是否落在当前 Mock 树内（/home/...）；真实会话目录始终视为“树外”（不伪造高亮）
    private var cwdInTree: Bool { activeRealSession == nil && followedCWD.hasPrefix("/home") }

    // MARK: SFTP 入口

    private var sftpEntry: some View {
        Button {
            if !onOpenSFTP() {
                hint = "先连接一台服务器（左侧「连接」面板），才能打开它的 SFTP 浏览器"
                dismissHintSoon()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "externaldrive.badge.timemachine")
                    .font(.system(size: 12))
                Text("打开 SFTP 浏览器")
                    .font(.system(size: 11, weight: .medium))
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(TermFlowPalette.accent)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(TermFlowPalette.panelSubBackground)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(TermFlowPalette.divider))
            .padding(.horizontal, 10)
        }
        .buttonStyle(.plain)
        .help("在中央区打开活跃服务器的 SFTP 文件管理（Phase 4）")
        .padding(.vertical, 8)
    }

    // MARK: 搜索 + 隐藏文件

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
            TextField("过滤文件", text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(TermFlowPalette.divider))
        .padding(.horizontal, 10)
    }

    // MARK: 文件树（真实会话时附说明条：远程真实树在 Phase 4 经 SFTP 接入）

    private var fileTree: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if activeRealSession != nil {
                    HStack(spacing: 5) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.statusInfo)
                        Text("路径已跟随真实终端（OSC 7）；远程文件经中央区「SFTP 浏览器」管理，下树为演示数据")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(TermFlowPalette.panelSubBackground.opacity(0.7))
                    .padding(.bottom, 4)
                }
                ForEach(filteredRoots) { node in
                    FileTreeRow(
                        node: node,
                        depth: 0,
                        expanded: $expanded,
                        selectedID: $selectedNodeID,
                        showHidden: showHidden,
                        searchText: searchText,
                        followedName: followedTerminalName,
                        onOpenSFTP: { _ = onOpenSFTP() },
                        onHint: { text in
                            hint = text
                            dismissHintSoon()
                        }
                    )
                }
            }
            .padding(.vertical, 4)
        }
    }

    /// 目录跟随高亮目标：cwd 最后一段名（如 user / web-app）
    private var followedTerminalName: String? {
        cwdInTree ? followedCWD.split(separator: "/").last.map(String.init) : nil
    }

    private var rootChildren: [MockFileNode] {
        engine.fileRoots.first?.children ?? []
    }

    private var filteredRoots: [MockFileNode] {
        if searchText.isEmpty { return engine.fileRoots }
        // 搜索态：平铺展示所有命中节点
        let flattened = engine.fileRoots.flatMap { Self.flatten($0) }
            .filter { $0.name.localizedStandardContains(searchText) }
        return flattened.map { node in
            var copy = node
            copy.children = nil
            return copy
        }
    }

    static func flatten(_ node: MockFileNode) -> [MockFileNode] {
        var result = [node]
        if let children = node.children {
            result += children.flatMap { flatten($0) }
        }
        return result
    }

    // MARK: 提示条

    private func hintBar(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 10))
            Text(text)
                .font(.system(size: 10))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .foregroundStyle(TermFlowPalette.textSecondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(TermFlowPalette.rowHover)
        .transition(.opacity)
    }

    private func dismissHintSoon() {
        Task {
            try? await Task.sleep(for: .seconds(4))
            withAnimation(.easeOut(duration: 0.3)) { hint = nil }
        }
    }
}

// MARK: - 文件树行（递归）

private struct FileTreeRow: View {
    let node: MockFileNode
    let depth: Int
    @Binding var expanded: Set<UUID>
    @Binding var selectedID: UUID?
    let showHidden: Bool
    let searchText: String
    /// 目录跟随高亮名（智能目录跟随演示）
    let followedName: String?
    /// 在中央区打开 SFTP 浏览器（真实会话）
    let onOpenSFTP: () -> Void
    let onHint: (String) -> Void
    @State private var hovering = false

    private var isExpanded: Bool { expanded.contains(node.id) }

    var body: some View {
        Group {
            if showHidden || !node.isHidden {
                VStack(spacing: 0) {
                    rowContent
                    if isExpanded && searchText.isEmpty {
                        ForEach(node.children ?? []) { child in
                            FileTreeRow(
                                node: child,
                                depth: depth + 1,
                                expanded: $expanded,
                                selectedID: $selectedID,
                                showHidden: showHidden,
                                searchText: searchText,
                                followedName: followedName,
                                onOpenSFTP: onOpenSFTP,
                                onHint: onHint
                            )
                        }
                    }
                }
            }
        }
    }

    private var rowContent: some View {
        let isSelected = selectedID == node.id
        let isFollowed = followedName == node.name
        return HStack(spacing: 4) {
            // 展开指示
            if node.isDirectory {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 10)
                    .contentShape(Rectangle())
                    .onTapGesture { toggleExpanded() }
            } else {
                Color.clear.frame(width: 10)
            }

            Image(systemName: node.kind.icon)
                .font(.system(size: 11))
                .foregroundStyle(iconColor)

            Text(node.name)
                .font(.system(size: 11))
                .foregroundStyle(node.isHidden ? TermFlowPalette.textTertiary : TermFlowPalette.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 0)

            if !node.isDirectory {
                Text(node.sizeText)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }

            // 智能目录跟随标记（终端 cd → 自动定位）
            if isFollowed {
                Image(systemName: "location.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.accent)
                    .help("终端当前目录")
            }
        }
        .padding(.leading, CGFloat(depth) * 12 + 8)
        .padding(.trailing, 8)
        .frame(height: 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBackground(isSelected: isSelected, isFollowed: isFollowed, isHovering: hovering))
        .contentShape(Rectangle())
        .onTapGesture { selectedID = node.id }
        .onTapGesture(count: 2) { handleOpen() }
        .onHover { hovering = $0 }
        .contextMenu { contextMenuItems }
    }

    private func rowBackground(isSelected: Bool, isFollowed: Bool, isHovering: Bool) -> Color {
        if isSelected { return TermFlowPalette.rowSelected }
        if isHovering { return TermFlowPalette.rowHover }
        if isFollowed { return TermFlowPalette.rowSelected.opacity(0.55) }
        return .clear
    }

    private var iconColor: Color {
        switch node.kind {
        case .folder: return TermFlowPalette.accent
        case .script: return TermFlowPalette.statusOK
        case .config: return TermFlowPalette.chartYellow
        case .log: return TermFlowPalette.textSecondary
        case .archive: return TermFlowPalette.chartPurple
        case .image: return TermFlowPalette.statusInfo
        case .code: return TermFlowPalette.chartBlue
        case .file: return TermFlowPalette.textSecondary
        }
    }

    private func toggleExpanded() {
        if isExpanded { expanded.remove(node.id) } else { expanded.insert(node.id) }
    }

    private func handleOpen() {
        selectedID = node.id
        if node.isDirectory {
            toggleExpanded()
        } else {
            onHint("远程编辑将在 Backend Phase 4 接入（下载→编辑→冲突检查→上传）")
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        if node.isDirectory {
            Button("在终端打开") { onHint("cd \(pathGuess())（真实 cd 经 OSC 7，Phase 3）") }
            Button("在 SFTP 中打开") { onOpenSFTP() }
            Divider()
        } else {
            Button("打开 / 远程编辑") { onHint("远程编辑在 Phase 4 接入") }
        }
        Button("下载") { onHint("真实文件在中央区 SFTP 浏览器选中后下载（目录递归）") }
        Button("复制路径") {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(pathGuess(), forType: .string)
            onHint("已复制路径（Mock）")
        }
        Divider()
        Button("重命名…") { onHint("真实重命名在中央区 SFTP 浏览器（右键菜单）") }
        Button("删除…", role: .destructive) { onHint("真实删除在中央区 SFTP 浏览器（右键菜单，需二次确认）") }
        Divider()
        Button("查看属性") { onHint("真实属性（权限/时间戳/大小）在中央区 SFTP 浏览器列表内展示") }
    }

    /// Mock 路径：/home/… 前缀 + 展开层级名（演示用）
    private func pathGuess() -> String {
        "/home/user/\(node.name)"
    }
}
