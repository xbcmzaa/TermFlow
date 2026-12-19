import SwiftUI
import Foundation

// MARK: - 青音液态玻璃 2.0（Qyin Liquid Glass 2.0）原生接入层
//
// 设计原则与青音 2.0 保持一致，但材质与运动全部使用 macOS/SwiftUI 原生能力：
//   · 反光：soft（默认，亮边弱化 + 接触处局部提亮）/ subtle（低调微光）/ crystal（晶莹通透）
//   · 显现：persistent（常驻玻璃）/ interaction（按下才显现）
//   · 配置分层：内置默认 → 项目默认 → 组件组 → 单个实例，每层先常规值再主题例外
//   · 手感：共用的弹簧参数（按压 / 拖动 / 轻点 / 松手 / 收拢），时间步长细分到 1/240s
//
// 项目记录（维护时从这里读）：
//   · 版本：2.0.0（QyinGlassVersion.current）
//   · 项目默认：soft + persistent，所有倍率 1
//   · 组件默认：tabs / slider / button / switch 常驻；compactButton 交互显现
//   · 接入点：TermFlowSegmentedPicker（tabs）、TermFlowSlider（slider）、
//             ServerConnectButton（button）、TermFlowOpticalGlassLab（展示用）
//   · 原样式来源：TF-LIQUID-GLASS-02 的 OpticalGlassParameters.dark/.light 与
//               system glassEffect 直接调用；移除时回退系统材质 + .thinMaterial / 实心底色

public enum QyinGlassVersion {
    public static let current = "2.0.0"
}

/// 反光档位（只影响反光与接触光，不改变速度、弹性与材质）
public enum QyinGlassReflection: String, Sendable, Equatable, CaseIterable {
    case soft
    case subtle
    case crystal
}

/// 显现时机（常驻 / 仅交互时显现）
public enum QyinGlassAppearance: String, Sendable, Equatable {
    case persistent
    case interaction
}

/// 组件分组（对应青音配置分层的「组件组」）
public enum QyinGlassComponent: String, Sendable, Equatable, CaseIterable {
    case button
    case compactButton
    case tabs
    case slider
    case switchControl
}

/// 一层可覆盖的样式值（nil = 继承上层）
public struct QyinGlassStyleValues: Sendable, Equatable {
    public var reflection: QyinGlassReflection?
    public var appearance: QyinGlassAppearance?
    public var thickness: Double?
    public var refraction: Double?
    public var frost: Double?
    public var opacity: Double?
    public var elasticity: Double?
    public var follow: Double?
    public var stretch: Double?
    public var release: Double?

    public init(reflection: QyinGlassReflection? = nil,
                appearance: QyinGlassAppearance? = nil,
                thickness: Double? = nil,
                refraction: Double? = nil,
                frost: Double? = nil,
                opacity: Double? = nil,
                elasticity: Double? = nil,
                follow: Double? = nil,
                stretch: Double? = nil,
                release: Double? = nil) {
        self.reflection = reflection
        self.appearance = appearance
        self.thickness = thickness
        self.refraction = refraction
        self.frost = frost
        self.opacity = opacity
        self.elasticity = elasticity
        self.follow = follow
        self.stretch = stretch
        self.release = release
    }
}

/// 单个作用域（项目 / 组件 / 实例）的覆盖：常规 + 浅色/深色例外
public struct QyinGlassOptions: Sendable, Equatable {
    public var base: QyinGlassStyleValues?
    public var light: QyinGlassStyleValues?
    public var dark: QyinGlassStyleValues?

    public init(base: QyinGlassStyleValues? = nil,
                light: QyinGlassStyleValues? = nil,
                dark: QyinGlassStyleValues? = nil) {
        self.base = base
        self.light = light
        self.dark = dark
    }
}

/// 合并并夹取后的最终配置（所有值为有限数）
public struct QyinGlassConfiguration: Sendable, Equatable {
    public var reflection: QyinGlassReflection
    public var appearance: QyinGlassAppearance
    public var thickness: Double
    public var refraction: Double
    public var frost: Double
    public var opacity: Double
    public var elasticity: Double
    public var follow: Double
    public var stretch: Double
    public var release: Double

    public init(reflection: QyinGlassReflection = .soft,
                appearance: QyinGlassAppearance = .persistent,
                thickness: Double = 1,
                refraction: Double = 1,
                frost: Double = 1,
                opacity: Double = 1,
                elasticity: Double = 1,
                follow: Double = 1,
                stretch: Double = 1,
                release: Double = 1) {
        self.reflection = reflection
        self.appearance = appearance
        self.thickness = thickness
        self.refraction = refraction
        self.frost = frost
        self.opacity = opacity
        self.elasticity = elasticity
        self.follow = follow
        self.stretch = stretch
        self.release = release
    }

    public static let builtin = QyinGlassConfiguration()

    mutating func normalize() {
        thickness = Self.clampNormal(thickness)
        refraction = Self.clampNormal(refraction)
        frost = Self.clampNormal(frost)
        opacity = Self.clampNormal(opacity)
        elasticity = Self.clampNormal(elasticity)
        stretch = Self.clampNormal(stretch)
        follow = Self.clampRate(follow)
        release = Self.clampRate(release)
    }

    private static func clampNormal(_ value: Double) -> Double {
        guard value.isFinite else { return 1 }
        return min(2, max(0, value))
    }

    private static func clampRate(_ value: Double) -> Double {
        guard value.isFinite else { return 1 }
        return min(2, max(0.35, value))
    }
}

/// 项目级配置记录（单一事实来源；文档只说明，不另存一份数值）
public enum QyinGlassProject {
    public static let version = QyinGlassVersion.current

    /// 项目默认：自然融合（柔和反光 + 常驻主操作）
    public static let defaults = QyinGlassStyleValues(
        reflection: .soft,
        appearance: .persistent
    )
    public static let lightOverrides: QyinGlassStyleValues? = nil
    public static let darkOverrides: QyinGlassStyleValues? = nil

    /// 组件组默认：主要控件常驻，紧凑型次要按钮按下才显现
    public static let components: [QyinGlassComponent: QyinGlassOptions] = [
        .button: QyinGlassOptions(base: QyinGlassStyleValues(appearance: .persistent)),
        .compactButton: QyinGlassOptions(base: QyinGlassStyleValues(appearance: .interaction)),
        .tabs: QyinGlassOptions(base: QyinGlassStyleValues(appearance: .persistent)),
        .slider: QyinGlassOptions(base: QyinGlassStyleValues(appearance: .persistent)),
        .switchControl: QyinGlassOptions(base: QyinGlassStyleValues(appearance: .persistent)),
    ]

    /// 按 内置默认 → 项目默认 → 组件组 → 实例 合并；每层先常规值再主题例外
    public static func resolve(component: QyinGlassComponent,
                               isDark: Bool,
                               options: QyinGlassOptions = QyinGlassOptions()) -> QyinGlassConfiguration {
        var config = QyinGlassConfiguration.builtin
        apply(&config, defaults)
        apply(&config, isDark ? darkOverrides : lightOverrides)
        if let group = components[component] {
            apply(&config, group.base)
            apply(&config, isDark ? group.dark : group.light)
        }
        apply(&config, options.base)
        apply(&config, isDark ? options.dark : options.light)
        config.normalize()
        return config
    }

    private static func apply(_ config: inout QyinGlassConfiguration, _ values: QyinGlassStyleValues?) {
        guard let values else { return }
        if let reflection = values.reflection { config.reflection = reflection }
        if let appearance = values.appearance { config.appearance = appearance }
        if let thickness = values.thickness { config.thickness = thickness }
        if let refraction = values.refraction { config.refraction = refraction }
        if let frost = values.frost { config.frost = frost }
        if let opacity = values.opacity { config.opacity = opacity }
        if let elasticity = values.elasticity { config.elasticity = elasticity }
        if let follow = values.follow { config.follow = follow }
        if let stretch = values.stretch { config.stretch = stretch }
        if let release = values.release { config.release = release }
    }
}

// MARK: - 反光档位 → 光学参数

public struct QyinGlassReflectionProfile: Sendable, Equatable {
    public var rimHighlightScale: Double
    public var rimShadeScale: Double
    public var sheenScale: Double
    public var ambientTintOpacity: Double
    public var contactHighlight: Double
    public var contactRadius: CGFloat
    public var glintOpacity: Double
    public var glintWidth: CGFloat

    public init(rimHighlightScale: Double,
                rimShadeScale: Double,
                sheenScale: Double,
                ambientTintOpacity: Double,
                contactHighlight: Double,
                contactRadius: CGFloat,
                glintOpacity: Double,
                glintWidth: CGFloat) {
        self.rimHighlightScale = rimHighlightScale
        self.rimShadeScale = rimShadeScale
        self.sheenScale = sheenScale
        self.ambientTintOpacity = ambientTintOpacity
        self.contactHighlight = contactHighlight
        self.contactRadius = contactRadius
        self.glintOpacity = glintOpacity
        self.glintWidth = glintWidth
    }
}

public extension QyinGlassReflection {
    /// 三档反光的关键数值（与青音 2.0 的 soft/subtle/crystal 语义对应）
    var profile: QyinGlassReflectionProfile {
        switch self {
        case .soft:
            // 亮边弱化、略带环境色；按住时手指附近局部提亮
            return QyinGlassReflectionProfile(
                rimHighlightScale: 0.72,
                rimShadeScale: 0.86,
                sheenScale: 0.56,
                ambientTintOpacity: 0.022,
                contactHighlight: 0.26,
                contactRadius: 0.62,
                glintOpacity: 0,
                glintWidth: 0
            )
        case .subtle:
            // 暗部少泛白、细边克制；保留接触点与移动方向
            return QyinGlassReflectionProfile(
                rimHighlightScale: 0.45,
                rimShadeScale: 0.72,
                sheenScale: 0.29,
                ambientTintOpacity: 0.010,
                contactHighlight: 0.20,
                contactRadius: 0.42,
                glintOpacity: 0,
                glintWidth: 0
            )
        case .crystal:
            // 明亮方向性高光，随形变与触点移动
            return QyinGlassReflectionProfile(
                rimHighlightScale: 1.12,
                rimShadeScale: 1.0,
                sheenScale: 1.8,
                ambientTintOpacity: 0.0,
                contactHighlight: 0.42,
                contactRadius: 0.50,
                glintOpacity: 0.11,
                glintWidth: 0.16
            )
        }
    }
}

public extension OpticalGlassParameters {
    /// 把青音配置映射到现有光学参数。
    ///
    /// 说明：
    ///   · 反光档位只调整边缘高光 / 表面反射 / 环境色 / 接触光 / 方向性高光；
    ///   · thickness 扩大弯折范围，refraction 强化位移，stretch 调整速度形变；
    ///   · frost 在配置中保留，但 macOS 系统玻璃不暴露模糊半径，当前不改变系统模糊（默认 1）；
    ///   · opacity 只影响玻璃表面层，不淡出文字与图标（由调用方保证）。
    func applying(qyin configuration: QyinGlassConfiguration, isDark: Bool) -> OpticalGlassParameters {
        var result = self
        let profile = configuration.reflection.profile
        let thickness = CGFloat(min(2, max(0, configuration.thickness)))
        let refraction = CGFloat(min(2, max(0, configuration.refraction)))
        let stretch = CGFloat(min(2, max(0, configuration.stretch)))

        result.rimHighlight = min(1, max(0, rimHighlight * profile.rimHighlightScale))
        result.rimShade = min(1, max(0, rimShade * profile.rimShadeScale))
        result.sheenOpacity = min(0.28, max(0, sheenOpacity * profile.sheenScale))

        result.rimBand *= max(0.35, 0.85 + 0.15 * thickness)
        result.refractionEdgeBand *= max(0.35, thickness)
        result.refractionEnabled = refractionEnabled && refraction > 0.001
        result.refractionBend *= refraction
        result.refractionMagnification = 1 + (refractionMagnification - 1) * refraction

        result.ambientTintColor = isDark
            ? Color(red: 0.80, green: 0.90, blue: 1.0)
            : Color(red: 0.88, green: 0.94, blue: 1.0)
        result.ambientTintOpacity = min(0.08, max(0, profile.ambientTintOpacity))
        result.contactHighlight = profile.contactHighlight
        result.contactRadius = profile.contactRadius
        result.glintOpacity = profile.glintOpacity
        result.glintWidth = profile.glintWidth
        result.surfaceOpacity = min(1, max(0, configuration.opacity))
        result.stretchPerVelocity *= stretch
        result.maxStretch *= stretch
        return result
    }
}

// MARK: - 共用弹簧与手感（青音 2.0 默认参数）

public struct QyinSpring: Sendable, Equatable {
    public var value: CGFloat
    public var target: CGFloat
    public var velocity: CGFloat
    /// 角频率 ω（rad/s）
    public var frequency: CGFloat
    /// 阻尼比 ζ
    public var damping: CGFloat

    public init(value: CGFloat = 0,
                target: CGFloat = 0,
                velocity: CGFloat = 0,
                frequency: CGFloat = 28,
                damping: CGFloat = 0.78) {
        self.value = value
        self.target = target
        self.velocity = velocity
        self.frequency = frequency
        self.damping = damping
    }

    public mutating func reset(_ value: CGFloat) {
        self.value = value
        target = value
        velocity = 0
    }

    public mutating func tune(frequency: CGFloat, damping: CGFloat) {
        self.frequency = frequency
        self.damping = damping
    }

    /// 步进 `dt` 秒；内部按青音默认最大步长 1/240s 细分，保证帧率无关稳定。
    public mutating func step(dt: TimeInterval) {
        guard dt > 0 else { return }
        let clamped = min(dt, 0.04)
        let steps = max(1, Int(ceil(clamped * 240)))
        let h = CGFloat(clamped) / CGFloat(steps)
        for _ in 0..<steps {
            let acceleration = (target - value) * frequency * frequency
                - 2 * frequency * damping * velocity
            velocity += acceleration * h
            value += velocity * h
        }
    }

    /// 青音收拢判定：位置误差 + 速度项小于 0.00065 即视为静止
    public var isSettled: Bool {
        isSettled(tolerance: 0.00065)
    }

    public func isSettled(tolerance: CGFloat) -> Bool {
        abs(target - value) + abs(velocity) * 0.02 < max(tolerance, 0.00001)
    }
}

public extension QyinSpring {
    /// 单次按压缩放几何（对应青音 `Press.geometry`）
    struct PressGeometry: Sendable, Equatable {
        public var press: CGFloat
        public var offsetX: CGFloat
        public var offsetY: CGFloat
        public var pulse: CGFloat
        public var scaleX: CGFloat
        public var scaleY: CGFloat
        public var markScale: CGFloat

        public init(press: CGFloat,
                    offsetX: CGFloat,
                    offsetY: CGFloat,
                    pulse: CGFloat,
                    scaleX: CGFloat,
                    scaleY: CGFloat,
                    markScale: CGFloat) {
            self.press = press
            self.offsetX = offsetX
            self.offsetY = offsetY
            self.pulse = pulse
            self.scaleX = scaleX
            self.scaleY = scaleY
            self.markScale = markScale
        }
    }
}

/// 按钮 / 滑块的按压手感：按下鼓起、拖动带阻力、轻点回弹、松手可重新接手。
public struct QyinPressMotion: Sendable {
    public private(set) var press = QyinSpring(frequency: 28, damping: 0.78)
    public private(set) var offsetX = QyinSpring(frequency: 37, damping: 0.78)
    public private(set) var offsetY = QyinSpring(frequency: 37, damping: 0.78)
    public private(set) var wave = QyinSpring(frequency: 32, damping: 0.325)
    public private(set) var isWaitingForTapRelease = false

    public var elasticity: Double = 1
    public var follow: Double = 1
    public var stretch: Double = 1
    public var release: Double = 1
    public var reduceMotion = false

    public init() {}

    public mutating func configure(_ configuration: QyinGlassConfiguration, reduceMotion: Bool = false) {
        elasticity = configuration.elasticity
        follow = configuration.follow
        stretch = configuration.stretch
        release = configuration.release
        self.reduceMotion = reduceMotion
    }

    public mutating func touch() {
        isWaitingForTapRelease = false
        press.tune(frequency: 28, damping: 0.78)
        press.target = 1
        if !reduceMotion {
            wave.velocity = min(48, max(23, wave.velocity + 46))
        }
    }

    public mutating func move(dx: CGFloat, dy: CGFloat, width: CGFloat) {
        let normalized = max(1, width)
        let targetX: CGFloat = reduceMotion ? 0 : 0.19 * tanh(2.4 * dx / normalized)
        let targetY: CGFloat = reduceMotion ? 0 : 0.19 * tanh(2.4 * dy / normalized)
        let followFrequency = 37 * CGFloat(max(0.35, min(2, follow)))
        offsetX.tune(frequency: followFrequency, damping: 0.78)
        offsetX.target = targetX
        offsetY.tune(frequency: followFrequency, damping: 0.78)
        offsetY.target = targetY
    }

    public mutating func lift(tap: Bool) {
        isWaitingForTapRelease = tap && !reduceMotion
        if !isWaitingForTapRelease {
            press.tune(frequency: 28 / CGFloat(max(0.35, min(2, release))), damping: 0.78)
            press.target = 0
        }
        offsetX.target = 0
        offsetY.target = 0
    }

    public mutating func step(dt: TimeInterval) {
        guard dt > 0 else { return }
        let clamped = min(dt, 0.04)
        let steps = max(1, Int(ceil(clamped * 240)))
        let h = clamped / Double(steps)
        for _ in 0..<steps {
            stepOnce(dt: h)
        }
    }

    private mutating func stepOnce(dt: TimeInterval) {
        press.step(dt: dt)
        offsetX.step(dt: dt)
        offsetY.step(dt: dt)
        wave.step(dt: dt)

        if isWaitingForTapRelease && (press.value >= 0.71 || reduceMotion) {
            isWaitingForTapRelease = false
            press.tune(frequency: 20 / CGFloat(max(0.35, min(2, release))), damping: 0.59)
            press.target = 0
            wave.velocity = max(-41, wave.velocity - 19)
        }
    }

    public var isSettled: Bool {
        !isWaitingForTapRelease && press.isSettled && offsetX.isSettled && offsetY.isSettled && wave.isSettled
    }

    public func geometry() -> QyinSpring.PressGeometry {
        let a: CGFloat = reduceMotion ? 0 : press.value
        let x = reduceMotion ? 0 : offsetX.value
        let y = reduceMotion ? 0 : offsetY.value
        let radial = max(0, 1 - clamp(hypot(x, y) * 8))
        let pulse: CGFloat = reduceMotion ? 0 : clamp(wave.value, -0.95, 0.99) * radial
        let e = 0.078 * pulse * CGFloat(max(0, min(2, elasticity)))
        let scaleX = 1 + 0.105 * a + (0.44 * abs(x) - 0.16 * abs(y)) * CGFloat(max(0, min(2, stretch))) + e
        let scaleY = 1 + 0.105 * a + (0.44 * abs(y) - 0.16 * abs(x)) * CGFloat(max(0, min(2, stretch))) - e
        let mark = 1 + 0.058 * a - 0.013 * pulse
        return QyinSpring.PressGeometry(press: a,
                                        offsetX: x,
                                        offsetY: y,
                                        pulse: pulse,
                                        scaleX: scaleX,
                                        scaleY: scaleY,
                                        markScale: mark)
    }

    private func clamp(_ value: CGFloat, _ lower: CGFloat = 0, _ upper: CGFloat = 1) -> CGFloat {
        min(upper, max(lower, value))
    }
}

/// 滑块圆钮的速度拉伸（青音 sliderDrag / 按压）
public struct QyinThumbGeometry: Sendable, Equatable {
    public var press: CGFloat
    public var scaleX: CGFloat
    public var scaleY: CGFloat
    public var stretch: CGFloat

    public init(press: CGFloat, scaleX: CGFloat, scaleY: CGFloat, stretch: CGFloat) {
        self.press = press
        self.scaleX = scaleX
        self.scaleY = scaleY
        self.stretch = stretch
    }
}

public struct QyinSliderMotion: Sendable {
    public private(set) var position = QyinSpring(frequency: 55, damping: 0.92)
    public private(set) var press = QyinSpring(frequency: 28, damping: 0.78)
    public var stretchMultiplier: Double = 1
    public var release: Double = 1
    public var reduceMotion = false
    public private(set) var isDragging = false
    private var initialized = false

    public init() {}

    public mutating func configure(_ configuration: QyinGlassConfiguration, reduceMotion: Bool = false) {
        stretchMultiplier = configuration.stretch
        release = configuration.release
        self.reduceMotion = reduceMotion
    }

    public mutating func sync(fraction: CGFloat) {
        let clamped = min(1, max(0, fraction))
        if !initialized || reduceMotion {
            position.reset(clamped)
            initialized = true
        } else if !isDragging {
            position.target = clamped
        }
    }

    public mutating func beginDrag() {
        isDragging = true
        press.tune(frequency: 28, damping: 0.78)
        press.target = 1
        position.tune(frequency: 55, damping: 0.92)
    }

    public mutating func drag(fraction: CGFloat) {
        position.target = min(1, max(0, fraction))
    }

    public mutating func endDrag(fraction: CGFloat) {
        isDragging = false
        position.target = min(1, max(0, fraction))
        press.tune(frequency: 28 / CGFloat(max(0.35, min(2, release))), damping: 0.78)
        press.target = 0
    }

    public mutating func snap() {
        position.reset(position.target)
        press.reset(0)
        isDragging = false
    }

    public mutating func settlePosition() {
        position.reset(position.target)
    }

    public mutating func step(dt: TimeInterval) {
        position.step(dt: dt)
        press.step(dt: dt)
    }

    public var isSettled: Bool {
        position.isSettled && press.isSettled
    }

    public var fraction: CGFloat {
        min(1, max(0, position.value))
    }

    public func geometry() -> QyinThumbGeometry {
        let a: CGFloat = reduceMotion ? 0 : press.value
        let velocityFactor = min(1, abs(position.velocity) / 8)
        let v = reduceMotion ? 0 : velocityFactor * CGFloat(max(0, min(2, stretchMultiplier)))
        let scaleX = 1 + a * (0.29 + 0.25 * v)
        let scaleY = 1 + a * (0.29 - 0.12 * v)
        return QyinThumbGeometry(press: a, scaleX: scaleX, scaleY: scaleY, stretch: v)
    }
}
