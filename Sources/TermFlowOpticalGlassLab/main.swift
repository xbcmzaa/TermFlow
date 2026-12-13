import SwiftUI
import AppKit
import CoreGraphics
import Darwin
import TermFlowOpticalGlass

// MARK: - TF-LIQUID-GLASS-02：Liquid Glass 实验台入口
//
// 用法：
//   TermFlowOpticalGlassLab                 # 交互式实验台（人工目视）
//   TermFlowOpticalGlassLab --capture DIR   # 逐场景截图，写入 DIR
//
// 截图走「窗口自身合成结果」抓取（CoreGraphics window image）：包含系统材质真正落在
// 屏幕上的像素，而不是 SwiftUI 的离屏栅格化，因此玻璃的透射/边缘与真机一致。

// MARK: 抓图

/// CGWindowListCreateImage 在 macOS 15 起被标记为废弃（SDK 里不可直接调用），
/// 但框架仍然导出；用 dlsym 取符号，避免引入 ScreenCaptureKit 的录屏授权。
private typealias WindowImageFn = @convention(c) (CGRect, UInt32, CGWindowID, UInt32) -> Unmanaged<CGImage>?

private func windowImage(for number: Int) -> CGImage? {
    let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW)
    guard let handle, let symbol = dlsym(handle, "CGWindowListCreateImage") else { return nil }
    let function = unsafeBitCast(symbol, to: WindowImageFn.self)
    // optionIncludingWindow = 1 << 3, boundsIgnoreFraming = 1 << 0
    guard let unmanaged = function(.null, 1 << 3, CGWindowID(number), 1 << 0) else { return nil }
    return unmanaged.takeRetainedValue()
}

private func settle(_ seconds: TimeInterval) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
}

// MARK: 场景清单

private struct CaptureJob {
    let background: ShowcaseBackground
    let implementation: ShowcaseImplementation
    let state: ShowcaseState

    var fileName: String {
        "\(background.rawValue)_\(implementation.rawValue)_\(state.rawValue).png"
    }
}

private func captureJobs() -> [CaptureJob] {
    var jobs: [CaptureJob] = []
    for background in ShowcaseBackground.allCases {
        // 当前版本：只取静止与按住，用于前后对照
        jobs.append(CaptureJob(background: background, implementation: .legacy, state: .resting))
        jobs.append(CaptureJob(background: background, implementation: .legacy, state: .pressed))
        // 新原型：静止 / 悬停 / 按住 / 形变中
        jobs.append(CaptureJob(background: background, implementation: .optical, state: .resting))
        jobs.append(CaptureJob(background: background, implementation: .optical, state: .hovering))
        jobs.append(CaptureJob(background: background, implementation: .optical, state: .pressed))
        jobs.append(CaptureJob(background: background, implementation: .optical, state: .stretched))
    }
    return jobs
}

// MARK: 入口

let arguments = CommandLine.arguments
let captureIndex = arguments.firstIndex(of: "--capture")
let tuneIndex = arguments.firstIndex(of: "--tune")
let pickerIndex = arguments.firstIndex(of: "--picker")
let benchIndex = arguments.firstIndex(of: "--bench")
let isCaptureMode = captureIndex != nil || tuneIndex != nil || pickerIndex != nil
let outputDirectory: String? = {
    if let captureIndex, arguments.count > captureIndex + 1 { return arguments[captureIndex + 1] }
    if let tuneIndex, arguments.count > tuneIndex + 1 { return arguments[tuneIndex + 1] }
    if let pickerIndex, arguments.count > pickerIndex + 1 { return arguments[pickerIndex + 1] }
    return nil
}()

let app = NSApplication.shared
app.setActivationPolicy(isCaptureMode ? .accessory : .regular)

let sceneSize = CGSize(width: 760, height: 420)
let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: 60, y: 60), size: sceneSize),
                      styleMask: isCaptureMode ? [.borderless] : [.titled, .closable, .resizable],
                      backing: .buffered,
                      defer: false)
window.title = "TermFlow · Liquid Glass Lab"
window.isReleasedWhenClosed = false
window.backgroundColor = .black
window.contentView = NSHostingView(rootView: ShowcaseScene(background: .darkGradient,
                                                          implementation: .optical,
                                                          state: .pressed))
window.makeKeyAndOrderFront(nil)
settle(0.4)

if let benchIndex {
    // 渲染成本测量：idle（静止）与 anim（连续逐帧）各跑同一时长，报告出帧数与 CPU 时间
    let seconds = arguments.count > benchIndex + 1
        ? (Double(arguments[benchIndex + 1]) ?? 4) : 4

    func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
        return user + system
    }

    func run(_ title: String, animated: Bool, scheme: ColorScheme, optics: Bool = true) {
        let counter = FrameCounter()
        window.setContentSize(NSSize(width: 720, height: 200))
        window.contentView = NSHostingView(rootView: BenchScene(scheme: scheme,
                                                                animated: animated,
                                                                counter: counter,
                                                                opticsEnabled: optics))
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.displayIfNeeded()
        settle(0.5)                      // 预热，排除首帧布局
        let framesBefore = counter.count
        let cpuBefore = cpuSeconds()
        let started = Date()
        settle(seconds)
        let elapsed = Date().timeIntervalSince(started)
        let frames = counter.count - framesBefore
        let cpu = cpuSeconds() - cpuBefore
        let fps = Double(frames) / elapsed
        let cpuPercent = cpu / elapsed * 100
        print(String(format: "[bench] %@ scheme=%@ seconds=%.2f frames=%d fps=%.1f cpu=%.1f%%",
                     title, scheme == .dark ? "dark" : "light", elapsed, frames, fps, cpuPercent))
    }

    run("idle", animated: false, scheme: .dark)
    run("anim", animated: true, scheme: .dark)
    run("anim", animated: true, scheme: .light)
    run("anim_system-glass-only", animated: true, scheme: .dark, optics: false)
    exit(0)
}

if isCaptureMode, let outputDirectory, pickerIndex != nil {
    // 分段控件宽度修复的前后对比：3 种面板宽度 × 暗/浅 × 修复前/后（+ Reduce Motion）
    try? FileManager.default.createDirectory(atPath: outputDirectory,
                                            withIntermediateDirectories: true)
    struct PickerJob {
        let name: String
        let width: CGFloat
        let scheme: ColorScheme
        let variant: KeychainPickerScene.Variant
        var reduceMotion = false
        var titles: [String]? = nil
        var showsIcons = true
    }

    var jobs: [PickerJob] = []
    for width in [340.0, 300.0, 268.0, 232.0] as [CGFloat] {
        for scheme in [ColorScheme.dark, .light] {
            // 修复前：图标 + 旧指示器（固定内缩，文字溢出/被截断）
            jobs.append(PickerJob(name: "picker_\(Int(width))_\(scheme == .dark ? "dark" : "light")_before_icons",
                                  width: width, scheme: scheme, variant: .legacy))
            // 修复后：纯文字 + 内容感知指示器
            jobs.append(PickerJob(name: "picker_\(Int(width))_\(scheme == .dark ? "dark" : "light")_after_text",
                                  width: width, scheme: scheme, variant: .fixed, showsIcons: false))
        }
    }
    for scheme in [ColorScheme.dark, .light] {
        jobs.append(PickerJob(name: "picker_300_\(scheme == .dark ? "dark" : "light")_after_text_reducemotion",
                              width: 300, scheme: scheme, variant: .fixed,
                              reduceMotion: true, showsIcons: false))
    }
    // 其他语言文案：纯文字版在 300pt 下也能完整显示
    jobs.append(PickerJob(name: "picker_300_dark_after_text_english",
                          width: 300, scheme: .dark, variant: .fixed,
                          titles: ["Identity", "SSH Keys", "Certificates", "Credentials"],
                          showsIcons: false))

    var written = 0
    for job in jobs {
        let scene = KeychainPickerScene(width: job.width,
                                        scheme: job.scheme,
                                        variant: job.variant,
                                        reduceMotion: job.reduceMotion,
                                        customTitles: job.titles,
                                        showsIcons: job.showsIcons)
            .padding(14)
        window.setContentSize(NSSize(width: job.width + 28, height: 62))
        window.contentView = NSHostingView(rootView: scene)
        window.appearance = NSAppearance(named: job.scheme == .dark ? .darkAqua : .aqua)
        window.displayIfNeeded()
        settle(0.45)
        window.displayIfNeeded()
        guard let image = windowImage(for: window.windowNumber) else { continue }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else { continue }
        let path = (outputDirectory as NSString).appendingPathComponent("\(job.name).png")
        if (try? data.write(to: URL(fileURLWithPath: path))) != nil {
            written += 1
            print("captured \(job.name)")
        }
    }
    print("total \(written)/\(jobs.count) -> \(outputDirectory)")
    exit(written == jobs.count ? 0 : 1)
}

if isCaptureMode, let outputDirectory, tuneIndex != nil {    // 调参模式：同一背景、同一状态下并排比较若干参数方案，用于人工挑选
    try? FileManager.default.createDirectory(atPath: outputDirectory,
                                             withIntermediateDirectories: true)
    struct Variant { let id: String; let background: ShowcaseBackground; let parameters: OpticalGlassParameters }

    func dark(_ mutate: (inout OpticalGlassParameters) -> Void) -> OpticalGlassParameters {
        var value = OpticalGlassParameters.dark
        mutate(&value)
        return value
    }
    func light(_ mutate: (inout OpticalGlassParameters) -> Void) -> OpticalGlassParameters {
        var value = OpticalGlassParameters.light
        mutate(&value)
        return value
    }

    let variants: [Variant] = [
        Variant(id: "d_g_soft", background: .textured, parameters: dark {
            $0.tintOpacity = 0
            $0.sheenOpacity = 0.035
            $0.sheenReach = 0.30
            $0.rimBand = 6
            $0.rimHighlight = 0.5
            $0.rimShade = 0.30
        }),
        Variant(id: "d_h_blacktint", background: .textured, parameters: dark {
            $0.tintColor = .black
            $0.tintOpacity = 0.02
            $0.sheenOpacity = 0.03
            $0.sheenReach = 0.28
            $0.rimBand = 6
            $0.rimHighlight = 0.55
            $0.rimShade = 0.32
        }),
        Variant(id: "d_i_nosheen", background: .textured, parameters: dark {
            $0.tintOpacity = 0
            $0.sheenOpacity = 0
            $0.rimBand = 6
            $0.rimHighlight = 0.55
            $0.rimShade = 0.30
        }),
        Variant(id: "d_j_magnify", background: .textured, parameters: dark {
            $0.tintOpacity = 0.01
            $0.sheenOpacity = 0.045
            $0.sheenReach = 0.32
            $0.rimBand = 6.5
            $0.rimHighlight = 0.5
            $0.rimShade = 0.35
            $0.refractionMagnification = 1.10
            $0.refractionBend = 4.4
        }),
        Variant(id: "l_e_regular", background: .lightGradient, parameters: light {
            $0.tintOpacity = 0
            $0.sheenOpacity = 0.05
            $0.sheenReach = 0.30
            $0.rimTopColor = .white
            $0.rimBottomColor = .black
            $0.rimHighlight = 0.8
            $0.rimShade = 0.18
        }),
        Variant(id: "l_f_clear", background: .lightGradient, parameters: light {
            $0.material = .clear
            $0.tintOpacity = 0.03
            $0.sheenOpacity = 0.05
            $0.sheenReach = 0.30
            $0.rimTopColor = .white
            $0.rimBottomColor = .black
            $0.rimHighlight = 0.85
            $0.rimShade = 0.22
        }),
        Variant(id: "l_g_regular_dark_rim", background: .lightGradient, parameters: light {
            $0.tintColor = .black
            $0.tintOpacity = 0.015
            $0.sheenOpacity = 0.04
            $0.sheenReach = 0.28
            $0.rimTopColor = .white
            $0.rimBottomColor = .black
            $0.rimHighlight = 0.75
            $0.rimShade = 0.25
        }),
        Variant(id: "l_h_clear_shadow", background: .lightGradient, parameters: light {
            $0.material = .clear
            $0.tintColor = .black
            $0.tintOpacity = 0.02
            $0.sheenOpacity = 0.04
            $0.sheenReach = 0.30
            $0.shadowOpacity = 0.16
            $0.rimTopColor = .white
            $0.rimBottomColor = .black
            $0.rimHighlight = 0.85
            $0.rimShade = 0.18
        })
    ]

    var written = 0
    for variant in variants {
        let scene = ShowcaseScene(background: variant.background,
                                  implementation: .optical,
                                  state: .pressed,
                                  parameterOverride: variant.parameters)
        window.contentView = NSHostingView(rootView: scene)
        window.appearance = NSAppearance(named: variant.background.scheme == .dark ? .darkAqua : .aqua)
        window.displayIfNeeded()
        settle(0.45)
        window.displayIfNeeded()
        guard let image = windowImage(for: window.windowNumber) else { continue }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else { continue }
        let path = (outputDirectory as NSString).appendingPathComponent("TUNE_\(variant.id).png")
        if (try? data.write(to: URL(fileURLWithPath: path))) != nil {
            written += 1
            print("tuned \(variant.id)")
        }
    }
    print("total \(written)/\(variants.count) -> \(outputDirectory)")
    exit(written == variants.count ? 0 : 1)
}

if isCaptureMode, let outputDirectory {
    try? FileManager.default.createDirectory(atPath: outputDirectory,
                                             withIntermediateDirectories: true)
    var written = 0
    for job in captureJobs() {
        let scene = ShowcaseScene(background: job.background,
                                  implementation: job.implementation,
                                  state: job.state)
        window.contentView = NSHostingView(rootView: scene)
        window.appearance = NSAppearance(named: job.background.scheme == .dark ? .darkAqua : .aqua)
        window.displayIfNeeded()
        // 系统材质需要几帧合成；太短会抓到没有玻璃的帧
        settle(0.45)
        window.displayIfNeeded()

        guard let image = windowImage(for: window.windowNumber) else {
            FileHandle.standardError.write("capture failed: \(job.fileName)\n".data(using: .utf8)!)
            continue
        }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else { continue }
        let path = (outputDirectory as NSString).appendingPathComponent(job.fileName)
        do {
            try data.write(to: URL(fileURLWithPath: path))
            written += 1
            print("captured \(job.fileName) \(image.width)x\(image.height)")
        } catch {
            FileHandle.standardError.write("write failed: \(job.fileName) \(error)\n".data(using: .utf8)!)
        }
    }
    print("total \(written)/\(captureJobs().count) -> \(outputDirectory)")
    exit(written == captureJobs().count ? 0 : 1)
}

// 交互模式：把所有背景 × 关键状态铺成一个可滚动的实验台
let gallery = ScrollView {
    VStack(spacing: 18) {
        ForEach(ShowcaseBackground.allCases, id: \.rawValue) { background in
            ForEach([ShowcaseImplementation.legacy, .optical], id: \.rawValue) { implementation in
                HStack(spacing: 14) {
                    ForEach([ShowcaseState.resting, .pressed, .stretched], id: \.rawValue) { state in
                        ShowcaseScene(background: background,
                                      implementation: implementation,
                                      state: state)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(Color.white.opacity(0.12)))
                    }
                }
            }
        }
    }
    .padding(20)
}
.background(Color.black)

window.setContentSize(NSSize(width: 2380, height: 900))
window.contentView = NSHostingView(rootView: gallery)
window.center()
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
app.run()
