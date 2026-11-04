import SwiftUI

/// 设置页：外观（字体/字号/主题/光标）
struct SettingsView: View {
    @ObservedObject private var settings = TerminalSettings.shared
    @State private var monoFamilies: [String] = []

    var body: some View {
        Form {
            Section("外观") {
                Picker("模式", selection: $settings.appearance) {
                    Text("跟随系统").tag("system")
                    Text("深色").tag("dark")
                    Text("浅色").tag("light")
                }
            }

            Section("终端") {
                Picker("字体", selection: $settings.fontName) {
                    ForEach(fontOptions, id: \.self) { family in
                        Text(family).tag(family)
                    }
                }
                .onAppear {
                    if monoFamilies.isEmpty {
                        monoFamilies = TerminalSettings.monospacedFontFamilies()
                        if !monoFamilies.contains(settings.fontName) {
                            monoFamilies.insert(settings.fontName, at: 0)
                        }
                    }
                }

                Picker("字号", selection: $settings.fontSize) {
                    ForEach([10.0, 11, 12, 13, 14, 15, 16, 18, 20, 24], id: \.self) { size in
                        Text("\(Int(size)) pt").tag(size)
                    }
                }

                Picker("光标", selection: $settings.cursorStyle) {
                    Text("块状").tag("block")
                    Text("竖线").tag("bar")
                    Text("下划线").tag("underline")
                }
            }

            Section("配色主题") {
                Picker("主题", selection: $settings.themeID) {
                    ForEach(TerminalTheme.builtins) { theme in
                        Text(theme.name).tag(theme.id)
                    }
                }
                .pickerStyle(.radioGroup)
            }

            Section("安全") {
                Toggle("Touch ID 保护已保存密码", isOn: $settings.useTouchID)
                Text("开启后新保存的密码需要 Touch ID 或开机密码验证才能读取；验证在后台进行，不阻塞界面。旧密码会在下次读取时自动迁移。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 380, height: 400)
    }

    private var fontOptions: [String] {
        monoFamilies.isEmpty ? [settings.fontName] : monoFamilies
    }
}
