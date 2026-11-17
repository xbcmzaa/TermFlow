import SwiftUI

// MARK: - 关于 › 开源许可
//
// v0.28.106：以「左侧组件列表 + 右侧详情」的形式展示第三方组件，
// 保留各组件的原始版权声明与许可证全文，并提供项目主页链接（点击用浏览器打开）。
// 数据源仍是随包分发的 THIRD_PARTY_NOTICES.md（唯一事实来源，避免两处维护）。

struct OpenSourceLicensesView: View {
    @Environment(\.dismiss) private var dismiss

    private let entries: [LicenseEntry]
    private let rawText: String

    @State private var selectedID: LicenseEntry.ID?

    init() {
        let text = NoticesDocument.text() ?? ""
        rawText = text
        let parsed = NoticesParser.parse(text)
        entries = parsed
        _selectedID = State(initialValue: parsed.first?.id)
    }

    private var selectedEntry: LicenseEntry? {
        entries.first { $0.id == selectedID } ?? entries.first
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            divider
            if entries.isEmpty {
                rawFallback
            } else {
                HStack(spacing: 0) {
                    listPane
                    Rectangle().fill(TermFlowPalette.divider).frame(width: 1)
                    detailPane
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            divider
            footer
        }
        .frame(width: 900, height: 600)
        .background(TermFlowPalette.panelBackground)
    }

    // MARK: 头部 / 底部

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("开源许可")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Text("感谢这些开源项目。以下保留原始版权声明和许可全文。")
                .font(.system(size: 11.5))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 14)
    }

    private var footer: some View {
        HStack {
            Spacer()
            TermFlowSecondaryButton("关闭") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .frame(height: 52)
    }

    private var divider: some View {
        Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
    }

    // MARK: 左列表

    private var listPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(entries) { entry in
                    let isSelected = entry.id == (selectedEntry?.id ?? selectedID)
                    // 用点击手势而非 Button：避免 sheets 里键盘焦点随机落到某行造成「自动选中」
                    Text(entry.listLabel)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Color.white : TermFlowPalette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSelected ? TermFlowPalette.accent : Color.clear)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { selectedID = entry.id }
                        .clickableCursor()
                }
            }
            .padding(10)
        }
        .frame(width: 250)
        .background(TermFlowPalette.panelSubBackground)
    }

    // MARK: 右详情

    @ViewBuilder
    private var detailPane: some View {
        if let entry = selectedEntry {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(entry.listLabel)
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                        Spacer(minLength: 8)
                        if let url = entry.projectURL {
                            Link("项目主页", destination: url)
                                .font(.system(size: 12))
                                .help(url.absoluteString)
                        }
                    }

                    if let url = entry.projectURL {
                        metadataRow("Project:", Text(url.absoluteString))
                    }
                    metadataRow("License:", Text(entry.license))

                    Text(entry.purpose)
                        .font(.system(size: 12))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if let copyright = entry.copyright {
                        Text(copyright)
                            .font(.system(size: 12))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let body = entry.licenseText {
                        Text(body)
                            .font(.system(size: 12))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let url = entry.projectURL {
                        Text("该许可证全文请通过项目主页查看：\(url.absoluteString)")
                            .font(.system(size: 12))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            emptyDetail
        }
    }

    private func metadataRow(_ label: String, _ value: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            value
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .textSelection(.enabled)
        }
    }

    private var emptyDetail: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.text")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("选择左侧组件查看许可证")
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 解析失败时的兜底：直接展示声明原文
    private var rawFallback: some View {
        ScrollView {
            Text(rawText)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
        }
    }

}

// MARK: - 数据

struct LicenseEntry: Identifiable {
    let id: String
    /// 列表显示：名称 + 版本
    let listLabel: String
    let license: String
    let purpose: String
    let projectURLString: String
    let copyright: String?
    let licenseText: String?

    var projectURL: URL? {
        URL(string: projectURLString)
    }
}

enum NoticesDocument {
    /// 随包分发的声明文件；开发环境回退到仓库根目录（#filePath 上溯 4 级）
    static func text() -> String? {
        if let bundled = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md"),
           let text = try? String(contentsOf: bundled, encoding: .utf8) {
            return text
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Settings
            .deletingLastPathComponent()   // Features
            .deletingLastPathComponent()   // TermFlow
            .deletingLastPathComponent()   // Sources
            .deletingLastPathComponent()   // repo root
        let dev = repoRoot.appendingPathComponent("THIRD_PARTY_NOTICES.md")
        return try? String(contentsOf: dev, encoding: .utf8)
    }
}

enum NoticesParser {

    /// 组件表 + 许可证章节 → LicenseEntry 列表
    static func parse(_ markdown: String) -> [LicenseEntry] {
        let lines = markdown.components(separatedBy: .newlines)
        let sections = parseSections(lines)

        var result: [LicenseEntry] = []
        var seen = Set<String>()
        for line in lines where line.hasPrefix("|") {
            let cells = line
                .split(separator: "|", omittingEmptySubsequences: false)
                .dropFirst().dropLast()
                .map { clean(String($0)) }
            guard cells.count >= 5,
                  !cells[0].isEmpty,
                  cells[0] != "组件",
                  !cells[0].allSatisfy({ $0 == "-" }) else { continue }
            let name = cells[0]
            let version = cells[1]
            let license = cells[2]
            let purpose = cells[3]
            let url = cells[4]
            let id = "\(name)|\(version)"
            guard !seen.contains(id) else { continue }
            seen.insert(id)

            let section = sections.first { matches(license: license, sectionTitle: $0.title) }
            result.append(LicenseEntry(
                id: id,
                listLabel: version.isEmpty ? name : "\(name) \(version)",
                license: license,
                purpose: purpose,
                projectURLString: url,
                copyright: copyright(for: name, in: section),
                licenseText: section?.licenseBody
            ))
        }
        return result
    }

    // MARK: 章节解析

    private struct Section {
        let title: String
        var bullets: [(String, String)] = []
        var codeBlocks: [String] = []
        var body: String {
            (bullets.map { "- \($0.0)：\($0.1)" } + codeBlocks).joined(separator: "\n\n")
        }
        /// 正文：优先代码块（许可证原文），没有则用整段
        var licenseBody: String? {
            let text = codeBlocks.isEmpty ? body : codeBlocks.joined(separator: "\n\n")
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        }
    }

    private static func parseSections(_ lines: [String]) -> [Section] {
        var sections: [Section] = []
        var current: Section?
        var inFence = false
        var blockBuffer: [String] = []

        func flushBlock() {
            guard !blockBuffer.isEmpty else { return }
            current?.codeBlocks.append(blockBuffer.joined(separator: "\n"))
            blockBuffer.removeAll()
        }

        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if inFence { flushBlock() }
                inFence.toggle()
                continue
            }
            if inFence {
                blockBuffer.append(raw)
                continue
            }
            if line.hasPrefix("## ") {
                flushBlock()
                if let section = current { sections.append(section) }
                current = Section(title: String(line.dropFirst(3)))
                continue
            }
            if line.hasPrefix("# ") {
                flushBlock()
                if let section = current { sections.append(section) }
                current = nil
                continue
            }
            if line.hasPrefix("### ") { continue }   // 子标题不参与匹配
            if line.hasPrefix("- "), current != nil {
                let item = String(line.dropFirst(2))
                let parts = item.split(separator: "：", maxSplits: 1, omittingEmptySubsequences: false)
                if parts.count == 2 {
                    current?.bullets.append((clean(String(parts[0])), clean(String(parts[1]))))
                }
            }
        }
        flushBlock()
        if let section = current { sections.append(section) }
        return sections
    }

    private static func matches(license: String, sectionTitle: String) -> Bool {
        let license = license.lowercased()
        let title = sectionTitle.lowercased()
        if license.contains("mit") { return title.contains("mit") }
        if license.contains("apache") { return title.contains("apache") }
        if license.contains("isc") { return title.contains("isc") }
        if license.contains("bsd") { return title.contains("bsd") }
        return false
    }

    private static func copyright(for name: String, in section: Section?) -> String? {
        guard let section else { return nil }
        let key = name.components(separatedBy: "（").first?
            .trimmingCharacters(in: .whitespaces) ?? name
        if let hit = section.bullets.first(where: {
            $0.0.localizedCaseInsensitiveContains(key)
                || key.localizedCaseInsensitiveContains($0.0)
        }) {
            return hit.1
        }
        // ISC 之类把版权声明放在第一个代码块里
        if let first = section.codeBlocks.first,
           first.contains("Copyright"),
           !first.lowercased().contains("permission") {
            return first
        }
        return nil
    }

    /// 去 markdown 强调与行内代码标记
    private static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespaces)
    }
}
