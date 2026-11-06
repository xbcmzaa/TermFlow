import Foundation
import Darwin

/// 串口枚举（v0.26.0）：
/// macOS 下可主动打开的设备在 `/dev/cu.*`（call-out）；`tty.*` 为拨入侧，
/// 这里只列出 cu.*，避免用户选中后无法写数据。
enum SerialPortEnumerator {

    static func availablePorts() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        return names
            .filter { $0.hasPrefix("cu.") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { "/dev/" + $0 }
    }

    /// 端口存在且当前可打开（不实际占用：打开后立即关闭）
    static func isAvailable(_ path: String) -> Bool {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return false }
        let descriptor = open(path, O_RDWR | O_NONBLOCK | O_NOCTTY)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }
}