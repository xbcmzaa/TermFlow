import SwiftUI

// MARK: - 预置详情弹窗包装（快捷栏 / 管理页共用）

struct PresetDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    let preset: PresetCommand
    var vendor: DeviceVendor?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                TermFlowIconButton(systemImage: "xmark", help: "关闭") { dismiss() }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            PresetDetailView(preset: preset, vendor: vendor)
                .padding(.horizontal, 12)
                .padding(.bottom, 14)
        }
        .background(TermFlowPalette.windowBackground)
    }
}
