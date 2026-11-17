import Foundation
import Darwin
import IOKit

/// 发现到的串口设备（元数据缺失时回退为设备节点名称）
struct SerialPortInfo: Identifiable, Hashable, Sendable {
    let path: String
    var displayName: String
    var vendorName: String? = nil
    var productName: String? = nil
    var usbVID: Int? = nil
    var usbPID: Int? = nil
    var serialNumber: String? = nil

    var id: String { path }
    var isUSB: Bool { usbVID != nil || usbPID != nil }
}

/// 串口路径状态（枚举结果 ≠ 可用状态）
enum SerialPortState: Equatable, Sendable {
    /// 节点存在且实际打开成功
    case available
    /// 节点存在，但权限不足 / 被占用 / 打开失败
    case inaccessible
    /// 配置保存的路径当前不存在（设备已拔出）
    case missing
}

/// 串口枚举：
/// - 通过 IOKit `IOSerialBSDClient` 获取 callout 设备（`/dev/cu.*`）与 USB 元数据；
/// - 不把 `/dev/tty.*` 列为推荐设备（仍允许手动输入）；
/// - IOKit 无结果时回退为 /dev 目录扫描，保证老环境可用。
enum SerialPortEnumerator {

    static func enumerate() -> [SerialPortInfo] {
        let iokitDevices = enumerateViaIOKit()
        if !iokitDevices.isEmpty { return iokitDevices }
        return scanDevDirectory()
    }

    /// 兼容旧调用：仅返回路径（cu.* 优先）
    static func availablePorts() -> [String] {
        enumerate().map(\.path)
    }

    /// 端口存在且当前可打开（不实际占用：打开后立即关闭）
    static func isAvailable(_ path: String) -> Bool {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return false }
        let descriptor = open(path, O_RDWR | O_NONBLOCK | O_NOCTTY)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    /// 三态：可用 / 不可访问 / 未连接（用于编辑页状态提示，不写入配置）
    static func state(for path: String) -> SerialPortState {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return .missing }
        return isAvailable(path) ? .available : .inaccessible
    }

    // MARK: - IOKit

    private static func enumerateViaIOKit() -> [SerialPortInfo] {
        guard let matching = IOServiceMatching("IOSerialBSDClient") else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var byPath: [String: SerialPortInfo] = [:]
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            guard let callout = stringProperty(service, "IOCalloutDevice"),
                  callout.hasPrefix("/dev/") else { continue }
            let ttyName = stringProperty(service, "IOTTYDevice")
            let usb = usbMetadata(startingAt: service)
            let name = usb.productName ?? ttyName ?? (callout as NSString).lastPathComponent
            let info = SerialPortInfo(
                path: callout,
                displayName: name,
                vendorName: usb.vendorName,
                productName: usb.productName,
                usbVID: usb.vid,
                usbPID: usb.pid,
                serialNumber: usb.serial
            )
            byPath[callout] = info
        }
        return byPath.values.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    private static func scanDevDirectory() -> [SerialPortInfo] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        return names
            .filter { $0.hasPrefix("cu.") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { name in
                SerialPortInfo(path: "/dev/" + name,
                               displayName: String(name.dropFirst(3)))
            }
    }

    private static func stringProperty(_ entry: io_registry_entry_t, _ key: String) -> String? {
        guard let value = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String, !value.isEmpty else { return nil }
        return value
    }

    /// 向上遍历父节点（最多 8 层）取 USB 描述；取不到就留空，不猜测型号
    private static func usbMetadata(startingAt entry: io_registry_entry_t)
        -> (vendorName: String?, productName: String?, vid: Int?, pid: Int?, serial: String?) {
        var current = entry
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }

        for _ in 0..<8 {
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS,
                  parent != 0 else { break }
            IOObjectRelease(current)
            current = parent

            let vendor = stringProperty(current, "USB Vendor Name")
            let product = stringProperty(current, "USB Product Name")
            let serial = stringProperty(current, "USB Serial Number")
            let vid = intProperty(current, "idVendor")
            let pid = intProperty(current, "idProduct")
            if vendor != nil || product != nil || vid != nil || pid != nil || serial != nil {
                return (vendor, product, vid, pid, serial)
            }
        }
        return (nil, nil, nil, nil, nil)
    }

    private static func intProperty(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        guard let value = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber else { return nil }
        return value.intValue
    }
}
