import Foundation
@testable import TermFlow

// MARK: - B2：网络知识库「应有内容」参照
//
// B1 的 TCR-1 判据是「面板 == 旧路径」。B2 起，**设备会话的面板会刻意多出厂商知识库**，
// 因此该判据在设备会话上不再成立，必须改为：
//
//     面板 == 旧路径 + 该上下文下可见的网络知识命令（追加在末尾）
//
// 本文件只提供后半段的独立参照 —— 直接调用**生产 Adapter**（`NetworkKnowledgeAdapter`）
// 产出应有条目，避免在测试里复刻厂商门 / 模式门（复刻会掩盖真实回归）。
// 门禁本身（环境 + 厂商 + 厂商事实等级）同样调用生产实现 `QuickCommandPanelModel.networkVendor(for:)`，
// 不在测试里另写一套判定。

enum VendorKnowledgeTestSupport {

    /// 该上下文下面板应**追加**的网络知识命令 ID（顺序 = Adapter 树遍历序）
    @MainActor
    static func visibleNetworkIDs(_ context: CommandCenterContext?) -> [String] {
        guard let context, context.isConnected,
              let vendor = QuickCommandPanelModel.networkVendor(for: context) else { return [] }
        let nodes = NetworkCommandRepository.loadCommands(for: vendor)
        return NetworkKnowledgeAdapter(vendor: vendor, commands: nodes)
            .entries(context: context)
            .map(\.id)
    }

    /// 该上下文下可见的网络知识命令（完整对象，供字段级断言）
    @MainActor
    static func visibleNetworkCommands(_ context: CommandCenterContext?) -> [UnifiedCommand] {
        guard let context, context.isConnected,
              let vendor = QuickCommandPanelModel.networkVendor(for: context) else { return [] }
        let nodes = NetworkCommandRepository.loadCommands(for: vendor)
        return NetworkKnowledgeAdapter(vendor: vendor, commands: nodes).entries(context: context)
    }
}
