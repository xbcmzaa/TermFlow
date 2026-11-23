import SwiftUI
import AppKit

// MARK: - 广播文件（v0.28.58）
// 两步向导：
//   1) 选择本地文件（复用 LocalBrowser 列目录）
//   2) 选择 SSH 服务器 + 统一目标目录，逐台通过 SFTP 上传
// 仅面向 SSH 会话（SFTP 依赖 SSH）；RDP/VNC/Telnet/串口不出现在目标列表。

// MARK: - 广播来源

/// 远程文件夹广播来源（右键「广播此文件夹」）
struct RemoteBroadcastSource: Identifiable {
    let session: SFTPSession
    let entry: RemoteEntry
    var id: String { entry.absolutePath }
}

struct FileBroadcastView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var store: SessionStore
    /// 远程文件夹来源；nil = 本地文件向导（默认入口）
    var remoteSource: RemoteBroadcastSource?
    @Environment(\.dismiss) private var dismiss

    init(appState: AppState, store: SessionStore, remoteSource: RemoteBroadcastSource? = nil) {
        _appState = ObservedObject(wrappedValue: appState)
        _store = ObservedObject(wrappedValue: store)
        self.remoteSource = remoteSource
        _step = State(initialValue: remoteSource == nil ? .pickFile : .pickServers)
    }

    private enum Step { case pickFile, pickServers }
    private enum ServerFilter: Hashable {
        case all
        case selected
        case group(String)
    }

    @StateObject private var local = LocalBrowser(
        startAt: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    )
    @StateObject private var runner = FileBroadcastRunner()

    @State private var step: Step
    @State private var selectedFile: LocalEntry?
    @State private var fileSearch = ""
    @State private var sortAscending = true

    @State private var uniformDirectory = "/tmp"
    @State private var serverSearch = ""
    @State private var filter: ServerFilter = .all
    @State private var selectedIDs: Set<UUID> = []
    @State private var directories: [UUID: String] = [:]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(TermFlowPalette.divider)
            if step == .pickFile {
                pickFileStep
            } else {
                pickServersStep
            }
        }
        .frame(width: 920, height: 620)
        .background(TermFlowPalette.windowBackground)
        .interactiveDismissDisabled(runner.isSending)
    }

    // MARK: 头部

    private var headerTitle: String {
        if remoteSource != nil { return "广播文件夹" }
        return step == .pickFile ? "广播文件" : "文件分发"
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: step == .pickFile ? "dot.radiowaves.left.and.right" : "paperplane")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(TermFlowPalette.accent)
            Text(headerTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer()
            TermFlowIconButton(systemImage: "xmark", help: "关闭") {
                if !runner.isSending { dismiss() }
            }
            .disabled(runner.isSending)
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(TermFlowPalette.panelSubBackground)
    }

    // MARK: 第一步：选择本地文件

    private var pickFileStep: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text(local.currentURL.path)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(TermFlowPalette.panelBackground)
            .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }

            HStack(spacing: 8) {
                iconButton("arrow.up", help: "上一级") { local.goUp() }
                iconButton("arrow.clockwise", help: "刷新") { local.refresh() }
                TermFlowSearchField("搜索当前目录", text: $fileSearch)

                Menu {
                    ForEach(LocalBrowser.quickLocations, id: \.0) { pair in
                        Button(pair.0) { local.list(pair.1) }
                    }
                } label: {
                    TermFlowMenuLabel(title: "位置")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .frame(width: 108)
                .clickableCursor()

                TermFlowSecondaryButton("按名称排列",
                                        systemImage: sortAscending ? "arrow.up" : "arrow.down") {
                    sortAscending.toggle()
                }
                .help("切换名称排序方向")
            }
            .padding(.horizontal, 12)
            .frame(height: 44)

            fileTableHeader
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visibleLocalEntries) { entry in
                        localRow(entry)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .background(TermFlowPalette.panelBackground)

            Divider().overlay(TermFlowPalette.divider)
            HStack(spacing: 10) {
                Text(selectedFile?.name ?? "未选择文件")
                    .font(.system(size: 10))
                    .foregroundStyle(selectedFile == nil ? TermFlowPalette.textTertiary : TermFlowPalette.textSecondary)
                    .lineLimit(1)
                Spacer()
                secondaryButton("关闭") { if !runner.isSending { dismiss() } }
                primaryButton("下一步 · 选择服务器", enabled: selectedFile != nil) {
                    if selectedFile != nil { step = .pickServers }
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 46)
        }
    }

    private var fileTableHeader: some View {
        HStack(spacing: 8) {
            Text("名称").frame(maxWidth: .infinity, alignment: .leading)
            Text("大小").frame(width: 90, alignment: .trailing)
            Text("修改时间").frame(width: 140, alignment: .trailing)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(TermFlowPalette.textTertiary)
        .padding(.horizontal, 16)
        .frame(height: 26)
    }

    private func localRow(_ entry: LocalEntry) -> some View {
        let isSelected = selectedFile?.url == entry.url
        return HStack(spacing: 8) {
            Image(systemName: entry.isDirectory ? "folder.fill" : "doc.fill")
                .font(.system(size: 12))
                .foregroundStyle(entry.isDirectory ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                .frame(width: 16)
            Text(entry.name)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(entry.sizeLabel)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 90, alignment: .trailing)
            Text(entry.modificationDate.map(Self.dateText) ?? "—")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 140, alignment: .trailing)
            if !entry.isDirectory {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.system(size: 12))
                    .foregroundStyle(isSelected ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                    .frame(width: 18)
            } else {
                Spacer().frame(width: 18)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .background(isSelected ? TermFlowPalette.rowSelected : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            if entry.isDirectory {
                local.enter(entry)
                fileSearch = ""
            } else {
                selectedFile = entry
            }
        }
        .clickableCursor()
    }

    private var visibleLocalEntries: [LocalEntry] {
        let base = local.entries.filter {
            fileSearch.isEmpty || $0.name.localizedCaseInsensitiveContains(fileSearch)
        }
        guard !sortAscending else { return base }
        let dirs = base.filter(\.isDirectory).reversed()
        let files = base.filter { !$0.isDirectory }.reversed()
        return Array(dirs) + files
    }

    // MARK: 第二步：选择服务器

    private var pickServersStep: some View {
        VStack(spacing: 0) {
            if let remote = remoteSource {
                HStack(spacing: 8) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(TermFlowPalette.accent)
                    Text(remote.entry.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Text(remote.entry.absolutePath)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .frame(height: 38)
            } else if let file = selectedFile {
                HStack(spacing: 8) {
                    Image(systemName: "doc.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(TermFlowPalette.accent)
                    Text(file.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Text(file.url.path)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .frame(height: 38)
            }

            HStack(spacing: 8) {
                Text("统一目录")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                // v0.28.105：与行内按钮同高（29pt）、同圆角，不再用系统细边输入框
                TextField("/tmp", text: $uniformDirectory)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .padding(.horizontal, 8)
                    .frame(height: 29)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(TermFlowPalette.cardBackground)
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(TermFlowPalette.divider)
                            )
                    )
                    .disabled(runner.isSending)
                TermFlowSecondaryButton("应用到已选") {
                    for id in selectedIDs {
                        directories[id] = uniformDirectory
                    }
                }
                .disabled(selectedIDs.isEmpty || runner.isSending)
            }
            .padding(.horizontal, 12)
            .frame(height: 44)

            HStack(spacing: 8) {
                TermFlowSearchField("搜索服务器、IP 或分组", text: $serverSearch, width: 300)
                Spacer()
                Text("\(sshServers.count) 台")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)

            HStack(spacing: 0) {
                serverSidebar
                Divider().overlay(TermFlowPalette.divider)
                serverTable
            }
            .frame(maxHeight: .infinity)

            Divider().overlay(TermFlowPalette.divider)
            HStack(spacing: 10) {
                Text(runner.isSending ? "正在分发…" : "已选 \(selectedIDs.count) 台")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                if runner.finished {
                    let done = runner.states.values.filter { $0 == .done }.count
                    let failed = runner.states.values.filter { if case .failed = $0 { return true }; return false }.count
                    Text("成功 \(done) · 失败 \(failed)")
                        .font(.system(size: 10))
                        .foregroundStyle(failed > 0 ? TermFlowPalette.statusError : TermFlowPalette.statusOK)
                }
                Spacer()
                if remoteSource == nil {
                    secondaryButton("上一步") {
                        if !runner.isSending {
                            runner.reset()
                            step = .pickFile
                        }
                    }
                    .disabled(runner.isSending)
                }
                secondaryButton(runner.finished ? "关闭" : "取消") {
                    if !runner.isSending { dismiss() }
                }
                .disabled(runner.isSending)
                primaryButton("分发", enabled: !selectedIDs.isEmpty && !runner.isSending && !runner.finished) {
                    startBroadcast()
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 46)
        }
    }

    private var serverSidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            sidebarRow("全部服务器", count: filteredBySearch(sshServers).count, filter: .all)
            sidebarRow("已选服务器", count: selectedIDs.count, filter: .selected)
            Divider().overlay(TermFlowPalette.divider).padding(.vertical, 6).padding(.horizontal, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(serverGroups, id: \.name) { group in
                        sidebarRow(group.name, count: group.items.count, filter: .group(group.name))
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(width: 180)
        .background(TermFlowPalette.panelSubBackground)
    }

    private func sidebarRow(_ title: String, count: Int, filter target: ServerFilter) -> some View {
        let active = filter == target
        return Button {
            filter = target
        } label: {
            HStack {
                Text(title)
                    .font(.system(size: 11))
                    .lineLimit(1)
                Spacer()
                Text("\(count)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .foregroundStyle(active ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6).fill(active ? TermFlowPalette.rowSelected : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickableCursor()
    }

    private var serverTable: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    let ids = Set(filteredServers.map(\.id))
                    if ids.isSubset(of: selectedIDs) {
                        selectedIDs.subtract(ids)
                    } else {
                        selectedIDs.formUnion(ids)
                    }
                } label: {
                    Image(systemName: allVisibleSelected ? "checkmark.square.fill" : "square")
                        .font(.system(size: 12))
                        .foregroundStyle(allVisibleSelected ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                }
                .buttonStyle(.plain).clickableCursor()
                .disabled(runner.isSending)

                Text("服务器").frame(maxWidth: .infinity, alignment: .leading)
                Text("保存目录").frame(width: 220, alignment: .leading)
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(TermFlowPalette.textTertiary)
            .padding(.horizontal, 12)
            .frame(height: 28)

            Divider().overlay(TermFlowPalette.divider)

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(filteredServers) { config in
                        serverRow(config)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
        }
        .background(TermFlowPalette.panelBackground)
    }

    private func serverRow(_ config: SessionConfig) -> some View {
        let selected = selectedIDs.contains(config.id)
        let state = runner.states[config.id]
        return HStack(spacing: 8) {
            Image(systemName: selected ? "checkmark.square.fill" : "square")
                .font(.system(size: 12))
                .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 1) {
                Text(config.displayName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Text(config.authSummary)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Group {
                if let state {
                    Text(state.label)
                        .foregroundStyle(state.isFailure ? TermFlowPalette.statusError
                                         : (state == .done ? TermFlowPalette.statusOK : TermFlowPalette.textSecondary))
                } else {
                    Text(directories[config.id] ?? uniformDirectory)
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
            }
            .font(.system(size: 10, design: .monospaced))
            .lineLimit(1)
            .frame(width: 220, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .frame(height: 42)
        .background(selected ? TermFlowPalette.rowSelected : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !runner.isSending else { return }
            if selected { selectedIDs.remove(config.id) } else { selectedIDs.insert(config.id) }
        }
        .clickableCursor()
    }

    // MARK: 目标数据

    private var sshServers: [SessionConfig] {
        store.sessions.filter { $0.proto == .ssh }
    }

    private func filteredBySearch(_ servers: [SessionConfig]) -> [SessionConfig] {
        guard !serverSearch.isEmpty else { return servers }
        return servers.filter {
            $0.displayName.localizedCaseInsensitiveContains(serverSearch)
                || $0.host.localizedCaseInsensitiveContains(serverSearch)
                || $0.group.localizedCaseInsensitiveContains(serverSearch)
        }
    }

    private var serverGroups: [(name: String, items: [SessionConfig])] {
        let searched = filteredBySearch(sshServers)
        let grouped = Dictionary(grouping: searched) { $0.group.isEmpty ? "未分组" : $0.group }
        return grouped.map { (name: $0.key, items: $0.value.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }) }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var filteredServers: [SessionConfig] {
        let searched = filteredBySearch(sshServers)
        switch filter {
        case .all:
            return searched.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        case .selected:
            return searched.filter { selectedIDs.contains($0.id) }
        case .group(let name):
            return searched.filter { ($0.group.isEmpty ? "未分组" : $0.group) == name }
        }
    }

    private var allVisibleSelected: Bool {
        let ids = Set(filteredServers.map(\.id))
        return !ids.isEmpty && ids.isSubset(of: selectedIDs)
    }

    private func startBroadcast() {
        let targets = selectedIDs.compactMap { id -> (SessionConfig, String)? in
            guard let config = sshServers.first(where: { $0.id == id }) else { return nil }
            return (config, directories[id] ?? uniformDirectory)
        }
        guard !targets.isEmpty else { return }
        if let remote = remoteSource {
            Task {
                await runner.sendRemoteFolder(entry: remote.entry,
                                              source: remote.session,
                                              targets: targets,
                                              appState: appState)
            }
            return
        }
        guard let file = selectedFile else { return }
        Task {
            await runner.send(fileURL: file.url, targets: targets, appState: appState)
        }
    }

    // MARK: 小组件

    private func iconButton(_ icon: String, help: String, action: @escaping () -> Void) -> some View {
        TermFlowIconButton(systemImage: icon, size: .toolbar, help: help, action: action)
    }

    private func secondaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        TermFlowSecondaryButton(title, action: action)
    }

    private func primaryButton(_ title: String, enabled: Bool,
                               action: @escaping () -> Void) -> some View {
        TermFlowPrimaryButton(title, action: action)
            .disabled(!enabled)
    }

    private static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

// MARK: - 分发状态

enum BroadcastTargetState: Equatable {
    case queued
    case connecting
    case uploading(Double)
    case done
    case failed(String)

    var label: String {
        switch self {
        case .queued: return "排队中"
        case .connecting: return "连接中…"
        case .uploading(let progress): return "上传 \(Int(progress * 100))%"
        case .done: return "完成"
        case .failed(let message): return "失败：\(message)"
        }
    }

    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

// MARK: - 分发执行器（SFTP 上传）

@MainActor
final class FileBroadcastRunner: ObservableObject {
    @Published private(set) var states: [UUID: BroadcastTargetState] = [:]
    @Published private(set) var isSending = false
    @Published private(set) var finished = false

    /// 返回上一步时清空上一轮分发结果，允许重新选择文件后再发
    func reset() {
        guard !isSending else { return }
        states = [:]
        finished = false
    }

    func send(fileURL: URL, targets: [(SessionConfig, String)], appState: AppState) async {
        guard !isSending else { return }
        isSending = true
        finished = false
        states = Dictionary(uniqueKeysWithValues: targets.map { ($0.0.id, .queued) })

        // 分批并发：同时最多 3 台，避免一次拉起过多 SSH 连接
        for chunk in targets.chunked(into: 3) {
            await withTaskGroup(of: Void.self) { group in
                for (config, directory) in chunk {
                    group.addTask { await self.sendOne(config: config, directory: directory,
                                                       fileURL: fileURL, appState: appState) }
                }
            }
        }

        isSending = false
        finished = true
    }

    /// 远程文件夹广播：把源会话中的目录按目标逐台跨主机复制（目录递归由 TransferManager 展开）
    func sendRemoteFolder(entry: RemoteEntry,
                          source: SFTPSession,
                          targets: [(SessionConfig, String)],
                          appState: AppState) async {
        guard !isSending else { return }
        isSending = true
        finished = false
        states = Dictionary(uniqueKeysWithValues: targets.map { ($0.0.id, .queued) })

        for chunk in targets.chunked(into: 3) {
            await withTaskGroup(of: Void.self) { group in
                for (config, directory) in chunk {
                    group.addTask {
                        await self.sendRemoteOne(config: config,
                                                 directory: directory,
                                                 entry: entry,
                                                 source: source,
                                                 appState: appState)
                    }
                }
            }
        }

        isSending = false
        finished = true
    }

    private func sendRemoteOne(config: SessionConfig,
                               directory: String,
                               entry: RemoteEntry,
                               source: SFTPSession,
                               appState: AppState) async {
        let id = config.id
        states[id] = .connecting
        guard let target = await appState.windowFiles(for: id) else {
            states[id] = .failed("无法获取登录凭据")
            return
        }

        let connectDeadline = Date().addingTimeInterval(60)
        connectWait: while true {
            switch target.phase {
            case .connected:
                break connectWait
            case .failed(let message):
                states[id] = .failed(message)
                return
            case .closed:
                states[id] = .failed("连接已关闭")
                return
            default:
                if Date() > connectDeadline {
                    states[id] = .failed("连接超时")
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }

        let jobIDs = await TransferManager.shared.enqueueRemoteToRemote(entries: [entry],
                                                                       from: source,
                                                                       to: target,
                                                                       targetDir: directory)
        guard !jobIDs.isEmpty else {
            states[id] = .failed("没有可分发的文件")
            return
        }
        states[id] = .uploading(0)

        let deadline = Date().addingTimeInterval(900)
        while true {
            let jobs = jobIDs.compactMap { TransferManager.shared.job($0) }
            if let failed = jobs.first(where: { $0.state.isFailed }) {
                if case .failed(let message) = failed.state {
                    states[id] = .failed(message)
                } else {
                    states[id] = .failed("分发失败")
                }
                return
            }
            if jobs.count == jobIDs.count, jobs.allSatisfy({ $0.state == .done }) {
                states[id] = .done
                return
            }
            let total = jobs.compactMap(\.totalBytes).reduce(0, +)
            let transferred = jobs.reduce(0) { $0 + $1.transferredBytes }
            states[id] = .uploading(total > 0 ? min(Double(transferred) / Double(total), 1) : 0)
            if Date() > deadline {
                states[id] = .failed("分发超时")
                return
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    private func sendOne(config: SessionConfig, directory: String, fileURL: URL,
                         appState: AppState) async {
        let id = config.id
        states[id] = .connecting
        guard let session = await appState.windowFiles(for: id) else {
            states[id] = .failed("无法获取登录凭据")
            return
        }

        let connectDeadline = Date().addingTimeInterval(60)
        connectWait: while true {
            switch session.phase {
            case .connected:
                break connectWait
            case .failed(let message):
                states[id] = .failed(message)
                return
            case .closed:
                states[id] = .failed("连接已关闭")
                return
            default:
                if Date() > connectDeadline {
                    states[id] = .failed("连接超时")
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }

        let baseline = session.transfers.count
        states[id] = .uploading(0)
        session.upload(local: fileURL, to: directory)

        let uploadDeadline = Date().addingTimeInterval(300)
        while true {
            if let job = session.transfers.dropFirst(baseline).last(where: { $0.kind == .upload }) {
                switch job.state {
                case .done:
                    states[id] = .done
                    return
                case .failed(let message):
                    states[id] = .failed(message)
                    return
                case .running:
                    states[id] = .uploading(job.progress)
                case .queued, .cancelling, .pausing:
                    break
                case .cancelled:
                    states[id] = .failed("上传已取消")
                    return
                case .paused:
                    states[id] = .failed("上传已暂停")
                    return
                case .interrupted:
                    states[id] = .failed("上传已中断")
                    return
                }
            }
            if Date() > uploadDeadline {
                states[id] = .failed("上传超时")
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
