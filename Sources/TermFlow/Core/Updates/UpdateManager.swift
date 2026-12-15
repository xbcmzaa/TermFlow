import AppKit
import Sparkle

// MARK: - 应用内更新（TF-AUTO-UPDATE-01）
//
// 职责边界：
//  - 只负责把 Sparkle 的更新流程暴露给 SwiftUI（版本、状态、开关、手动检查）；
//  - 版本比较、Appcast 解析、下载、EdDSA 校验、解压、替换与重启全部交给 Sparkle 2；
//  - 不在此处发起任何网络请求，也不读取/保存任何签名私钥。
//
// 说明：Sparkle 的 EdDSA 签名只保证「更新包来自持有私钥的开发者」，与 Apple
// Developer ID 代码签名 / 公证是两套独立机制；本类不对 Gatekeeper 状态作任何假设。

/// 关于页展示的更新状态快照。
enum AppUpdateStatus: Equatable {
    case idle
    case checking
    case upToDate(checkedAt: Date?)
    case updateAvailable(version: String, title: String?)
    case downloading(version: String)
    case readyToInstall(version: String)
    case failed(String)

    var summary: String {
        switch self {
        case .idle:
            return "可随时检查 GitHub Releases 更新源"
        case .checking:
            return "正在检查更新…"
        case .upToDate:
            return "已是最新版本"
        case .updateAvailable(let version, _):
            return "发现新版本 \(version)"
        case .downloading(let version):
            return "正在下载 \(version)…"
        case .readyToInstall(let version):
            return "更新 \(version) 已下载，等待安装"
        case .failed(let message):
            return message
        }
    }

    var isChecking: Bool {
        if case .checking = self { return true }
        return false
    }

    var availableVersion: String? {
        switch self {
        case .updateAvailable(let version, _), .downloading(let version), .readyToInstall(let version):
            return version
        case .idle, .checking, .upToDate, .failed:
            return nil
        }
    }
}

@MainActor
final class UpdateManager: NSObject, ObservableObject {
    static let shared = UpdateManager()

    /// 项目主页（关于页「项目仓库」入口；更新源由 Info.plist 的 SUFeedURL 决定）
    static let repositoryURL = URL(string: "https://github.com/xbcmzaa/TermFlow")!

    @Published private(set) var status: AppUpdateStatus = .idle
    @Published private(set) var lastCheckDate: Date?
    @Published private(set) var automaticallyChecksForUpdates = false
    @Published private(set) var automaticallyDownloadsUpdates = false
    @Published private(set) var allowsAutomaticUpdates = false

    /// Sparkle 控制器按需创建：`swift run` 的裸二进制没有更新配置，不应初始化更新器。
    private var controller: SPUStandardUpdaterController?
    private var started = false

    private override init() {
        super.init()
    }

    // MARK: - 版本信息

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
    }

    /// 正式 .app 包内才启用更新：开发构建（裸二进制）没有 SUFeedURL / SUPublicEDKey。
    var isConfigured: Bool {
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String else {
            return false
        }
        return !feed.isEmpty && !key.isEmpty
    }

    var feedURLString: String? {
        Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String
    }

    var isSessionInProgress: Bool {
        controller?.updater.sessionInProgress ?? false
    }

    // MARK: - 生命周期

    /// 应用启动后调用一次。Sparkle 会在后台按 SUScheduledCheckInterval 调度检查，
    /// 不在启动路径上阻塞主界面，也不会在用户未确认时强制安装。
    func startIfNeeded() {
        guard !started else { return }
        guard isConfigured else {
            DiagnosticLog.debug(.app, event: "update.skipped",
                                message: "未配置 SUFeedURL / SUPublicEDKey，跳过更新器启动")
            return
        }
        started = true
        makeController().startUpdater()
        refreshSettings()
        DiagnosticLog.info(.app, event: "update.start",
                           message: "启动 Sparkle 更新器（自动检查：\(automaticallyChecksForUpdates)）")
    }

    // MARK: - 用户操作

    /// 手动检查更新：校验失败 / 有新版本 / 已是最新均由 Sparkle 原生界面反馈。
    func checkForUpdates() {
        guard isConfigured else {
            status = .failed("当前构建未嵌入更新源（开发构建不支持应用内更新）")
            return
        }
        startIfNeeded()
        status = .checking
        DiagnosticLog.info(.app, event: "update.manual_check", message: "用户手动检查更新")
        makeController().checkForUpdates(nil)
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        startIfNeeded()
        guard let updater = controller?.updater else { return }
        updater.automaticallyChecksForUpdates = enabled
        refreshSettings()
    }

    func setAutomaticallyDownloadsUpdates(_ enabled: Bool) {
        startIfNeeded()
        guard let updater = controller?.updater, updater.allowsAutomaticUpdates else { return }
        updater.automaticallyDownloadsUpdates = enabled
        refreshSettings()
    }

    // MARK: - 内部

    private func makeController() -> SPUStandardUpdaterController {
        if let controller {
            return controller
        }
        let created = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: self,
            userDriverDelegate: self
        )
        controller = created
        return created
    }

    private func refreshSettings() {
        guard let updater = controller?.updater else { return }
        automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
        allowsAutomaticUpdates = updater.allowsAutomaticUpdates
        lastCheckDate = updater.lastUpdateCheckDate
    }
}

// MARK: - Sparkle 回调
//
// Sparkle 在主线程回调，但协议本身未标注 MainActor：这里只把 Sendable 的快照值
// 带回主 Actor，避免在 Swift 6 并发检查下跨线程传递 NSObject。

extension UpdateManager: SPUUpdaterDelegate {
    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        let title = item.title
        Task { @MainActor [weak self] in
            self?.status = .updateAvailable(version: version, title: title)
            DiagnosticLog.info(.app, event: "update.found", message: "发现新版本 \(version)")
        }
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.status = .upToDate(checkedAt: self.lastCheckDate ?? Date())
            self.refreshSettings()
            DiagnosticLog.info(.app, event: "update.up_to_date", message: "当前已是最新版本")
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in
            self?.status = .failed(message)
        }
    }

    nonisolated func updater(_ updater: SPUUpdater,
                             userDidMake choice: SPUUserUpdateChoice,
                             forUpdate item: SUAppcastItem,
                             state: SPUUserUpdateState) {
        let version = item.displayVersionString
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch choice {
            case .install:
                self.status = .downloading(version: version)
            case .dismiss, .skip:
                // 用户推迟 / 跳过：不自动安装，保留当前版本。
                if self.status.availableVersion != nil {
                    self.status = .idle
                }
            @unknown default:
                break
            }
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem,
                             with request: NSMutableURLRequest) {
        let version = item.displayVersionString
        Task { @MainActor [weak self] in
            self?.status = .downloading(version: version)
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        Task { @MainActor [weak self] in
            self?.status = .readyToInstall(version: version)
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem,
                             error: Error) {
        let message = "更新下载失败：\(error.localizedDescription)"
        Task { @MainActor [weak self] in
            self?.status = .failed(message)
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        Task { @MainActor [weak self] in
            self?.status = .readyToInstall(version: version)
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
                             error: Error?) {
        let message = error?.localizedDescription
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let message {
                if self.status.isChecking {
                    self.status = .failed(message)
                }
            } else if self.status.isChecking {
                self.status = .upToDate(checkedAt: self.lastCheckDate ?? Date())
            }
            self.refreshSettings()
        }
    }
}

extension UpdateManager: SPUStandardUserDriverDelegate {}
