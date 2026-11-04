import SwiftUI

// MARK: - 进程 Top（V2.0 §5.9：只读；不默认提供 Kill）
// 支持 CPU/MEM 排序、搜索、Top 5/10/20；启动时间与命令行展示

struct ProcessTopTab: View {
    @ObservedObject var engine: MockDataEngine
    let server: MockServer

    private enum SortKey: String, CaseIterable, Identifiable {
        case cpu = "CPU"
        case mem = "内存"
        var id: String { rawValue }
    }

    private enum TopLimit: Int, CaseIterable, Identifiable {
        case top5 = 5, top10 = 10, top20 = 20
        var id: Int { rawValue }
    }

    @State private var sortKey: SortKey = .cpu
    @State private var limit: TopLimit = .top10
    @State private var searchText = ""

    private var allProcesses: [MockProcess] {
        engine.processes[server.id] ?? []
    }

    private var filtered: [MockProcess] {
        var result = allProcesses
        if !searchText.isEmpty {
            result = result.filter {
                $0.name.localizedStandardContains(searchText)
                    || $0.command.localizedStandardContains(searchText)
                    || $0.user.localizedStandardContains(searchText)
                    || String($0.pid).contains(searchText)
            }
        }
        return Array(result.sorted {
            sortKey == .cpu ? $0.cpu > $1.cpu : $0.mem > $1.mem
        }.prefix(limit.rawValue))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 控制行：排序 + Top N + 搜索
            HStack(spacing: 8) {
                Picker("排序", selection: $sortKey) {
                    ForEach(SortKey.allCases) { key in
                        Text(key.rawValue).tag(key)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 110)

                Menu {
                    ForEach(TopLimit.allCases) { l in
                        Button("Top \(l.rawValue)") { limit = l }
                    }
                } label: {
                    Text("Top \(limit.rawValue)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .padding(.horizontal, 6)
                        .frame(height: 20)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(TermFlowPalette.divider))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    TextField("搜索", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 10))
                }
                .padding(.horizontal, 6)
                .frame(width: 92)
                .frame(height: 20)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(TermFlowPalette.divider))
            }

            // 表头
            HStack(spacing: 0) {
                headerCell("PID", width: 42)
                headerCell("用户", width: 54)
                headerCell("名称", width: nil)
                headerCell("CPU%", width: 42)
                headerCell("MEM%", width: 42)
                headerCell("启动", width: 46)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(TermFlowPalette.panelSubBackground)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(TermFlowPalette.divider, lineWidth: 0.5))

            if filtered.isEmpty {
                Text("暂无数据")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .padding(.top, 10)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(filtered) { process in
                        ProcessRow(process: process)
                    }
                }
                .background(TermFlowPalette.cardBackground)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(TermFlowPalette.divider, lineWidth: 0.5))
            }

            Text("只读视图：进程管理（结束/信号）不在第一版提供（§5.9）")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .padding(10)
        .background(TermFlowPalette.panelBackground)
    }

    private func headerCell(_ title: String, width: CGFloat?) -> some View {
        Text(title)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(TermFlowPalette.textSecondary)
            .lineLimit(1)
            .frame(width: width, alignment: .leading)
    }
}

private struct ProcessRow: View {
    let process: MockProcess
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 0) {
            Text(String(process.pid))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: 42, alignment: .leading)
            Text(process.user)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: 54, alignment: .leading)
                .lineLimit(1)
            Text(process.name)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(String(format: "%.1f", process.cpu))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(process.cpu > 20 ? TermFlowPalette.statusWarn : TermFlowPalette.textPrimary)
                .frame(width: 42, alignment: .trailing)
            Text(String(format: "%.1f", process.mem))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .frame(width: 42, alignment: .trailing)
            Text(process.started)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 46, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovering ? TermFlowPalette.rowHover : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(process.command)
    }
}

// MARK: - 磁盘 Tab（§5.7 容量视图：分区/挂载点/容量/使用率）

struct DiskTab: View {
    @ObservedObject var engine: MockDataEngine
    let server: MockServer

    private var partitions: [MockDiskPartition] {
        engine.partitions[server.id] ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("分区容量（IO 性能见“性能”页——容量与 IO 是两类指标）")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)

            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(partitions) { partition in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(partition.filesystem)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textPrimary)
                            Text(partition.mount)
                                .font(.system(size: 10))
                                .foregroundStyle(TermFlowPalette.accent)
                            Spacer()
                            Text(String(format: "%.0f%%", partition.percent))
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(partition.percent > 80 ? TermFlowPalette.statusError : TermFlowPalette.textPrimary)
                        }
                        UsageRow(
                            label: "",
                            used: partition.usedGB,
                            total: partition.totalGB,
                            detail: "已用 \(fmtGB(partition.usedGB)) / 共 \(fmtGB(partition.totalGB)) · 剩余 \(fmtGB(partition.totalGB - partition.usedGB))",
                            barColor: partition.percent > 80 ? TermFlowPalette.statusError : (partition.percent > 60 ? TermFlowPalette.statusWarn : TermFlowPalette.chartGreen)
                        )
                    }
                    .padding(10)
                    .background(TermFlowPalette.cardBackground)
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(TermFlowPalette.divider))
                }
            }
        }
        .padding(10)
        .background(TermFlowPalette.panelBackground)
    }

    private func fmtGB(_ gb: Double) -> String {
        gb >= 1024 ? String(format: "%.1fT", gb / 1024) : String(format: "%.0fG", gb)
    }
}
