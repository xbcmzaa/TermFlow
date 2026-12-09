import SwiftUI
import AppKit
import Security
import CryptoKit

// MARK: - RDP 服务器证书（P2：探针收割 PEM → 展示与指纹比对数据源）
//
// 解析路径（Security 框架，零第三方依赖）：
// - PEM → DER（去 BEGIN/END 行 + base64）
// - SecCertificateCreateWithData → SecCertificateCopySubjectSummary（主体）
// - SecCertificateCopyValues：颁发者 RDN 序列、有效期（ASN.1 时间，双格式解析）
// - CryptoKit：SHA-256 / SHA-1 over DER（比对与展示）

struct RDPServerCertificate {

    enum ValidityState: Equatable {
        case valid
        case notYetValid
        case expired
        case unknown
    }

    let pem: Data
    let subjectSummary: String
    let issuerSummary: String
    let notBefore: Date?
    let notAfter: Date?
    /// 钉死用：DER 的 SHA256，小写十六进制无分隔符（与 /cert:fingerprint:sha256: 一致）
    let fingerprintSHA256: String
    /// 展示用：大写分组（XX:XX:…）
    let fingerprintSHA256Display: String
    let fingerprintSHA1Display: String
    let validityState: ValidityState

        init?(pemData: Data) {
        guard let der = Self.derFromPEM(pemData) else { return nil }
        pem = pemData
        guard let cert = SecCertificateCreateWithData(nil, der as CFData) else { return nil }

        // 主体摘要（CN 或组织名；Security 框架原生 API）
        subjectSummary = (SecCertificateCopySubjectSummary(cert) as String?) ?? "未知"

        // 颁发者 + 有效期：SecCertificateCopyValues 实证结构（2026-11-09 探针脚本）——
        // 返回字典按 Apple 内部 OID 为键，值为 {label, type, value} 字典：
        // · "Issuer Name"：value = RDN 数组（label = 原始 OID 如 2.5.4.3）
        // · "Not Valid Before/After"：value = NSNumber（自 2001-01-01 参考日期的秒数）
        let parsed = Self.issuerAndValidity(of: cert)
        issuerSummary = parsed.issuer
        notBefore = parsed.notBefore
        notAfter = parsed.notAfter
        validityState = Self.validityState(notBefore: notBefore, notAfter: notAfter)

        // 指纹（比对与展示两种格式；CryptoKit over DER）
        let sha256Bytes: [UInt8] = Array(SHA256.hash(data: der))
        fingerprintSHA256 = sha256Bytes.map { String(format: "%02x", $0) }.joined()
        fingerprintSHA256Display = sha256Bytes
            .map { String(format: "%02X", $0) }.joined()
            .chunked(into: 2).joined(separator: ":")
        let sha1Bytes: [UInt8] = Array(Insecure.SHA1.hash(data: der))
        fingerprintSHA1Display = sha1Bytes
            .map { String(format: "%02X", $0) }.joined()
            .chunked(into: 2).joined(separator: ":")
    }

    /// 轻量 TLS 探针路径：只拿到服务器叶子证书 SHA-256 指纹，
    /// 不提供 PEM / 主体 / 有效期（不展示未读到的字段）。
    init(fingerprintSHA256: String, subjectSummary: String) {
        let normalized = fingerprintSHA256.lowercased()
        self.pem = Data()
        self.subjectSummary = subjectSummary
        self.issuerSummary = "未读取（仅校验指纹）"
        self.notBefore = nil
        self.notAfter = nil
        self.fingerprintSHA256 = normalized
        self.fingerprintSHA256Display = normalized.uppercased()
            .chunked(into: 2).joined(separator: ":")
        self.fingerprintSHA1Display = ""
        self.validityState = .unknown
    }

    // MARK: PEM → DER

    private static func derFromPEM(_ pem: Data) -> Data? {
        guard let text = String(data: pem, encoding: .utf8) else { return nil }
        let body = text
            .replacingOccurrences(of: "-----BEGIN CERTIFICATE-----", with: "")
            .replacingOccurrences(of: "-----END CERTIFICATE-----", with: "")
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined()
        return Data(base64Encoded: body)
    }

    // MARK: 颁发者 / 有效期 / 指纹

    /// 从 CopyValues 实证结构提取颁发者 RDN 与有效期（2026-11-09 探针脚本实证：
    /// 返回字典以 Apple 内部 OID 为键——不与请求 OID 对应，值需按 label 字段匹配）：
    /// · "Issuer Name"：value = RDN 数组（label = 原始 OID 如 2.5.4.3）
    /// · "Not Valid Before/After"：value = NSNumber（自 2001-01-01 参考日期的秒数）
    private static func issuerAndValidity(of cert: SecCertificate)
        -> (issuer: String, notBefore: Date?, notAfter: Date?) {
        var issuer = "未知"
        var notBefore: Date?
        var notAfter: Date?
        guard let values = SecCertificateCopyValues(
            cert,
            [kSecOIDX509V1IssuerName,
             kSecOIDX509V1ValidityNotBefore,
             kSecOIDX509V1ValidityNotAfter] as CFArray,
            nil
        ) else { return (issuer, notBefore, notAfter) }

        for (_, raw) in (values as NSDictionary) {
            guard let entry = raw as? [String: Any],
                  let label = entry["label"] as? String else { continue }
            switch label {
            case "Issuer Name":
                if let entries = entry["value"] as? [[String: Any]] {
                    let parts = entries.compactMap { sub -> String? in
                        guard let value = sub["value"] as? String, !value.isEmpty else { return nil }
                        let oid = (sub["label"] as? String) ?? ""
                        return "\(rdnName(oid))=\(value)"
                    }
                    if !parts.isEmpty { issuer = parts.joined(separator: ", ") }
                }
            case "Not Valid Before":
                if let number = entry["value"] as? NSNumber {
                    notBefore = Date(timeIntervalSinceReferenceDate: number.doubleValue)
                } else if let string = entry["value"] as? String {
                    notBefore = asn1Date(string)   // 防御：字符串形态回退
                }
            case "Not Valid After":
                if let number = entry["value"] as? NSNumber {
                    notAfter = Date(timeIntervalSinceReferenceDate: number.doubleValue)
                } else if let string = entry["value"] as? String {
                    notAfter = asn1Date(string)
                }
            default:
                break
            }
        }
        return (issuer, notBefore, notAfter)
    }

    /// RDN OID → 短名（RFC 4514 风格展示）
    private static func rdnName(_ oid: String) -> String {
        switch oid {
        case "2.5.4.3": return "CN"
        case "2.5.4.10": return "O"
        case "2.5.4.11": return "OU"
        case "2.5.4.6": return "C"
        case "2.5.4.7": return "L"
        case "2.5.4.8": return "ST"
        case "2.5.4.9": return "STREET"
        case "1.2.840.113549.1.9.1": return "E"
        default: return oid
        }
    }

    /// ASN.1 时间（"YYMMDDHHMMSSZ" / "YYYYMMDDHHMMSSZ" 及带秒/带毫秒变体）→ Date
    static func asn1Date(_ raw: Any?) -> Date? {
        if let date = raw as? Date { return date }
        guard let string = raw as? String else { return nil }
        let digits = string.filter(\.isNumber)
        let zulu = string.hasSuffix("Z")
        switch digits.count {
        case 10, 12:   // UTCTime（2 位年：50-99 → 19xx，00-49 → 20xx；10 位无秒）
            guard let year2 = Int(digits.prefix(2)) else { return nil }
            let century = year2 >= 50 ? 1900 : 2000
            return makeDate(year: century + year2, rest: digits.dropFirst(2), zulu: zulu)
        case 14...18:  // GeneralizedTime（4 位年；>14 为带毫秒/微秒的小数秒，位置式解析自然截断）
            guard let year = Int(digits.prefix(4)) else { return nil }
            return makeDate(year: year, rest: digits.dropFirst(4), zulu: zulu)
        default:
            return nil
        }
    }

    private static func makeDate(year: Int, rest: Substring, zulu: Bool) -> Date? {
        let array = Array(rest)
        guard array.count >= 4 else { return nil }
        var comps = DateComponents()
        comps.year = year
        comps.month = Int(String(array[0...1])) ?? 1
        comps.day = Int(String(array[2...3])) ?? 1
        comps.hour = array.count >= 6 ? Int(String(array[4...5])) ?? 0 : 0
        comps.minute = array.count >= 8 ? Int(String(array[6...7])) ?? 0 : 0
        comps.second = array.count >= 10 ? Int(String(array[8...9])) ?? 0 : 0
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zulu ? TimeZone(identifier: "UTC")! : .current
        return calendar.date(from: comps)
    }

    private static func validityState(notBefore: Date?, notAfter: Date?) -> ValidityState {
        guard let notBefore, let notAfter else { return .unknown }
        let now = Date()
        if now < notBefore { return .notYetValid }
        if now > notAfter { return .expired }
        return .valid
    }

    // MARK: 展示

    var validityDisplay: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss 'UTC'"
        formatter.timeZone = TimeZone(identifier: "UTC")
        switch (notBefore.map(formatter.string(from:)),
                notAfter.map(formatter.string(from:))) {
        case let (from?, until?):
            return "\(from) 至 \(until)"
        default:
            return "未知"
        }
    }

    var validityLabel: String {
        switch validityState {
        case .valid: return "有效"
        case .notYetValid: return "尚未生效"
        case .expired: return "已过期"
        case .unknown: return "未知"
        }
    }
}

private extension String {
    func chunked(into size: Int) -> [String] {
        guard !isEmpty else { return [] }
        var result: [String] = []
        var start = startIndex
        while start < endIndex {
            let end = index(start, offsetBy: size, limitedBy: endIndex) ?? endIndex
            result.append(String(self[start..<end]))
            start = end
        }
        return result
    }
}

// MARK: - 证书卡视图模型（需求 §3.5 六字段）

@MainActor
struct RDPCertCardModel {
    enum Mode: Equatable {
        /// 首次遇到该服务器证书（信任库无记录）
        case firstUse
        /// 已信任指纹与当前证书不一致（§3.5：不得自动放行，必须警告）
        case changed(oldFingerprint: String)
    }

    let mode: Mode
    let hostDisplay: String
    let cert: RDPServerCertificate

    /// §3.5 第六字段「验证失败原因」（按状态生成；不虚构）
    var reasonText: String {
        switch mode {
        case .firstUse:
            var text = "服务器证书未经系统信任链验证（通常为自签名证书）。请核对主体、颁发者与指纹后决定是否信任。"
            switch cert.validityState {
            case .expired: text = "服务器证书已过期。请与管理员确认后再决定是否信任。"
            case .notYetValid: text = "服务器证书尚未生效。请与管理员确认后再决定是否信任。"
            default: break
            }
            return text
        case .changed:
            return "服务器证书与已信任的指纹不一致——可能是服务器更换了证书，也可能存在中间人攻击风险。请确认本次变更可信后再继续。"
        }
    }

    var isChanged: Bool {
        if case .changed = mode { return true }
        return false
    }
}

// MARK: - 证书确认卡（SwiftUI，与认证卡同观感）

struct RDPCertificateView: View {
    let model: RDPCertCardModel
    var onTrust: () -> Void
    var onDeny: () -> Void
    /// 外观跟随 TermFlow 全局设置（与主窗/认证卡一致）
    @ObservedObject private var settings = TerminalSettings.shared

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            fields
            reasonCard
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            footer
        }
        .frame(width: 460)
        .background(TermFlowPalette.windowBackground)
        // v0.28.16：跟随应用内外观设置（原 nil=跟随系统，与认证卡同步修复）
        .preferredColorScheme(settings.colorScheme)
    }

    // MARK: 头部

    private var header: some View {
        VStack(spacing: 6) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 30))
                .foregroundStyle(TermFlowPalette.accent)
            Text("验证服务器证书")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Text(model.hostDisplay)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .padding(.top, 30)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity)
    }

    // MARK: 信息字段（§3.5：服务器地址/主体/颁发者/有效期/指纹）

    private var fields: some View {
        VStack(alignment: .leading, spacing: 12) {
            fieldRow("服务器地址", model.hostDisplay, mono: true)
            fieldRow("证书主体", model.cert.subjectSummary)
            fieldRow("颁发者", model.cert.issuerSummary)
            HStack(alignment: .top, spacing: 12) {
                fieldLabel("有效期")
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.cert.validityDisplay)
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Text(model.cert.validityLabel)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(validityColor)
                }
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("证书指纹（SHA-256）")
                Text(model.cert.fingerprintSHA256Display)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if !model.cert.fingerprintSHA1Display.isEmpty {
                    Text("SHA-1: \(model.cert.fingerprintSHA1Display)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
            }
            if case .changed(let oldFingerprint) = model.mode {
                VStack(alignment: .leading, spacing: 4) {
                    Text("已信任指纹（旧）")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Text(Self.prettyHex(oldFingerprint))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Text("当前证书指纹（新）")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(TermFlowPalette.statusError)
                    Text(model.cert.fingerprintSHA256Display)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.statusError)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(TermFlowPalette.statusError.opacity(0.06))
                )
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
    }

    private func fieldRow(_ label: String, _ value: String, mono: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 12) {
            fieldLabel(label)
            Text(value)
                .font(.system(size: 11, design: mono ? .monospaced : .default))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(TermFlowPalette.textSecondary)
            .frame(width: 108, alignment: .leading)
    }

    private var validityColor: Color {
        switch model.cert.validityState {
        case .valid: return TermFlowPalette.statusOK
        case .expired, .notYetValid: return TermFlowPalette.statusError
        case .unknown: return TermFlowPalette.textTertiary
        }
    }

    // MARK: 原因卡（§3.5 第六字段）

    private var reasonCard: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: model.isChanged ? "exclamationmark.triangle.fill" : "questionmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(model.isChanged ? TermFlowPalette.statusError : TermFlowPalette.statusWarn)
            Text(model.reasonText)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill((model.isChanged ? TermFlowPalette.statusError : TermFlowPalette.statusWarn).opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder((model.isChanged ? TermFlowPalette.statusError : TermFlowPalette.statusWarn).opacity(0.25), lineWidth: 0.5)
        )
        .padding(.horizontal, 22)
        .padding(.bottom, 14)
    }

    // MARK: 底部按钮

    private var footer: some View {
        HStack(spacing: 10) {
            Spacer()
            // 拒绝（Esc）：不信任 / 中止连接
            Button(model.isChanged ? "中止连接" : "不信任", action: onDeny)
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.regular)
                .frame(minWidth: 84)
                .keyboardShortcut(.cancelAction)
                .clickableCursor()

            // 信任（Enter）：首次信任是主操作；证书变更保留危险语义。
            if model.isChanged {
                Button("信任新证书", role: .destructive, action: onTrust)
                    .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                    .controlSize(.regular)
                    .tint(TermFlowPalette.statusError)
                    .frame(minWidth: 104)
                    .keyboardShortcut(.defaultAction)
                    .clickableCursor()
            } else {
                TermFlowPrimaryButton("信任并记住", action: onTrust)
                    .frame(minWidth: 104)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
    }

    /// 已存储指纹（小写无分隔）→ 展示格式（大写分组）
    static func prettyHex(_ hexString: String) -> String {
        hexString.uppercased().chunked(into: 2).joined(separator: ":")
    }
}

// MARK: - 证书窗口控制器（认证卡同模式：融合式小窗、程序化关闭与用户拒绝区分）

@MainActor
final class RDPCertificateWindow: NSWindowController, NSWindowDelegate {

    let model: RDPCertCardModel
    private let onTrustRequest: () -> Void
    private let onDenyRequest: () -> Void
    private let onClosed: () -> Void
    /// 程序化关闭（流程内部）不再触发 windowShouldClose 的用户拒绝路径
    private var suppressOnClose = false
    private(set) var isClosed = false

    init(model: RDPCertCardModel,
         onTrustRequest: @escaping () -> Void,
         onDenyRequest: @escaping () -> Void,
         onClosed: @escaping () -> Void) {
        self.model = model
        self.onTrustRequest = onTrustRequest
        self.onDenyRequest = onDenyRequest
        self.onClosed = onClosed

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 560),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "验证服务器证书"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.contentView = NSHostingView(rootView: Color.clear.frame(width: 460, height: 560))
        window.center()
        super.init(window: window)
        window.contentView = NSHostingView(rootView: RDPCertificateView(
            model: model,
            onTrust: { [weak self] in
                self?.handleTrust()
            },
            onDeny: { [weak self] in
                self?.handleDeny()
            }
        ))
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未支持") }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: 决策路径

    private func handleTrust() {
        guard !isClosed else { return }
        suppressOnClose = true
        onTrustRequest()
        finishClose()
    }

    private func handleDeny() {
        guard !isClosed else { return }
        suppressOnClose = true
        onDenyRequest()
        finishClose()
    }

    private func finishClose() {
        guard !isClosed else { return }
        isClosed = true
        window?.close()
        onClosed()
    }

    // MARK: NSWindowDelegate

    nonisolated func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender !== window { return true }
        var allow = true
        MainActor.assumeIsolated {
            if suppressOnClose || isClosed {
                allow = true
            } else {
                // 红绿灯关闭 = 拒绝信任（保守语义：未经用户明确信任不放行）
                handleDeny()
            }
        }
        return allow
    }
}
