import SwiftUI

extension View {
    /// 鼠标悬停时显示手型指针，提示当前位置可点击。
    ///
    /// macOS 原生按钮默认保持箭头指针；这里用 macOS 15+ 的 `pointerStyle(.link)`
    /// 显式声明可点击语义。只挂在按钮、菜单、标签、可点击列表行等交互叶子上，
    /// 不要套整块面板，否则空白区域也会变成手型。
    func clickableCursor() -> some View {
        pointerStyle(.link)
    }
}
