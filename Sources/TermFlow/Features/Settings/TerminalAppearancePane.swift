import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - 终端 → 外观与主题（TF-TERMINAL-THEME-02）
//
// 只负责终端内容区域：背景、前景、ANSI 16 色、光标、选区与主题选择。
// 应用外观在「通用 → 外观」，两者完全解耦。
//
// 结构：外观模式 → 真实 SwiftTerm 预览 → 主题库（搜索/筛选/收藏）→ 导入导出。
// 预览与真实 SSH 终端共用 SwiftTerm 渲染与同一套颜色安装流程。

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
    @State private var importPayload: ThemeImportPayload?
    @State private var pendingDeletion: ThemeDeletionCandidate?
    @State private var alertMessage: String?
    @State private var exportKind: TermFlowThemeDocument.ExportKind = .profile
    @State private var shareAfterExport = false

    // 主题库筛选状态（本页内存态，不落盘）
    @State private var searchText = ""
    @State private var appearanceFilter: ThemeAppearanceFilter = .all
    @State private var sourceFilter: ThemeSourceFilter = .all
    @State private var favoritesOnly = false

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
        .sheet(item: $importPayload) { payload in
            ThemeImportPreviewSheet(payload: payload) {
                install(payload)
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
        case .alwaysLight: return "使用你选择的浅色主题"
        case .custom: return "使用你选择的主题"
        }
    }

    // MARK: 真实终端预览

    private var previewSection: some View {
        SettingsGroup("真实终端预览") {
            VStack(alignment: .leading, spacing: 8) {
                TerminalPreviewCard(theme: settings.theme, height: 330)
                Text("由 SwiftTerm 真实渲染：不建立 SSH 连接、不启动 Shell；切换主题只重装颜色并重绘。")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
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

            filterBar

            if filteredDarkThemes.isEmpty && filteredLightThemes.isEmpty {
                emptyState
            } else {
                if !filteredDarkThemes.isEmpty {
                    themeGroup("深色主题", themes: filteredDarkThemes)
                }
                if !filteredLightThemes.isEmpty {
                    themeGroup("浅色主题", themes: filteredLightThemes)
                }
            }

            Text("点击主题立即应用到终端；与当前外观不同的主题会自动切换为「自定义」。")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.horizontal, 4)

            HStack(spacing: 8) {
                Text("共 \(store.allThemes.count) 套主题（内置 \(TerminalTheme.builtins.count) 套，自定义 \(store.customThemes.count) 套，收藏 \(store.favoriteIDs.count) 套）")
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

    private var filterBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    TextField("搜索名称、作者或说明", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                        .buttonStyle(.plain)
                        .clickableCursor()
                    }
                }
                .padding(.horizontal, 9)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(TermFlowPalette.segmentTrack)
                )
                .frame(maxWidth: 260)

                Spacer(minLength: 8)

                Button {
                    favoritesOnly.toggle()
                } label: {
                    Label("只看收藏", systemImage: favoritesOnly ? "star.fill" : "star")
                        .font(.system(size: 12))
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.regular)
                .foregroundStyle(favoritesOnly ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                .clickableCursor()
                .help("只显示已收藏的主题")
            }

            HStack(spacing: 8) {
                Picker("外观", selection: $appearanceFilter) {
                    ForEach(ThemeAppearanceFilter.allCases) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 210)

                SettingsPopup(items: ThemeSourceFilter.allCases,
                              selection: $sourceFilter,
                              width: 150) { $0.title }

                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 4)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 18))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(emptyStateMessage)
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(TermFlowPalette.panelBackground)
        )
    }

    private var emptyStateMessage: String {
        if favoritesOnly { return "还没有收藏符合当前筛选的主题" }
        return searchText.isEmpty ? "没有符合筛选条件的主题" : "没有找到「\(searchText)」"
    }

    private var filteredThemes: [TerminalTheme] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.allThemes.filter { theme in
            if favoritesOnly && !store.isFavorite(id: theme.id) { return false }
            if let appearance = appearanceFilter.appearance, theme.appearance != appearance {
                return false
            }
            if !sourceFilter.matches(theme) { return false }
            guard !query.isEmpty else { return true }
            let haystack = [theme.name, theme.author, theme.themeDescription, theme.license]
                .joined(separator: " ")
                .lowercased()
            return haystack.contains(query)
        }
    }

    private var filteredDarkThemes: [TerminalTheme] {
        filteredThemes.filter { $0.appearance == .dark }
    }

    private var filteredLightThemes: [TerminalTheme] {
        filteredThemes.filter { $0.appearance == .light }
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
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text("\(themes.count)")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer()
            }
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
        let favorite = store.isFavorite(id: theme.id)
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                themeSwatch(theme)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(theme.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(1)
                        Text(theme.appearance.title)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .padding(.horizontal, 5)
                            .frame(height: 16)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(TermFlowPalette.panelSubBackground)
                            )
                        Text(sourceLabel(for: theme))
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(sourceColor(for: theme))
                            .padding(.horizontal, 5)
                            .frame(height: 16)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(sourceColor(for: theme).opacity(0.12))
                            )
                    }
                    Text(theme.themeDescription.isEmpty ? "—" : theme.themeDescription)
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .lineLimit(1)
                    Text(metadataLine(for: theme))
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if active {
                    Label("当前", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(TermFlowPalette.accent)
                }
                Button {
                    store.toggleFavorite(id: theme.id)
                } label: {
                    Image(systemName: favorite ? "star.fill" : "star")
                        .font(.system(size: 12))
                        .foregroundStyle(favorite ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(favorite ? "取消收藏" : "收藏主题")
                .clickableCursor()
                Button("编辑") { edit(theme) }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.regular)
                    .clickableCursor()
                Menu {
                    Button(favorite ? "取消收藏" : "收藏主题") {
                        store.toggleFavorite(id: theme.id)
                    }
                    Button("复制主题") { duplicate(theme) }
                    Divider()
                    Button("导出为 .termflowtheme…") { export(kind: .theme, theme: theme) }
                    Button("导出为 iTerm2 (.itermcolors)…") { exportITermColors(theme: theme) }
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
            .padding(.vertical, 8)
            .frame(minHeight: 64)
            .contentShape(Rectangle())
            .onTapGesture { select(theme) }

            if showsDivider { SettingsDivider() }
        }
    }

    private func sourceLabel(for theme: TerminalTheme) -> String {
        if theme.isBuiltIn { return "内置" }
        switch theme.source {
        case "itermcolors": return "iTerm2 导入"
        case "imported", "export": return "导入"
        default: return "自定义"
        }
    }

    private func sourceColor(for theme: TerminalTheme) -> Color {
        if theme.isBuiltIn { return TermFlowPalette.textTertiary }
        return TermFlowPalette.accent
    }

    private func metadataLine(for theme: TerminalTheme) -> String {
        var parts: [String] = []
        if !theme.author.isEmpty { parts.append("作者 \(theme.author)") }
        if !theme.license.isEmpty { parts.append("许可 \(theme.license)") }
        parts.append("v\(theme.version)")
        return parts.joined(separator: " · ")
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
                    Button("导出…") { export(kind: exportKind, theme: settings.theme) }
                        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                        .controlSize(.regular)
                        .clickableCursor()
                }
            }
            SettingsRow("导出 iTerm2 主题",
                        subtitle: "生成标准 .itermcolors，可被 iTerm2 直接导入") {
                Button {
                    exportITermColors(theme: settings.theme)
                } label: {
                    Label("导出 .itermcolors…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.regular)
                .clickableCursor()
            }
            SettingsRow("导入主题",
                        subtitle: "支持 .itermcolors、.termflowtheme 与 JSON 主题文件；先预览再安装",
                        showsDivider: false) {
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

    private func export(kind: TermFlowThemeDocument.ExportKind, theme: TerminalTheme) {
        let document = TermFlowThemeDocument.make(kind: kind,
                                                  name: theme.name,
                                                  theme: theme,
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

    private func exportITermColors(theme: TerminalTheme) {
        let panel = NSSavePanel()
        panel.title = "导出 iTerm2 主题"
        panel.prompt = "导出"
        panel.allowedContentTypes = [itermColorsFileType]
        panel.nameFieldStringValue = ITermColorsCodec.suggestedFileName(for: theme)
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try ITermColorsCodec.encode(theme)
            try data.write(to: url, options: .atomic)
            shareAfterExport = true
            offerShare(url)
        } catch {
            alertMessage = "导出 iTerm2 主题失败：\(error.localizedDescription)"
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

    private var itermColorsFileType: UTType {
        UTType(filenameExtension: "itermcolors") ?? .xml
    }

    // MARK: 导入

    private func importTheme() {
        let panel = NSOpenPanel()
        panel.title = "导入主题"
        panel.prompt = "导入"
        panel.allowedContentTypes = [itermColorsFileType, themeFileType, .json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            importPayload = try ThemeImportLoader.load(url: url, store: store)
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    private func install(_ payload: ThemeImportPayload) {
        importPayload = nil
        var summary: [String] = []

        if let theme = payload.theme {
            let result = store.importTheme(theme)
            if result.isDuplicate {
                // 同名同色：视为重复导入，不新增副本
                summary.append("主题已存在（\(result.theme.name)），未重复安装")
            } else {
                select(result.theme)
                if result.renamed {
                    summary.append("名称冲突，已保存为「\(result.theme.name)」")
                } else {
                    summary.append("已安装主题「\(result.theme.name)」")
                }
            }
        }

        if let rules = payload.highlightRules, !rules.isEmpty {
            // appendImported 会重新生成本地 id，并按内容去重，不覆盖已有规则
            let result = HighlightRulesStore.shared.appendImported(rules)
            var text = "新增 \(result.added) 条规则"
            if result.skipped > 0 { text += "，跳过 \(result.skipped) 条重复规则" }
            summary.append(text)
        }

        alertMessage = summary.isEmpty ? "文件中没有可导入的内容" : summary.joined(separator: "；")
    }
}

// MARK: - 筛选类型

private enum ThemeAppearanceFilter: String, CaseIterable, Identifiable {
    case all, dark, light

    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "全部"
        case .dark: return "深色"
        case .light: return "浅色"
        }
    }
    var appearance: TerminalTheme.Appearance? {
        switch self {
        case .all: return nil
        case .dark: return .dark
        case .light: return .light
        }
    }
}

private enum ThemeSourceFilter: String, CaseIterable, Identifiable {
    case all, builtin, custom, imported

    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "全部来源"
        case .builtin: return "内置主题"
        case .custom: return "自定义主题"
        case .imported: return "导入主题"
        }
    }
    func matches(_ theme: TerminalTheme) -> Bool {
        switch self {
        case .all: return true
        case .builtin: return theme.isBuiltIn
        case .custom:
            return !theme.isBuiltIn
                && !["itermcolors", "imported", "export"].contains(theme.source)
        case .imported:
            return !theme.isBuiltIn
                && ["itermcolors", "imported", "export"].contains(theme.source)
        }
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

// MARK: - 导入载荷（.itermcolors / .termflowtheme / JSON）

struct ThemeImportPayload: Identifiable {
    let id = UUID()
    var theme: TerminalTheme?
    var highlightRules: [HighlightRule]?
    var title: String
    var author: String
    var license: String
    var sourceLabel: String
    var formatLabel: String
    var notes: [String]
    var suggestedName: String
    var duplicateName: String?

    var hasTheme: Bool { theme != nil }
    var hasRules: Bool { (highlightRules?.count ?? 0) > 0 }
}

@MainActor
enum ThemeImportLoader {
    static func load(url: URL, store: TerminalThemeStore) throws -> ThemeImportPayload {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "itermcolors":
            return try loadITermColors(url: url, store: store)
        case "termflowtheme":
            return try loadTermFlowDocument(url: url, store: store)
        default:
            // .json：先按 .termflowtheme 解析（旧 JSON 主题文件也可能直接是 TerminalTheme）
            if let payload = try? loadTermFlowDocument(url: url, store: store) {
                return payload
            }
            return try loadPlainThemeJSON(url: url, store: store)
        }
    }

    private static func loadITermColors(url: URL,
                                        store: TerminalThemeStore) throws -> ThemeImportPayload {
        let data = try Data(contentsOf: url)
        let fallback = url.deletingPathExtension().lastPathComponent
        let (theme, notes) = try ITermColorsCodec.decodeWithNotes(data: data, fallbackName: fallback)
        return makePayload(theme: theme,
                           rules: nil,
                           formatLabel: "iTerm2 .itermcolors",
                           sourceLabel: "iTerm2 文件 · \(url.lastPathComponent)",
                           notes: notes,
                           store: store)
    }

    private static func loadTermFlowDocument(url: URL,
                                             store: TerminalThemeStore) throws -> ThemeImportPayload {
        let document = try ThemeDocumentFile.load(from: url)
        let notes: [String] = []
        if let theme = document.theme, theme.ansi.count != 16 {
            throw ThemeDocumentError.invalidTheme("ANSI 调色板必须包含 16 色")
        }
        return makePayload(theme: document.theme,
                           rules: document.highlightRules,
                           formatLabel: ".termflowtheme v\(document.formatVersion)",
                           sourceLabel: "TermFlow 文件 · \(url.lastPathComponent)",
                           notes: notes,
                           fallbackName: document.name,
                           store: store)
    }

    private static func loadPlainThemeJSON(url: URL,
                                           store: TerminalThemeStore) throws -> ThemeImportPayload {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let theme: TerminalTheme
        do {
            theme = try decoder.decode(TerminalTheme.self, from: data)
        } catch {
            // 兼容旧版本导出的数值日期（默认 dateDecodingStrategy）
            do {
                theme = try JSONDecoder().decode(TerminalTheme.self, from: data)
            } catch {
                throw ThemeDocumentError.invalidJSON(error.localizedDescription)
            }
        }
        return makePayload(theme: theme,
                           rules: nil,
                           formatLabel: "JSON 主题",
                           sourceLabel: "JSON 文件",
                           notes: [],
                           fallbackName: url.deletingPathExtension().lastPathComponent,
                           store: store)
    }

    private static func makePayload(theme: TerminalTheme?,
                                    rules: [HighlightRule]?,
                                    formatLabel: String,
                                    sourceLabel: String,
                                    notes: [String],
                                    fallbackName: String? = nil,
                                    store: TerminalThemeStore) -> ThemeImportPayload {
        var finalTheme = theme
        if let theme {
            var copy = theme
            if copy.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                copy.name = fallbackName ?? "导入主题"
            }
            finalTheme = copy
        }
        let duplicate = finalTheme.flatMap { store.paletteDuplicate(of: $0) }
        let suggested = finalTheme.map { store.uniqueName(basedOn: $0.name) } ?? "导入主题"
        return ThemeImportPayload(
            theme: finalTheme,
            highlightRules: rules,
            title: finalTheme?.name ?? (fallbackName ?? "导入主题"),
            author: finalTheme?.author ?? "",
            license: finalTheme?.license ?? "",
            sourceLabel: sourceLabel,
            formatLabel: formatLabel,
            notes: notes,
            suggestedName: suggested,
            duplicateName: duplicate?.name
        )
    }
}

// MARK: - 主题编辑器

struct TerminalThemeEditor: View {
    @Environment(\.dismiss) private var dismiss

    @State private var draft: TerminalTheme
    @State private var original: TerminalTheme
    /// 编辑器内「应用到当前终端」的目标会话 id（通过 Registry 解析，不持有强引用）
    @State private var appliedSessionID: UUID?
    @State private var originalOverride: String?
    @State private var applyStatus: String = "仅预览：修改不会影响任何已打开的终端"
    let isNew: Bool
    let onSave: (TerminalTheme) -> Void

    private var appliedSession: TerminalSession? {
        guard let appliedSessionID else { return nil }
        return TerminalSurfaceRegistry.shared.liveSessions.first { $0.id == appliedSessionID }
    }

    init(theme: TerminalTheme, isNew: Bool, onSave: @escaping (TerminalTheme) -> Void) {
        _draft = State(initialValue: theme)
        _original = State(initialValue: theme)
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
                    previewSection
                    colors
                    ansiPalette
                    contrastSection
                    Text("颜色修改会立即反映到上方真实终端预览；「应用到当前终端」只影响当前会话，保存后才会写入主题库。内置主题不会被覆盖。")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                .padding(20)
            }
            .scrollContentBackground(.hidden)
            .background(TermFlowPalette.panelBackground)
            SettingsDivider()
            footer
        }
        .frame(width: 720, height: 780)
        .background(TermFlowPalette.panelBackground)
        .onDisappear { revertAppliedTheme(preserveSession: false) }
    }

    private var header: some View {
        HStack {
            Text(isNew ? "新建终端主题" : "编辑终端主题")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer()
            if isNew {
                Text("基于内置主题的副本")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 52)
    }

    private var previewSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("真实终端实时预览")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Spacer()
                Button("应用到当前终端") {
                    applyToCurrentTerminal()
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.regular)
                .clickableCursor()
                .disabled(appliedSession != nil)
                if appliedSession != nil {
                    Button("撤销应用") { revertAppliedTheme(preserveSession: true) }
                        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                        .controlSize(.regular)
                        .clickableCursor()
                }
            }
            TerminalPreviewCard(theme: draft, height: 240)
            Text(applyStatus)
                .font(.system(size: 11))
                .foregroundStyle(appliedSession == nil
                                 ? TermFlowPalette.textTertiary
                                 : TermFlowPalette.accent)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button("还原修改") {
                draft = original
                if let session = appliedSession {
                    storeTransient(original, for: session)
                }
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            .controlSize(.regular)
            .clickableCursor()
            Button("重新载入已保存版本") {
                let stored = TerminalThemeStore.shared.customThemes.first { $0.id == original.id }
                let reloaded = stored ?? original
                draft = reloaded
                if let session = appliedSession {
                    storeTransient(reloaded, for: session)
                }
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            .controlSize(.regular)
            .clickableCursor()

            Spacer()

            Text("自定义主题只保存在本机，可通过导出分享。")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Button("取消") {
                revertAppliedTheme(preserveSession: false)
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            Button("保存") {
                let session = appliedSession
                revertAppliedTheme(preserveSession: false)
                var saved = draft
                saved.updatedAt = Date()
                onSave(saved)
                if let session {
                    // 用户显式应用过的会话继续显示保存后的主题
                    session.themeOverrideID = saved.id
                }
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

    // MARK: 应用到当前终端（仅该会话，不改其他 SSH 会话）

    private func applyToCurrentTerminal() {
        guard let session = TerminalSurfaceRegistry.shared.mostRecentlyActiveSession else {
            applyStatus = "当前没有已打开的终端会话，修改只在预览中生效"
            return
        }
        appliedSessionID = session.id
        originalOverride = session.themeOverrideID
        storeTransient(draft, for: session)
        applyStatus = "已应用到当前终端（仅此会话）；取消或保存后会结束临时预览"
    }

    private func storeTransient(_ theme: TerminalTheme, for session: TerminalSession) {
        let previewID = "preview-" + theme.id
        TerminalThemeStore.shared.setTransient(theme, id: previewID)
        session.themeOverrideID = previewID
    }

    /// 结束编辑器内的临时应用；`preserveSession` 为 true 时只恢复为“仅预览”状态
    private func revertAppliedTheme(preserveSession: Bool) {
        guard let session = appliedSession else {
            appliedSessionID = nil
            originalOverride = nil
            return
        }
        if let originalOverride {
            session.themeOverrideID = originalOverride
        } else {
            session.themeOverrideID = nil
        }
        TerminalThemeStore.shared.clearTransient(id: "preview-" + draft.id)
        appliedSessionID = nil
        originalOverride = nil
        if preserveSession {
            applyStatus = "仅预览：修改不会影响任何已打开的终端"
        }
    }
}

// MARK: - 导入预览

struct ThemeImportPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let payload: ThemeImportPayload
    let onInstall: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("导入主题预览")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                Text(payload.formatLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .padding(.horizontal, 6)
                    .frame(height: 18)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(TermFlowPalette.panelSubBackground)
                    )
            }

            VStack(alignment: .leading, spacing: 4) {
                infoRow("名称", payload.title)
                infoRow("作者", payload.author.isEmpty ? "未提供" : payload.author)
                infoRow("许可", payload.license.isEmpty ? "未提供" : payload.license)
                infoRow("来源", payload.sourceLabel)
                infoRow("内容", contentsDescription)
            }

            if let duplicate = payload.duplicateName {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                    Text("主题库已存在同名同色主题「\(duplicate)」，安装时会跳过，不会重复添加。")
                        .font(.system(size: 11))
                    Spacer()
                }
                .foregroundStyle(TermFlowPalette.statusWarn)
            } else if payload.suggestedName != payload.title {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11))
                    Text("名称与现有主题冲突，将以「\(payload.suggestedName)」安装。")
                        .font(.system(size: 11))
                    Spacer()
                }
                .foregroundStyle(TermFlowPalette.textSecondary)
            }

            if let theme = payload.theme {
                colorChips(theme)
                ansiSwatches(theme)
                TerminalPreviewCard(theme: theme, height: 320)
            }

            if !payload.notes.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("已自动补全")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    ForEach(payload.notes, id: \.self) { note in
                        Text("· \(note)")
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                }
            }

            if let rules = payload.highlightRules {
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
                .disabled(payload.theme == nil && !payload.hasRules)
            }
        }
        .padding(22)
        .frame(width: 640)
        .background(TermFlowPalette.panelBackground)
    }

    private var contentsDescription: String {
        switch (payload.theme != nil, payload.highlightRules != nil) {
        case (true, true): return "颜色主题 + 高亮规则"
        case (true, false): return "仅颜色主题"
        case (false, true): return "仅高亮规则"
        case (false, false): return "无"
        }
    }

    private func colorChips(_ theme: TerminalTheme) -> some View {
        HStack(spacing: 12) {
            chip("背景", theme.background)
            chip("前景", theme.foreground)
            chip("光标", theme.cursor)
            chip("选区", theme.selection)
            Spacer()
        }
    }

    private func chip(_ title: String, _ rgb: TerminalTheme.RGB) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 3)
                .fill(rgb.color)
                .frame(width: 16, height: 16)
                .overlay(
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(Color.black.opacity(0.18))
                )
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text(rgb.hex)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
    }

    private func ansiSwatches(_ theme: TerminalTheme) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("ANSI 16 色")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            HStack(spacing: 3) {
                ForEach(Array(theme.ansi.enumerated()), id: \.offset) { index, rgb in
                    VStack(spacing: 3) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(rgb.color)
                            .frame(height: 16)
                        Text("\(index)")
                            .font(.system(size: 8))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                }
            }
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
