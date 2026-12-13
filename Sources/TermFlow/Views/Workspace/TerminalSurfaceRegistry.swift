import AppKit
import os
import SwiftTerm

/// SSH Terminal Surface 复用登记表（方案 A / A3）
///
/// 背景：SSH Session 与 Shell 生命周期独立于 SwiftUI View；此前 TerminalView（NSView）
/// 随标签切换销毁，VT 网格与滚动历史一并丢失。本表在视图拆卸后强引用 NSView，
/// 切回时原位复用——屏幕、滚动历史、备用屏状态随 NSView 存续。
///
/// 约束：
/// - 按 sessionID 分组；session 用 weak 持有（会话释放 → 惰性清理）
/// - 每个会话最多保留 2 块 detached Surface，超出按 LRU 淘汰；淘汰前必须摘掉该 Surface 的
///   输出订阅 token（否则订阅闭包会继续向已释放视图投递）
/// - 只复用 `window == nil` 且未挂载的 Surface —— 绝不抢占其他窗口正在使用的 NSView
/// - 多窗口同一会话：各自持有独立 Surface + 独立 token 订阅，互不覆盖
@MainActor
final class TerminalSurfaceRegistry {

    static let shared = TerminalSurfaceRegistry()

    static let log = Logger(subsystem: "com.termflow.mac", category: "terminal-surface")

    /// 一次挂载所需的 Surface 信息（view 与 token 一一对应）
    struct Acquisition {
        let view: TermFlowTerminalView
        let token: UUID
        let reused: Bool
    }

    /// Surface 登记项（token 即 Surface 身份）
    final class Record {
        let token = UUID()
        let sessionID: UUID
        weak var session: TerminalSession?
        let view: TermFlowTerminalView
        /// 是否已挂到某个窗口的视图层级（dismantleNSView 后置 false）
        var isAttached: Bool
        /// 最近一次挂载/拆卸时刻（LRU 淘汰依据）
        var lastUsedAt: Date

        init(session: TerminalSession, view: TermFlowTerminalView, isAttached: Bool) {
            self.sessionID = session.id
            self.session = session
            self.view = view
            self.isAttached = isAttached
            self.lastUsedAt = Date()
        }
    }

    /// 每会话 detached Surface 保留上限。
    ///
    /// 多视图下每个 Shell 是独立的 TerminalSession，各自只挂一块 Surface，理论上 1~2 块就够；
    /// 但同一会话可能同时出现在主窗口与拖出的独立窗口，布局切换时也会短暂多出一块。
    /// 放宽到 8（= 布局上限-1）给这些组合留余量——池子被 LRU 淘汰意味着屏幕历史丢失，
    /// 属于「View 重建不能丢内容」（Task T20）的红线，宁可多留几块。
    private let maxDetachedPerSession = SSHWorkspaceLayout.maxPanes - 1

    private var records: [UUID: Record] = [:]

    /// 当前已挂载到窗口的终端视图（命令编辑器关闭后恢复键盘焦点用）
    func attachedView(for sessionID: UUID) -> TermFlowTerminalView? {
        records.values.first {
            $0.sessionID == sessionID && $0.isAttached && $0.view.window != nil
        }?.view
    }

    private init() {}

    /// 当前仍存活（已建立或曾建立 Surface）的会话，用于主题删除前的引用检查
    var liveSessions: [TerminalSession] {
        var seen = Set<UUID>()
        var result: [TerminalSession] = []
        for record in records.values {
            guard let session = record.session, seen.insert(session.id).inserted else { continue }
            result.append(session)
        }
        return result
    }

    /// 最近活动的已挂载会话（编辑器「应用到当前终端」只改这一个会话）
    var mostRecentlyActiveSession: TerminalSession? {
        records.values
            .filter { $0.isAttached && $0.session != nil }
            .max { $0.lastUsedAt < $1.lastUsedAt }?
            .session
    }

    // MARK: - 挂载 / 拆卸

    /// 取一块可复用 Surface；没有则调用 `build` 新建并登记。
    /// 复用条件：同会话 && 未挂载 && window == nil（即使 superview 非 nil 也可复用，
    /// 复用前主动 removeFromSuperview 解除旧 superview 关系）。
    func acquire(session: TerminalSession, build: () -> TermFlowTerminalView) -> Acquisition {
        prune()
        let siblings = records.values.filter { $0.session === session }
        let reusable = siblings
            .filter { !$0.isAttached && $0.view.window == nil }
            .max { $0.lastUsedAt < $1.lastUsedAt }

        if let reusable {
            // 旧 superview 关系可能残留（SwiftUI 拆卸后窗口已置 nil 但层级未清）——主动解除
            reusable.view.removeFromSuperview()
            reusable.isAttached = true
            reusable.lastUsedAt = Date()
            Self.log.notice("复用 Surface token=\(reusable.token.uuidString, privacy: .public) session=\(session.id.uuidString, privacy: .public)（同会话 Surface 数 \(siblings.count, privacy: .public)）")
            return Acquisition(view: reusable.view, token: reusable.token, reused: true)
        }

        let view = build()
        let record = Record(session: session, view: view, isAttached: true)
        records[record.token] = record
        if !siblings.isEmpty {
            let attached = siblings.filter(\.isAttached).count
            let windowed = siblings.filter { $0.view.window != nil }.count
            // 复用失败必须可诊断：记录同会话 Surface 的挂载/窗口状态，不静默新建
            Self.log.notice("无可复用 Surface session=\(session.id.uuidString, privacy: .public)（同会话 \(siblings.count, privacy: .public) 块，attached=\(attached, privacy: .public)，windowNonNil=\(windowed, privacy: .public)）→ 新建 token=\(record.token.uuidString, privacy: .public)")
        } else {
            Self.log.notice("新建首个 Surface token=\(record.token.uuidString, privacy: .public) session=\(session.id.uuidString, privacy: .public)")
        }
        return Acquisition(view: view, token: record.token, reused: false)
    }

    /// 视图拆卸：Surface 进入 detached 池（不摘订阅——继续接收输出以保持屏幕内容）
    func markDetached(token: UUID) {
        guard let record = records[token] else { return }
        record.isAttached = false
        record.lastUsedAt = Date()
        Self.log.notice("Surface 进入 detached 池 token=\(token.uuidString, privacy: .public) session=\(record.sessionID.uuidString, privacy: .public)")
        evictIfNeeded(sessionID: record.sessionID)
    }

    /// 每会话 detached 数量超限 → 按 LRU 淘汰；淘汰前摘掉对应 token 订阅
    private func evictIfNeeded(sessionID: UUID) {
        var detached = records.values.filter { $0.sessionID == sessionID && !$0.isAttached }
        while detached.count > maxDetachedPerSession {
            detached.sort { $0.lastUsedAt < $1.lastUsedAt }
            let victim = detached.removeFirst()
            Self.log.notice("LRU 淘汰 Surface token=\(victim.token.uuidString, privacy: .public) session=\(sessionID.uuidString, privacy: .public)")
            victim.session?.detachOutputSink(token: victim.token)
            records.removeValue(forKey: victim.token)
        }
    }

    // MARK: - 释放

    /// 会话关闭：摘除其全部 Surface 的输出订阅并释放 NSView
    func purge(sessionID: UUID) {
        let victims = records.values.filter { $0.sessionID == sessionID }
        guard !victims.isEmpty else { return }
        for record in victims {
            record.session?.detachOutputSink(token: record.token)
            records.removeValue(forKey: record.token)
        }
        Self.log.notice("释放会话 \(sessionID.uuidString, privacy: .public) 的全部 Surface：\(victims.count, privacy: .public) 块")
    }

    /// 会话关闭（含分屏 pane）：主会话与全部 pane 一并释放
    func purge(session: TerminalSession) {
        purge(sessionID: session.id)
        for pane in session.panes {
            purge(sessionID: pane.id)
        }
    }

    /// 退出/测试兜底：释放全部登记
    func purgeAll() {
        for record in records.values {
            record.session?.detachOutputSink(token: record.token)
        }
        records.removeAll()
    }

    /// 惰性清理：weak session 已释放（会话对象销毁）的登记项——其订阅已随会话消失
    func prune() {
        let dead = records.values.filter { $0.session == nil }
        guard !dead.isEmpty else { return }
        for record in dead {
            records.removeValue(forKey: record.token)
        }
        Self.log.notice("惰性清理 \(dead.count, privacy: .public) 块失效 Surface（session 已释放）")
    }

    // MARK: - 诊断

    /// 某会话当前登记的 Surface 数量（测试/诊断）
    func surfaceCount(for sessionID: UUID) -> Int {
        records.values.filter { $0.sessionID == sessionID }.count
    }

    /// 某会话当前处于 detached 的 Surface 数量（测试/诊断）
    func detachedSurfaceCount(for sessionID: UUID) -> Int {
        records.values.filter { $0.sessionID == sessionID && !$0.isAttached }.count
    }

    /// 某 Surface 是否仍处于挂载态（测试/诊断）
    func isAttached(token: UUID) -> Bool {
        records[token]?.isAttached ?? false
    }

    /// 某会话当前登记的 Surface 视图（测试/诊断：验证切换后是否复用同一 NSView）
    func surfaceViews(for sessionID: UUID) -> [TermFlowTerminalView] {
        records.values.filter { $0.sessionID == sessionID }.map(\.view)
    }

    /// 指定 token 的 Surface 是否仍在登记（测试/诊断：验证淘汰确实发生）
    func hasSurface(token: UUID) -> Bool {
        records[token] != nil
    }

    /// 当前登记总量（测试/诊断：验证长时间创建/关闭/切换后不持续增长）
    var totalSurfaceCount: Int { records.count }
}
