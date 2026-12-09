import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - 终端 → 外观与主题（Phase 13）
//
// 只负责终端内容区域：背景、前景、ANSI 16 色、光标、选区与主题选择。
// 应用外观在「通用 → 外观」，两者完全解耦。
//
// 结构：外观模式 → 主题库（浅色/深色分组）→ 实时预览 → 导入导出与分享。

struct TerminalAppearancePane: View {
    @ObservedObject private var settings = TerminalSettings.shared
    @ObservedObject private var store = TerminalThemeStore.shared
    /// 「跟随 macOS 系统外观」时响应系统深浅色切换
    @Environment(\.colorScheme) private var colorScheme
    /// 合并进「终端」分区时由外层统一提供预览，避免重复。
    let showsPreview: Bool

    init(showsPreview: Bool = true) {
        self.showsPreview = showsPreview
    }

    @State private var editingTheme: TerminalTheme?
    @State private var editingIsNew = false
    @State private var importDocument: TermFlowThemeDocument?
    @State private var pendingDeletion: ThemeDeletionCandidate?
    @State private var alertMessage: String?
    @State private var exportKind: TermFlowThemeDocument.ExportKind = .profile
    @State private var shareAfterExport = false

    var body: some View {
        let _ = colorScheme
        VStack(alignment: .leading, spacing: 22) {
            modeSection
            if showsPreview {
                previewSection
            }
            themeLibrary
            shareSection
        }
        .sheet(item: $editingTheme) { theme in
            TerminalThemeEditor(theme: theme, isNew: editingIsNew) { saved in
                saveTheme(saved)
            }
        }
        .sheet(item: $importDocument) { document in
            ThemeImportPreviewSheet(document: document) {
                install(document)
            }
        }
        .alert("终端主题", isPresented: alertBinding) {
            Button("好") { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private var alertBinding: Binding<Bool> {
        Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })
    }

    // MARK: 外观模式

    private var modeSection: some View {
        SettingsGroup("终端外观模式") {
            SettingsRow("模式", subtitle: "仅影响终端内容区域，不改变应用外观") {
                SettingsPopup(items: TerminalThemeMode.allCases.map(\.rawValue),
                              selection: Binding(
                                get: { settings.themeMode.rawValue },
                                set: { settings.themeModeRaw = $0 }
                              )) { raw in
                    TerminalThemeMode(rawValue: raw)?.title ?? raw
                }
            }
            SettingsRow("当前外观", subtitle: modeHint) {
                Text(settings.resolvedTerminalAppearance.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            SettingsRow("深色主题", subtitle: "跟随外观的深色模式 / 始终深色时使用") {
                SettingsPopup(items: store.themes(for: .dark).map(\.id),
                              selection: $settings.darkThemeID,
                              width: 240) { id in
                    store.theme(id: id).name
                }
            }
            SettingsRow("浅色主题", subtitle: "跟随外观的浅色模式 / 始终浅色时使用") {
                SettingsPopup(items: store.themes(for: .light).map(\.id),
                              selection: $settings.lightThemeID,
                              width: 240) { id in
                    store.theme(id: id).name
                }
            }
            SettingsRow("自定义主题", subtitle: "「自定义」模式下明确使用的主题",
                        showsDivider: settings.customPalette == nil) {
                SettingsPopup(items: store.allThemes.map(\.id),
                              selection: $settings.customThemeID,
                              width: 240) { id in
                    store.theme(id: id).name
                }
            }
            // 旧版自定义色板仍生效时提供显式出口，避免用户无处清除或转换
            if settings.customPalette != nil {
                SettingsRow("旧版自定义色板",
                            subtitle: "旧版本保存的全局色板仍在覆盖当前主题",
                            showsDivider: false) {
                    HStack(spacing: 8) {
                        Button("转换为主题") { convertLegacyPalette() }
                            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                            .controlSize(.regular)
                            .clickableCursor()
                        Button("清除") { settings.customPalette = nil }
                            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                            .controlSize(.regular)
                            .clickableCursor()
                    }
                }
            }
        }
        .onChange(of: settings.darkThemeID) { _, _ in settings.customPalette = nil }
        .onChange(of: settings.lightThemeID) { _, _ in settings.customPalette = nil }
        .onChange(of: settings.customThemeID) { _, _ in settings.customPalette = nil }
    }

    private var modeHint: String {
        switch settings.themeMode {
        case .followApp: return "跟随 TermFlow 应用外观"
        case .followSystem: return "跟随 macOS 系统外观"
        case .alwaysDark: return "始终使用深色主题"
        case .alwaysLight: return "始终使用浅色主题"
        case .custom: return "使用你选择的主题"
        }
    }

    // MARK: 预览

    private var previewSection: some View {
        SettingsGroup("实时预览") {
            TerminalThemePreview(theme: settings.theme)
                .padding(16)
            if settings.theme.foregroundContrast < 4.5 {
                SettingsDivider()
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                    Text(String(format: "前景 / 背景对比度 %.1f:1，低于 4.5:1", settings.theme.foregroundContrast))
                        .font(.system(size: 11))
                    Spacer()
                }
                .foregroundStyle(TermFlowPalette.statusWarn)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: 主题库

    private var themeLibrary: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("主题库")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .padding(.leading, 2)
                Spacer()
                Button {
                    newTheme()
                } label: {
                    Label("新建主题", systemImage: "plus")
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.regular)
                .clickableCursor()
            }

            themeGroup("深色主题", themes: store.themes(for: .dark))
            themeGroup("浅色主题", themes: store.themes(for: .light))

            Text("点击主题立即应用到终端；与当前外观不同的主题会自动切换为「自定义」。")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.horizontal, 4)

            HStack(spacing: 8) {
                Text("共 \(store.allThemes.count) 套主题（内置 \(TerminalTheme.builtins.count) 套，自定义 \(store.customThemes.count) 套）")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer()
                Button("恢复默认主题") {
                    resetToDefault()
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.regular)
                .clickableCursor()
            }
            .padding(.horizontal, 4)
        }
        .alert("删除自定义主题", isPresented: deletionAlertBinding, presenting: pendingDeletion) { candidate in
            Button("取消", role: .cancel) { pendingDeletion = nil }
            Button("删除并替换", role: .destructive) { performDeletion(candidate) }
        } message: { candidate in
            Text(deletionMessage(candidate))
        }
    }

    private var deletionAlertBinding: Binding<Bool> {
        Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } })
    }

    private func deletionMessage(_ candidate: ThemeDeletionCandidate) -> String {
        var parts = ["「\(candidate.theme.name)」正在被使用。"]
        if !candidate.serverNames.isEmpty {
            let names = candidate.serverNames.prefix(3).joined(separator: "、")
            let suffix = candidate.serverNames.count > 3 ? " 等 \(candidate.serverNames.count) 台服务器" : ""
            parts.append("服务器：\(names)\(suffix)。")
        }
        if candidate.sessionCount > 0 {
            parts.append("当前打开的 \(candidate.sessionCount) 个会话正在临时使用该主题。")
        }
        if candidate.slotCount > 0 {
            parts.append("全局主题设置中有 \(candidate.slotCount) 处在使用它。")
        }
        parts.append("删除后这些引用会改为「\(candidate.replacement.name)」，不会静默回退到 TermFlow Dark。")
        return parts.joined()
    }

    private func themeGroup(_ title: String, themes: [TerminalTheme]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.leading, 4)
            VStack(spacing: 0) {
                ForEach(Array(themes.enumerated()), id: \.element.id) { index, theme in
                    themeRow(theme, showsDivider: index != themes.count - 1)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(TermFlowPalette.panelBackground)
            )
        }
    }

    private func themeRow(_ theme: TerminalTheme, showsDivider: Bool) -> some View {
        let active = settings.activeThemeID == theme.id
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                themeSwatch(theme)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(theme.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                        Text(theme.appearance.title)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .padding(.horizontal, 5)
                            .frame(height: 16)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(TermFlowPalette.panelSubBackground)
                            )
                        if !theme.isBuiltIn {
                            Text("自定义")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(TermFlowPalette.accent)
                                .padding(.horizontal, 5)
                                .frame(height: 16)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(TermFlowPalette.accent.opacity(0.12))
                                )
                        }
                    }
                    Text(theme.themeDescription.isEmpty ? "—" : theme.themeDescription)
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if active {
                    Label("当前", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(TermFlowPalette.accent)
                }
                Button("编辑") { edit(theme) }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.regular)
                    .clickableCursor()
                Menu {
                    Button("复制主题") { duplicate(theme) }
                    Button("导出此主题…") { export(kind: .theme) }
                    if !theme.isBuiltIn {
                        Divider()
                        Button("删除主题", role: .destructive) { requestDeletion(theme) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 24)
                .help("更多操作")
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
            .onTapGesture { select(theme) }

            if showsDivider { SettingsDivider() }
        }
    }

    private func themeSwatch(_ theme: TerminalTheme) -> some View {
        HStack(spacing: 3) {
            VStack(spacing: 3) {
                Text("Aa")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.foreground.color)
                HStack(spacing: 2) {
                    ForEach(Array([theme.ansi[1], theme.ansi[2], theme.ansi[3], theme.ansi[4]].enumerated()),
                            id: \.offset) { _, rgb in
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(rgb.color)
                            .frame(width: 6, height: 6)
                    }
                }
            }
        }
        .frame(width: 52, height: 36)
        .background(theme.background.color)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.black.opacity(0.12))
        )
    }

    // MARK: 导入 / 导出

    private var shareSection: some View {
        SettingsGroup("分享与导入") {
            SettingsRow("导出主题", subtitle: "生成 .termflowtheme 文件（仅数据，不含脚本或命令）") {
                HStack(spacing: 8) {
                    SettingsPopup(items: TermFlowThemeDocument.ExportKind.allCases.map(\.rawValue),
                                  selection: Binding(
                                    get: { exportKind.rawValue },
                                    set: { exportKind = TermFlowThemeDocument.ExportKind(rawValue: $0) ?? .profile }
                                  ), width: 220) { raw in
                        TermFlowThemeDocument.ExportKind(rawValue: raw)?.title ?? raw
                    }
                    Button("导出…") { export(kind: exportKind) }
                        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                        .controlSize(.regular)
                        .clickableCursor()
                }
            }
            SettingsRow("导入主题", subtitle: "先预览并确认，确认后安装为新的自定义主题", showsDivider: false) {
                Button {
                    importTheme()
                } label: {
                    Label("选择文件…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.regular)
                .clickableCursor()
            }
        }
    }

    // MARK: 操作

    private func select(_ theme: TerminalTheme) {
        settings.customPalette = nil
        switch settings.themeMode {
        case .custom:
            settings.customThemeID = theme.id
        default:
            // 点击当前外观下的主题：写入对应深浅槽位；
            // 点击另一外观的主题：立即切换为自定义并应用，避免“点了没反应”。
            if theme.appearance == settings.resolvedTerminalAppearance {
                if theme.appearance == .dark {
                    settings.darkThemeID = theme.id
                } else {
                    settings.lightThemeID = theme.id
                }
            } else {
                settings.themeMode = .custom
                settings.customThemeID = theme.id
            }
        }
    }

    /// 把旧版全局色板固化为可编辑的自定义主题（保留原视觉，不静默丢失）
    private func convertLegacyPalette() {
        let merged = settings.theme
        var custom = store.makeNewTheme(basedOn: merged,
                                        appearance: merged.appearance,
                                        name: "旧版自定义色板")
        custom.themeDescription = "由 v0.30 及更早版本的自定义色板转换"
        let saved = store.add(custom)
        settings.customPalette = nil
        select(saved)
    }

    private func edit(_ theme: TerminalTheme) {
        if theme.isBuiltIn {
            // 内置主题不可直接覆盖：编辑时创建独立副本
            let copy = store.duplicate(theme)
            editingTheme = copy
            editingIsNew = true
        } else {
            editingTheme = theme
            editingIsNew = false
        }
    }

    private func duplicate(_ theme: TerminalTheme) {
        let copy = store.duplicate(theme)
        store.add(copy)
        select(copy)
    }

    private func newTheme() {
        let base = settings.theme
        let copy = store.makeNewTheme(basedOn: base,
                                      appearance: settings.resolvedTerminalAppearance,
                                      name: "新主题")
        editingTheme = copy
        editingIsNew = true
    }

    private func saveTheme(_ theme: TerminalTheme) {
        var saved = theme
        saved.isBuiltIn = false
        let stored = store.update(saved)
        // 当前生效主题被修改时，清除旧色板并触发终端重绘
        if settings.activeThemeID == stored.id {
            settings.customPalette = nil
        }
        editingTheme = nil
    }

    /// 删除前检查服务器/会话/全局槽位引用；有引用时先确认并明确替代主题
    private func requestDeletion(_ theme: TerminalTheme) {
        guard !theme.isBuiltIn else { return }
        let replacement: TerminalTheme = theme.appearance == .light
            ? .termFlowLight : .termFlowDark
        let sessionStore = SessionStore()
        let refs = ThemeReferenceRewriter.count(themeID: theme.id,
                                                sessionStore: sessionStore,
                                                liveSessions: TerminalSurfaceRegistry.shared.liveSessions,
                                                settings: settings)
        if !refs.hasAny {
            removeTheme(theme, replacement: replacement)
            alertMessage = "已删除主题「\(theme.name)」"
            return
        }
        pendingDeletion = ThemeDeletionCandidate(theme: theme,
                                                 replacement: replacement,
                                                 serverNames: sessionStore.sessions
                                                    .filter { $0.themeID == theme.id }.map(\.name),
                                                 sessionCount: refs.liveSessions,
                                                 slotCount: refs.settingsSlots)
    }

    private func performDeletion(_ candidate: ThemeDeletionCandidate) {
        pendingDeletion = nil
        ThemeReferenceRewriter.rewrite(themeID: candidate.theme.id,
                                       replacement: candidate.replacement,
                                       sessionStore: SessionStore(),
                                       liveSessions: TerminalSurfaceRegistry.shared.liveSessions,
                                       settings: settings)
        NotificationCenter.default.post(name: SessionStore.reloadNotification, object: nil)
        store.remove(id: candidate.theme.id)
        settings.customPalette = nil
        alertMessage = "已删除主题「\(candidate.theme.name)」，引用已改为「\(candidate.replacement.name)」"
    }

    private func removeTheme(_ theme: TerminalTheme, replacement: TerminalTheme) {
        store.remove(id: theme.id)
        if settings.darkThemeID == theme.id { settings.darkThemeID = replacement.id }
        if settings.lightThemeID == theme.id { settings.lightThemeID = replacement.id }
        if settings.customThemeID == theme.id { settings.customThemeID = replacement.id }
        if settings.themeID == theme.id { settings.themeID = replacement.id }
        settings.customPalette = nil
    }

    private func resetToDefault() {
        settings.customPalette = nil
        settings.darkThemeID = TerminalTheme.termFlowDark.id
        settings.lightThemeID = TerminalTheme.termFlowLight.id
        settings.customThemeID = TerminalTheme.termFlowDark.id
        settings.themeModeRaw = TerminalThemeMode.alwaysDark.rawValue
    }

    // MARK: 导出

    private func export(kind: TermFlowThemeDocument.ExportKind) {
        let document = TermFlowThemeDocument.make(kind: kind,
                                                  name: settings.theme.name,
                                                  theme: settings.theme,
                                                  rules: HighlightRulesStore.shared.rules)
        let panel = NSSavePanel()
        panel.title = "导出主题"
        panel.prompt = "导出"
        panel.allowedContentTypes = [themeFileType]
        panel.nameFieldStringValue = ThemeDocumentFile.suggestedFileName(for: document)
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try ThemeDocumentFile.write(document, to: url)
            shareAfterExport = true
            offerShare(url)
        } catch {
            alertMessage = "导出失败：\(error.localizedDescription)"
        }
    }

    /// 导出完成后提供 macOS 原生分享入口（不建设网页分享平台）
    private func offerShare(_ url: URL) {
        guard shareAfterExport, let view = NSApp.keyWindow?.contentView else { return }
        shareAfterExport = false
        NSSharingServicePicker(items: [url]).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    private var themeFileType: UTType {
        UTType(filenameExtension: TermFlowThemeDocument.fileExtension) ?? .json
    }

    // MARK: 导入

    private func importTheme() {
        let panel = NSOpenPanel()
        panel.title = "导入主题"
        panel.prompt = "导入"
        panel.allowedContentTypes = [themeFileType, .json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            importDocument = try ThemeDocumentFile.load(from: url)
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    private func install(_ document: TermFlowThemeDocument) {
        importDocument = nil
        var summary: [String] = []

        if let theme = document.theme {
            if let existing = store.equivalentTheme(to: theme) {
                // 同名同色：视为重复导入，不新增副本
                summary.append("主题已存在（\(existing.name)），未重复安装")
            } else {
                var copy = theme
                let trimmedID = copy.id.trimmingCharacters(in: .whitespacesAndNewlines)
                // 空 id 或与本地冲突：重新生成本地 id，绝不覆盖已有主题
                if trimmedID.isEmpty || store.contains(id: copy.id) {
                    copy.id = "custom-" + UUID().uuidString
                    copy.name += "（导入）"
                }
                copy.isBuiltIn = false
                copy.name = String(copy.name.prefix(80))
                copy.createdAt = Date()
                copy.updatedAt = Date()
                _ = store.add(copy)
                select(copy)
                summary.append("已安装主题「\(copy.name)」")
            }
        }

        if let rules = document.highlightRules, !rules.isEmpty {
            // appendImported 会重新生成本地 id，并按内容去重，不覆盖已有规则
            let result = HighlightRulesStore.shared.appendImported(rules)
            var text = "新增 \(result.added) 条规则"
            if result.skipped > 0 { text += "，跳过 \(result.skipped) 条重复规则" }
            summary.append(text)
        }

        alertMessage = summary.isEmpty ? "文件中没有可导入的内容" : summary.joined(separator: "；")
    }
}

/// 删除自定义主题前的引用信息
private struct ThemeDeletionCandidate: Identifiable {
    let theme: TerminalTheme
    let replacement: TerminalTheme
    let serverNames: [String]
    let sessionCount: Int
    let slotCount: Int

    var id: String { theme.id }
}

// MARK: - 删除主题时的引用改写
//
// 从设置页拆出，便于自动化测试直接验证「改写后的持久化状态」。
// 只做引用替换，不改变主题存储结构，也不改变删除顺序。

@MainActor
enum ThemeReferenceRewriter {
    struct References: Equatable {
        var servers = 0
        var liveSessions = 0
        var settingsSlots = 0
        var hasAny: Bool { servers + liveSessions + settingsSlots > 0 }
    }

    /// 统计引用（不修改任何状态）
    static func count(themeID: String,
                      sessionStore: SessionStore,
                      liveSessions: [TerminalSession],
                      settings: TerminalSettings) -> References {
        References(servers: sessionStore.sessions.filter { $0.themeID == themeID }.count,
                   liveSessions: liveSessions.filter { $0.themeOverrideID == themeID }.count,
                   settingsSlots: matchingSlotKeys(themeID: themeID, settings: settings).count)
    }

    /// 把服务器配置、活跃会话 override、全局主题槽位统一改为替代主题
    @discardableResult
    static func rewrite(themeID: String,
                        replacement: TerminalTheme,
                        sessionStore: SessionStore,
                        liveSessions: [TerminalSession],
                        settings: TerminalSettings) -> References {
        var refs = References()
        for var config in sessionStore.sessions where config.themeID == themeID {
            config.themeID = replacement.id
            sessionStore.upsert(config)
            refs.servers += 1
        }
        for session in liveSessions where session.themeOverrideID == themeID {
            session.themeOverrideID = replacement.id
            refs.liveSessions += 1
        }
        if settings.darkThemeID == themeID {
            settings.darkThemeID = replacement.id
            refs.settingsSlots += 1
        }
        if settings.lightThemeID == themeID {
            settings.lightThemeID = replacement.id
            refs.settingsSlots += 1
        }
        if settings.customThemeID == themeID {
            settings.customThemeID = replacement.id
            refs.settingsSlots += 1
        }
        if settings.themeID == themeID {
            settings.themeID = replacement.id
            refs.settingsSlots += 1
        }
        return refs
    }

    private static func matchingSlotKeys(themeID: String, settings: TerminalSettings) -> [String] {
        var keys: [String] = []
        if settings.darkThemeID == themeID { keys.append("dark") }
        if settings.lightThemeID == themeID { keys.append("light") }
        if settings.customThemeID == themeID { keys.append("custom") }
        if settings.themeID == themeID { keys.append("legacy") }
        return keys
    }
}

// MARK: - 实时预览

/// 只使用纯 SwiftUI 渲染，不连接服务器、不执行任何命令。
struct TerminalThemePreview: View {
    let theme: TerminalTheme
    @ObservedObject private var settings = TerminalSettings.shared

    private var fontSize: CGFloat { settings.fontSize }
    private var bodyFont: Font { Font(settings.font) }
    /// SwiftUI lineSpacing 为额外行距（pt）
    private var extraLineSpacing: CGFloat {
        max(0, (max(0.9, min(1.8, settings.lineHeight)) - 1) * fontSize)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            line {
                token("user@termflow", rule: nil, fallback: theme.ansi[2])
                plain(":~$ ")
                plain("tail -f /var/log/app.log")
            }
            line {
                plain("2026-11-15 12:00:01 ")
                token("INFO", rule: "INFO")
                plain("  service started on ")
                token("10.0.0.12", rule: "IP 地址")
            }
            line {
                token("ERROR", rule: "ERROR")
                plain("  connect ")
                token("https://api.example.com/health", rule: "URL 链接")
                plain(" ")
                token("timed out", rule: "Timeout")
            }
            line {
                token("WARN", rule: "WARN")
                plain("  disk usage 92% on ")
                token("/var/lib/docker", rule: "文件路径")
            }
            line {
                token("SUCCESS", rule: "SUCCESS")
                plain("  deploy finished, exit code 0")
            }
            line {
                token("DEBUG", rule: "DEBUG")
                plain("  retry=3 pid=12500")
            }
            selectionLine
            HStack(spacing: 0) {
                token("user@termflow", rule: nil, fallback: theme.ansi[2])
                plain(":~$ ")
                cursorShape
            }
            .padding(.top, 2)
        }
        .lineSpacing(extraLineSpacing)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.background.color)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.black.opacity(0.12))
        )
    }

    @ViewBuilder
    private var cursorShape: some View {
        switch settings.cursorStyle {
        case "bar":
            Rectangle().fill(theme.cursor.color).frame(width: 2, height: fontSize * 1.25)
        case "underline":
            Rectangle().fill(theme.cursor.color).frame(width: 7, height: 2)
        default:
            Rectangle().fill(theme.cursor.color).frame(width: 7, height: fontSize * 1.25)
        }
    }

    private func line<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 0) { content() }
    }

    private func plain(_ text: String) -> some View {
        Text(text)
            .font(bodyFont)
            .foregroundStyle(theme.foreground.color)
    }

    /// 使用当前规则库中同名规则的样式；规则不存在时回退到 ANSI 槽位
    private func token(_ text: String, rule name: String?,
                       fallback: TerminalTheme.RGB? = nil) -> some View {
        let rule = name.flatMap { ruleName in
            HighlightRulesStore.shared.rules.first { $0.name == ruleName }
        }
        let style = rule?.style(for: theme.appearance)
        let fg = style?.resolvedForeground(in: theme) ?? fallback ?? theme.foreground
        let bg = style?.resolvedBackground(in: theme)
        let bold = style?.bold ?? false
        let italic = style?.italic ?? false
        let underline = style?.underline ?? false
        return Text(text)
            .font(bold ? Font(NSFontManager.shared.convert(settings.font, toHaveTrait: .boldFontMask))
                       : bodyFont)
            .italic(italic)
            .underline(underline)
            .foregroundStyle(fg.color)
            .padding(.horizontal, bg == nil ? 0 : 2)
            .background(bg?.color ?? Color.clear)
    }

    private var selectionLine: some View {
        HStack(spacing: 0) {
            plain("selected: ")
            Text("server-01.prod.internal")
                .font(bodyFont)
                .foregroundStyle(theme.resolvedSelectionForeground.color)
                .padding(.horizontal, 3)
                .background(theme.selection.color)
        }
    }
}

// MARK: - 主题编辑器

struct TerminalThemeEditor: View {
    @Environment(\.dismiss) private var dismiss

    @State private var draft: TerminalTheme
    let isNew: Bool
    let onSave: (TerminalTheme) -> Void

    init(theme: TerminalTheme, isNew: Bool, onSave: @escaping (TerminalTheme) -> Void) {
        _draft = State(initialValue: theme)
        self.isNew = isNew
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            SettingsDivider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    basics
                    colors
                    ansiPalette
                    contrastSection
                    TerminalThemePreview(theme: draft)
                    Text("颜色修改会立即反映到预览；保存后应用到终端。内置主题不会被覆盖。")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                .padding(20)
            }
            SettingsDivider()
            footer
        }
        .frame(width: 660, height: 700)
        .background(TermFlowPalette.panelBackground)
    }

    private var header: some View {
        HStack {
            Text(isNew ? "新建终端主题" : "编辑终端主题")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer()
        }
        .padding(.horizontal, 20)
        .frame(height: 52)
    }

    private var footer: some View {
        HStack {
            Text("自定义主题只保存在本机，可通过导出分享。")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer()
            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("保存") {
                draft.updatedAt = Date()
                onSave(draft)
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 20)
        .frame(height: 56)
    }

    private var basics: some View {
        SettingsGroup("基本信息") {
            SettingsRow("名称") {
                TextField("主题名称", text: $draft.name)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 260)
            }
            SettingsRow("说明") {
                TextField("简短说明", text: $draft.themeDescription)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 320)
            }
            SettingsRow("外观", showsDivider: false) {
                SettingsPopup(items: TerminalTheme.Appearance.allCases.map(\.rawValue),
                              selection: Binding(
                                get: { draft.appearance.rawValue },
                                set: { draft.appearance = TerminalTheme.Appearance(rawValue: $0) ?? .dark }
                              ), width: 120) { raw in
                    TerminalTheme.Appearance(rawValue: raw)?.title ?? raw
                }
            }
        }
    }

    private var colors: some View {
        SettingsGroup("内容区域颜色") {
            colorRow("背景", keyPath: \.background)
            colorRow("前景", keyPath: \.foreground)
            colorRow("光标", keyPath: \.cursor)
            colorRow("光标文字", optionalKeyPath: \.cursorText, fallbackKeyPath: \.background)
            colorRow("选区背景", keyPath: \.selection)
            colorRow("选区文字", optionalKeyPath: \.selectionForeground,
                     fallbackKeyPath: \.foreground, showsDivider: false)
        }
    }

    private var ansiPalette: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("ANSI 16 色")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(64), spacing: 8), count: 8),
                      alignment: .leading, spacing: 8) {
                ForEach(0..<16, id: \.self) { index in
                    VStack(spacing: 4) {
                        ColorPicker("", selection: ansiBinding(index), supportsOpacity: false)
                            .labelsHidden()
                            .frame(width: 28, height: 28)
                        Text(index < 8 ? "\(index)" : "亮 \(index - 8)")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(TermFlowPalette.panelBackground)
        )
    }

    private var contrastSection: some View {
        let checks = contrastChecks
        return SettingsGroup("对比度检查（WCAG 2.2）") {
            if checks.isEmpty {
                SettingsRow("全部通过", subtitle: "未发现低于 4.5:1 的颜色组合", showsDivider: false) {
                    EmptyView()
                }
            } else {
                ForEach(Array(checks.enumerated()), id: \.offset) { index, check in
                    SettingsRow(check.title,
                                subtitle: String(format: "当前 %.1f:1，建议至少 %.1f:1",
                                                 check.ratio, check.target),
                                subtitleColor: TermFlowPalette.statusWarn,
                                showsDivider: index != checks.count - 1) {
                        Text(String(format: "%.1f:1", check.ratio))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.statusWarn)
                    }
                }
            }
        }
    }

    private struct ContrastCheck {
        let title: String
        let ratio: Double
        let target: Double
    }

    private var contrastChecks: [ContrastCheck] {
        var result: [ContrastCheck] = []
        func append(_ title: String, _ fg: TerminalTheme.RGB, _ bg: TerminalTheme.RGB, target: Double) {
            let ratio = TerminalTheme.RGB.contrast(fg, bg)
            if ratio < target {
                result.append(ContrastCheck(title: title, ratio: ratio, target: target))
            }
        }
        append("前景 / 背景", draft.foreground, draft.background, target: 4.5)
        append("选区文字 / 选区背景", draft.resolvedSelectionForeground, draft.selection, target: 4.5)
        append("光标 / 背景", draft.cursor, draft.background, target: 3.0)
        for (index, rgb) in draft.ansi.enumerated() {
            append("ANSI \(index)", rgb, draft.background, target: 3.0)
        }
        return result
    }

    private func colorRow(_ label: String,
                          keyPath: WritableKeyPath<TerminalTheme, TerminalTheme.RGB>,
                          showsDivider: Bool = true) -> some View {
        SettingsRow(label, showsDivider: showsDivider) {
            HStack(spacing: 8) {
                ColorPicker("", selection: colorBinding(keyPath), supportsOpacity: false)
                    .labelsHidden()
                Text(draft[keyPath: keyPath].hex)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 72, alignment: .leading)
            }
        }
    }

    private func colorRow(_ label: String,
                          optionalKeyPath: WritableKeyPath<TerminalTheme, TerminalTheme.RGB?>,
                          fallbackKeyPath: KeyPath<TerminalTheme, TerminalTheme.RGB>,
                          showsDivider: Bool = true) -> some View {
        let current = draft[keyPath: optionalKeyPath] ?? draft[keyPath: fallbackKeyPath]
        return SettingsRow(label, showsDivider: showsDivider) {
            HStack(spacing: 8) {
                ColorPicker("", selection: Binding(
                    get: { current.color },
                    set: { newValue in
                        draft[keyPath: optionalKeyPath] = TerminalTheme.RGB(nsColor: NSColor(newValue))
                    }
                ), supportsOpacity: false)
                .labelsHidden()
                Text(current.hex)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 72, alignment: .leading)
            }
        }
    }

    private func colorBinding(_ keyPath: WritableKeyPath<TerminalTheme, TerminalTheme.RGB>) -> Binding<Color> {
        Binding(
            get: { draft[keyPath: keyPath].color },
            set: { draft[keyPath: keyPath] = TerminalTheme.RGB(nsColor: NSColor($0)) }
        )
    }

    private func ansiBinding(_ index: Int) -> Binding<Color> {
        Binding(
            get: { draft.ansi[index].color },
            set: { draft.ansi[index] = TerminalTheme.RGB(nsColor: NSColor($0)) }
        )
    }
}

// MARK: - 导入预览

struct ThemeImportPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let document: TermFlowThemeDocument
    let onInstall: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("导入主题预览")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)

            VStack(alignment: .leading, spacing: 4) {
                infoRow("名称", document.name)
                infoRow("作者", document.author.isEmpty ? "未提供" : document.author)
                infoRow("来源", document.source.isEmpty ? "未提供" : document.source)
                infoRow("格式版本", "\(document.formatVersion)")
                infoRow("内容", contentsDescription)
            }

            if let theme = document.theme {
                TerminalThemePreview(theme: theme)
            }

            if let rules = document.highlightRules {
                VStack(alignment: .leading, spacing: 6) {
                    Text("将导入 \(rules.count) 条高亮规则")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Text(rules.prefix(8).map(\.name).joined(separator: "、")
                         + (rules.count > 8 ? " 等" : ""))
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(3)
                }
            }

            Text("导入不会覆盖当前主题或现有规则；确认后将安装为新的自定义主题，规则追加到当前规则集。文件只包含数据，不会执行任何脚本或命令。")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("安装") {
                    onInstall()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 560)
        .background(TermFlowPalette.panelBackground)
    }

    private var contentsDescription: String {
        switch (document.theme != nil, document.highlightRules != nil) {
        case (true, true): return "颜色主题 + 高亮规则"
        case (true, false): return "仅颜色主题"
        case (false, true): return "仅高亮规则"
        case (false, false): return "无"
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: 64, alignment: .leading)
            Text(value)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer()
        }
    }
}
