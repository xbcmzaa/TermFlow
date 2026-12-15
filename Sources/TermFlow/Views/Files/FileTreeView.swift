import SwiftUI

// MARK: - 树形目录视图（TF-SFTP-REDESIGN-01 Phase 2）
//
// 语义与 macOS Finder 的「列表视图 + 展开三角形」一致：
//  - 根 = 本栏当前目录，向下逐层展开；
//  - 只在展开时读取子目录（懒加载），不递归整棵树；
//  - 展开状态由 `FileTreeModel` 按路径保存，同一次浏览中收起再展开不重复请求；
//  - 子目录读取失败只在那一行显示原因，不影响其它分支。
//
// 数据来源由调用方注入（本地 = FileManager，远程 = 该栏自己的 SFTPSession），
// 因此树视图本身不持有任何会话，也不会跨会话复用内容。

struct FileTreeBrowser: View {
    /// 根目录（本栏当前目录）
    let rootPath: String
    /// 读取某个目录的子项（调用方保证会话绑定正确）
    let loadChildren: @MainActor (String) async throws -> [FileTreeNode]
    let density: FileListDensity
    /// 双击：目录 → 打开；文件 → 预览
    var onOpenDirectory: (FileTreeNode) -> Void = { _ in }
    var onOpenFile: (FileTreeNode) -> Void = { _ in }
    /// 右键菜单内容由调用方按「本地/远程」差异注入
    var contextMenu: (FileTreeNode) -> AnyView = { _ in AnyView(EmptyView()) }
    /// 选中项变化（供属性检查器使用）
    var onSelect: (FileTreeNode?) -> Void = { _ in }

    @State private var model = FileTreeModel()
    @State private var selectedID: String?
    /// 当前根目录的加载错误（整棵树都读不出来时才用）
    @State private var rootError: String?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                rootHeader
                if let rootError {
                    errorLine(rootError, depth: 0)
                } else {
                    ForEach(model.visibleRows()) { row in
                        nodeRow(row)
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .task(id: rootPath) {
            await reloadRoot()
        }
    }

    // MARK: 根

    private var rootHeader: some View {
        HStack(spacing: 5) {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(rootPath)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .lineLimit(1)
                .truncationMode(.head)
            if model.loadState(of: rootPath) == .loading {
                ProgressView().controlSize(.mini)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 20)
        .background(TermFlowPalette.panelSubBackground.opacity(0.5))
        .help("树形视图的根是本栏当前目录；展开才读取子目录")
    }

    // MARK: 行

    private func nodeRow(_ row: FileTreeRow) -> some View {
        let isSelected = selectedID == row.node.id
        return HStack(spacing: 4) {
            // 缩进：每层 12pt，与 Finder 的层级感一致但不挤压名称
            Color.clear.frame(width: CGFloat(row.depth) * 12)
            disclosure(row)
            FileGlyph(name: row.node.name,
                      isDirectory: row.node.isDirectory,
                      isSymlink: row.node.isSymlink,
                      size: density.iconFontSize)
                .frame(width: density.iconWidth)
            Text(row.node.name)
                .font(.system(size: density.nameFontSize))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if case .failed = row.loadState {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                    .help(failureText(row.loadState) ?? "")
            }
            if !row.node.isDirectory {
                Text(FileSizeFormatter.string(row.node.size, isDirectory: false))
                    .font(.system(size: density.metaFontSize, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: density.rowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? TermFlowPalette.accent.opacity(0.16) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            if row.node.isDirectory {
                onOpenDirectory(row.node)
            } else {
                onOpenFile(row.node)
            }
        }
        .onTapGesture {
            selectedID = row.node.id
            onSelect(row.node)
            if row.node.isDirectory {
                toggle(row.node)
            }
        }
        .contextMenu { contextMenu(row.node) }
        .help(row.node.id)
        .clickableCursor()
    }

    /// 展开三角形：目录才有；加载中显示小转圈（不改变行高）
    @ViewBuilder
    private func disclosure(_ row: FileTreeRow) -> some View {
        if row.node.isDirectory {
            ZStack {
                if row.loadState == .loading {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 7, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
                        .animation(.easeOut(duration: 0.12), value: row.isExpanded)
                }
            }
            .frame(width: 10, height: 10)
        } else {
            Color.clear.frame(width: 10, height: 10)
        }
    }

    private func errorLine(_ message: String, depth: Int) -> some View {
        HStack(spacing: 4) {
            Color.clear.frame(width: CGFloat(depth) * 12)
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.statusWarn)
            Text(message)
                .font(.system(size: 9.5))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(2)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private func failureText(_ state: FileTreeLoadState) -> String? {
        if case .failed(let message) = state { return message }
        return nil
    }

    // MARK: 加载

    @MainActor
    private func reloadRoot() async {
        rootError = nil
        selectedID = nil
        model.reset(rootPath: rootPath)
        model.beginLoading(rootPath)
        let expectedRoot = rootPath
        do {
            let nodes = try await loadChildren(expectedRoot)
            guard model.rootPath == expectedRoot else { return }
            model.applyRoot(nodes)
        } catch {
            guard model.rootPath == expectedRoot else { return }
            rootError = "读取目录失败：\(error.localizedDescription)"
            model.fail(expectedRoot, message: error.localizedDescription)
        }
    }

    private func toggle(_ node: FileTreeNode) {
        guard node.isDirectory else { return }
        let needsLoad = model.toggle(node.id)
        guard needsLoad else { return }
        let expectedRoot = model.rootPath
        model.beginLoading(node.id)
        Task { @MainActor in
            do {
                let nodes = try await loadChildren(node.id)
                guard model.rootPath == expectedRoot else { return }
                model.applyChildren(nodes, for: node.id)
            } catch {
                guard model.rootPath == expectedRoot else { return }
                model.fail(node.id, message: error.localizedDescription)
            }
        }
    }
}

// MARK: - 本地/远程节点构造

/// 本地目录读取（后台线程，不阻塞主线程渲染）
enum LocalTreeReader {
    static func children(at url: URL) async throws -> [FileTreeNode] {
        try await Task.detached(priority: .userInitiated) {
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey,
                                          .contentModificationDateKey, .isSymbolicLinkKey]
            let urls = try FileManager.default.contentsOfDirectory(at: url,
                                                                   includingPropertiesForKeys: keys,
                                                                   options: [])
            return urls.map { child in
                let values = try? child.resourceValues(forKeys: Set(keys))
                return FileTreeNode(id: child.path,
                                    name: child.lastPathComponent,
                                    isDirectory: values?.isDirectory ?? false,
                                    isSymlink: values?.isSymbolicLink ?? false,
                                    size: values?.fileSize.map(UInt64.init),
                                    modified: values?.contentModificationDate)
            }
        }.value
    }
}

extension FileTreeNode {
    /// 本地目录项 → 树节点
    init(local entry: LocalEntry) {
        self.init(id: entry.url.path,
                  name: entry.name,
                  isDirectory: entry.isDirectory,
                  isSymlink: entry.isSymlink,
                  size: entry.size,
                  modified: entry.modificationDate)
    }

    /// 远程目录项 → 树节点
    init(remote entry: RemoteEntry) {
        self.init(id: entry.absolutePath,
                  name: entry.name,
                  isDirectory: entry.isDirectory,
                  isSymlink: entry.isSymlink,
                  size: entry.size,
                  modified: entry.modificationDate,
                  permissions: entry.permissions)
    }
}
