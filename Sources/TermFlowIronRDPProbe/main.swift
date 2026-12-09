import Foundation
import CoreGraphics
import TermFlowIronRDPAdapter

/// Phase 1 真机探针：只用 IronRDP 协议核心（无 Metal/UI）连接 Windows，
/// 保存首帧为 PPM 并打印遥测。供用户在真实 Windows 主机上复现 Phase 1 结果。
///
/// 用法：
///   TERMFLOW_RDP_PASSWORD=... swift run TermFlowIronRDPProbe \
///     --host 192.168.1.10 --user alice --fingerprint sha256:<hex> --out first-frame.ppm
///
/// 参数：
///   --host <ip/name>       必填
///   --port <n>             默认 3389
///   --user <name>          必填
///   --domain <name>        可选
///   --fingerprint <hex>    服务器证书 SHA-256；缺失时必须显式 --allow-unverified
///   --allow-unverified     仅本机测试/自签环境
///   --width/--height       默认 1280x720
///   --scale <percent>      默认 100
///   --seconds <n>          运行秒数，默认 20
///   --out <path>           首帧 PPM 输出，默认 first-frame.ppm
///
/// 退出码：0 = 已连接且收到至少一帧；2 = 连接/解码失败；64 = 参数错误。

struct Options {
    var host = ""
    var port: UInt16 = 3389
    var user = ""
    var domain: String?
    var fingerprint: String?
    var allowUnverified = false
    var width: UInt32 = 1280
    var height: UInt32 = 720
    var scale: UInt32 = 100
    var seconds: Double = 20
    var out = "first-frame.ppm"
    var metal = false
}

func parseOptions() -> Options? {
    var options = Options()
    var args = Array(CommandLine.arguments.dropFirst())
    func next(_ flag: String) -> String? {
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
        let value = args[index + 1]
        args.removeSubrange(index...(index + 1))
        return value
    }
    if let value = next("--host") { options.host = value }
    if let value = next("--port"), let port = UInt16(value) { options.port = port }
    if let value = next("--user") { options.user = value }
    options.domain = next("--domain")
    options.fingerprint = next("--fingerprint")
    if let value = next("--width"), let width = UInt32(value) { options.width = width }
    if let value = next("--height"), let height = UInt32(value) { options.height = height }
    if let value = next("--scale"), let scale = UInt32(value) { options.scale = scale }
    if let value = next("--seconds"), let seconds = Double(value) { options.seconds = seconds }
    if let value = next("--out") { options.out = value }
    if args.contains("--allow-unverified") {
        options.allowUnverified = true
        args.removeAll { $0 == "--allow-unverified" }
    }
    if args.contains("--metal") {
        options.metal = true
        args.removeAll { $0 == "--metal" }
    }
    guard !options.host.isEmpty, !options.user.isEmpty else { return nil }
    guard !args.isEmpty else { return options }
    FileHandle.standardError.write(Data("unknown arguments: \(args.joined(separator: " "))\n".utf8))
    return nil
}

func writePPM(width: Int, height: Int, bgra: UnsafePointer<UInt8>, stride: Int, to path: String) throws {
    var rgb = Data(capacity: width * height * 3)
    for row in 0..<height {
        let base = bgra + row * stride
        for column in 0..<width {
            let pixel = base + column * 4
            rgb.append(pixel[2])
            rgb.append(pixel[1])
            rgb.append(pixel[0])
        }
    }
    var output = Data("P6\n\(width) \(height)\n255\n".utf8)
    output.append(rgb)
    try output.write(to: URL(fileURLWithPath: path))
}

func writePPM(width: Int, height: Int, bgraData: [UInt8], stride: Int, to path: String) throws {
    guard bgraData.count >= stride * height else {
        throw NSError(domain: "probe", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "readback buffer too small"])
    }
    try bgraData.withUnsafeBufferPointer { buffer in
        guard let base = buffer.baseAddress else {
            throw NSError(domain: "probe", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "empty readback buffer"])
        }
        try writePPM(width: width, height: height, bgra: base, stride: stride, to: path)
    }
}

guard let options = parseOptions() else {
    FileHandle.standardError.write(Data("invalid arguments; see header comment in main.swift\n".utf8))
    exit(64)
}
let password = ProcessInfo.processInfo.environment["TERMFLOW_RDP_PASSWORD"] ?? ""

let config = RDPIronConfig(
    host: options.host,
    port: options.port,
    username: options.user,
    domain: options.domain,
    password: password,
    fingerprint: options.fingerprint,
    width: options.width,
    height: options.height,
    desktopScalePercent: options.scale,
    allowUnverifiedCertificate: options.allowUnverified
)

let engine = RDPIronEngine(config: config)
let metalPresenter = options.metal ? RDPIronMetalPresenter() : nil
if options.metal, metalPresenter == nil {
    FileHandle.standardError.write(Data("Metal device unavailable\n".utf8))
    exit(69)
}
var frameCount = 0
var savedFirstFrame = false

engine.onDesktopResize = { size in
    print("desktop: \(Int(size.width))x\(Int(size.height))")
}
engine.onFrameReady = {
    frameCount += 1
    guard !savedFirstFrame else { return }
    let saved = engine.withLockedFrame { pointer, width, height, stride, rects in
        do {
            if let presenter = metalPresenter {
                try presenter.upload(width: width, height: height, stride: stride,
                                     base: pointer, dirty: rects)
                let readback = try presenter.readback()
                try writePPM(width: readback.width, height: readback.height,
                             bgraData: readback.data, stride: readback.bytesPerRow,
                             to: options.out)
                print("first frame: \(width)x\(height), dirty rects: \(rects.count) -> \(options.out) via Metal (\(presenter.metalDeviceName))")
            } else {
                try writePPM(width: width, height: height, bgra: pointer, stride: stride,
                             to: options.out)
                print("first frame: \(width)x\(height), dirty rects: \(rects.count) -> \(options.out)")
            }
            savedFirstFrame = true
        } catch {
            FileHandle.standardError.write(Data("write PPM failed: \(error)\n".utf8))
        }
    }
    if !saved {
        print("frame callback: no lockable frame")
    }
}

engine.start()
let deadline = Date().addingTimeInterval(options.seconds)
while Date() < deadline {
    RunLoop.main.run(until: min(deadline, Date().addingTimeInterval(0.25)))
    engine.refreshTelemetry()
    if case .failed = engine.phase { break }
    if case .disconnected = engine.phase { break }
}

engine.refreshTelemetry()
if let telemetry = engine.telemetry {
    print("telemetry: rx=\(telemetry.rxBytes) tx=\(telemetry.txBytes) decoded=\(telemetry.framesDecoded) notified=\(telemetry.framesNotified) coalesced=\(telemetry.framesCoalesced)")
}
print("security: \(engine.secureTransport ?? "N/A")")
print("phase: \(engine.phase)")
engine.close()

let connected: Bool
switch engine.phase {
case .connected: connected = true
default: connected = false
}
exit(connected && frameCount > 0 ? 0 : 2)
