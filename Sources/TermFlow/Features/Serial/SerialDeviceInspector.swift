import Foundation
import IOKit

// MARK: - 串口设备快照（v0.34.0）
//
// 只读取系统真实上报的信息；取不到就留空并写明原因，不伪造驱动状态。
// 全部查询在后台线程执行（IOKit 调用为只读），不接触串口读写队列。

struct SerialDeviceSnapshot: Equatable, Sendable {
    let path: String
    /// 设备节点当前是否存在
    let nodeExists: Bool
    let vendorName: String?
    let productName: String?
    let usbVID: Int?
    let usbPID: Int?
    let usbSerialNumber: String?
    let interfaceNumber: Int?
    /// 驱动节点类名（如 AppleUSBPLCOM）
    let driverClass: String?
    /// 驱动绑定标识（如 com.apple.DriverKit-AppleUSBPLCOM）
    let driverBundleID: String?
    let fetchedAt: Date
    /// IOKit 查询失败/元数据缺失原因；nil 表示完整获取
    let failureReason: String?

    var chip: SerialChipIdentity {
        SerialChipDatabase.identify(vid: usbVID, pid: usbPID,
                                    vendorName: vendorName, productName: productName)
    }

    /// 驱动展示名；无法获取时如实返回 nil（UI 显示「无法获取」）
    var driverDisplayName: String? {
        guard let driverBundleID else { return nil }
        if let mapped = SerialDriverCatalog.friendlyName(for: driverBundleID) { return mapped }
        return driverClass.map { "\(driverBundleID)（\($0)）" } ?? driverBundleID
    }

    /// 用于诊断报告的脱敏序列号（保留首尾各 2 位）
    var maskedSerialNumber: String? {
        guard let usbSerialNumber, !usbSerialNumber.isEmpty else { return nil }
        guard usbSerialNumber.count > 4 else { return String(repeating: "•", count: usbSerialNumber.count) }
        return usbSerialNumber.prefix(2) + String(repeating: "•", count: max(4, usbSerialNumber.count - 4)) + usbSerialNumber.suffix(2)
    }

    static func unavailable(path: String, nodeExists: Bool, reason: String, now: Date = Date()) -> SerialDeviceSnapshot {
        SerialDeviceSnapshot(path: path, nodeExists: nodeExists,
                             vendorName: nil, productName: nil,
                             usbVID: nil, usbPID: nil, usbSerialNumber: nil,
                             interfaceNumber: nil, driverClass: nil, driverBundleID: nil,
                             fetchedAt: now, failureReason: reason)
    }
}

/// 驱动标识 → 可读名称。未收录的标识原样展示，不臆测厂商。
enum SerialDriverCatalog {
    static func friendlyName(for bundleID: String) -> String? {
        let id = bundleID.lowercased()
        switch id {
        case "com.apple.driverkit-appleusbplcom":
            return "Apple 系统 PL2303 驱动（DriverKit）"
        case "com.apple.driverkit-appleusbch34x", "com.apple.driver.appleusbch34x":
            return "Apple 系统 CH34x 驱动（DriverKit）"
        case "com.apple.driverkit-appleusbftdi", "com.apple.driver.appleusbftdi":
            return "Apple 系统 FTDI 驱动"
        case "com.apple.driverkit-appleusbserial", "com.apple.driver.usb.serial":
            return "Apple 系统 USB 串口驱动"
        case "com.apple.driver.usb.cdc.acm", "com.apple.driverkit-appleusbcdcacm":
            return "Apple 系统 CDC-ACM 驱动"
        case "com.apple.driver.appleonboardserial":
            return "Apple 主板串口驱动"
        default:
            break
        }
        if id.contains("wch") { return "WCH 官方驱动" }
        if id.contains("ftdi") { return "FTDI 官方驱动" }
        if id.contains("silabs") || id.contains("siliconlabs") { return "Silicon Labs 官方驱动" }
        if id.contains("prolific") { return "Prolific 官方驱动" }
        return nil
    }
}

enum SerialDeviceInspector {

    /// 读取指定设备节点的 USB 描述与驱动绑定信息。
    /// - 不打开设备、不修改任何串口状态；
    /// - 节点不存在或 IOKit 无匹配时返回带原因的空快照（调用方不得据此判定故障）。
    static func inspect(path: String, now: Date = Date()) -> SerialDeviceSnapshot {
        let target = path.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else {
            return .unavailable(path: "", nodeExists: false, reason: "未填写串口路径", now: now)
        }
        guard FileManager.default.fileExists(atPath: target) else {
            return .unavailable(path: target, nodeExists: false,
                                reason: "设备节点不存在（设备已拔出或驱动未创建节点）", now: now)
        }
        guard let node = findSerialService(path: target) else {
            return .unavailable(path: target, nodeExists: true,
                                reason: "未在 IOKit 中找到该节点的 USB 描述（可能是虚拟串口或非 USB 串口）",
                                now: now)
        }
        defer { IOObjectRelease(node) }

        let walk = walkAncestors(startingAt: node, maxDepth: 16)
        let driver = walk.driver
        let usb = walk.usb
        var failureReason: String?
        if usb == nil { failureReason = "未获取到 USB 设备描述（VID/PID 未知）" }
        else if driver == nil { failureReason = "未能读取驱动绑定信息" }

        return SerialDeviceSnapshot(
            path: target,
            nodeExists: true,
            vendorName: usb?.vendorName,
            productName: usb?.productName,
            usbVID: usb?.vid,
            usbPID: usb?.pid,
            usbSerialNumber: usb?.serial,
            interfaceNumber: walk.interfaceNumber,
            driverClass: driver?.className,
            driverBundleID: driver?.bundleID,
            fetchedAt: now,
            failureReason: failureReason
        )
    }

    // MARK: - IOKit

    private static func findSerialService(path: String) -> io_registry_entry_t? {
        guard let matching = IOServiceMatching("IOSerialBSDClient") else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            let callout = stringProperty(service, "IOCalloutDevice")
            let dialin = stringProperty(service, "IODialinDevice")
            if callout == path || dialin == path {
                return service   // 调用方负责释放
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return nil
    }

    private struct DriverInfo {
        let className: String
        let bundleID: String
    }

    private struct USBInfo {
        let vendorName: String?
        let productName: String?
        let vid: Int?
        let pid: Int?
        let serial: String?
    }

    private static func walkAncestors(startingAt entry: io_registry_entry_t, maxDepth: Int)
        -> (driver: DriverInfo?, usb: USBInfo?, interfaceNumber: Int?) {
        var current = entry
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }

        var driver: DriverInfo?
        var usb: USBInfo?
        var interfaceNumber: Int?

        for _ in 0..<maxDepth {
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS,
                  parent != 0 else { break }
            IOObjectRelease(current)
            current = parent

            let className = objectClass(current)
            let bundleID = stringProperty(current, "CFBundleIdentifier")

            // 驱动绑定：跳过串口家族自身，取第一个真正的驱动节点
            if driver == nil, let bundleID, !bundleID.hasPrefix("com.apple.iokit.IOSerialFamily") {
                driver = DriverInfo(className: className, bundleID: bundleID)
            }
            if interfaceNumber == nil, let number = intProperty(current, "bInterfaceNumber") {
                interfaceNumber = number
            }
            if usb == nil, let vid = intProperty(current, "idVendor"), let pid = intProperty(current, "idProduct") {
                usb = USBInfo(vendorName: stringProperty(current, "USB Vendor Name"),
                              productName: stringProperty(current, "USB Product Name"),
                              vid: vid, pid: pid,
                              serial: stringProperty(current, "USB Serial Number"))
            }
            if driver != nil && usb != nil && interfaceNumber != nil { break }
        }
        return (driver, usb, interfaceNumber)
    }

    private static func stringProperty(_ entry: io_registry_entry_t, _ key: String) -> String? {
        guard let value = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String, !value.isEmpty else { return nil }
        return value
    }

    private static func intProperty(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        guard let value = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber else { return nil }
        return value.intValue
    }

    private static func objectClass(_ entry: io_registry_entry_t) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        IOObjectGetClass(entry, &buffer)
        return String(cString: buffer)
    }
}
