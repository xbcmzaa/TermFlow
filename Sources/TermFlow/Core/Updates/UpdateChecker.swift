import Foundation

// MARK: - GitHub Releases 更新检查
//
// 数据源：https://api.github.com/repos/xbcmzaa/TermFlow/releases/latest
// 设计要点：
//  - 仓库私有或尚无 Release 时 GitHub 返回 404：如实提示“暂时无法获取版本信息”，
//    绝不伪装成“已是最新版本”，也不抛出未捕获错误。
//  - 仓库公开并发布 Release 后，无需改代码即可正常工作。
//  - 仅读取 tag_name / html_url，不使用任何凭证，不上传本地信息。

enum UpdateCheckResult: Equatable, Sendable {
    case upToDate(latestVersion: String)
    case updateAvailable(latestVersion: String, releaseURL: URL?)
    case unavailable(message: String)
}

struct UpdateChecker: Sendable {
    static let repositoryURL = URL(string: "https://github.com/xbcmzaa/TermFlow")!
    static let latestReleaseAPI = URL(string: "https://api.github.com/repos/xbcmzaa/TermFlow/releases/latest")!

    private struct ReleasePayload: Decodable {
        let tagName: String?
        let htmlURL: String?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
        }
    }

    func check(currentVersion: String,
               session: URLSession = .shared) async -> UpdateCheckResult {
        var request = URLRequest(url: Self.latestReleaseAPI, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("TermFlow/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .unavailable(message: "暂时无法获取版本信息")
            }

            switch http.statusCode {
            case 200:
                guard let payload = try? JSONDecoder().decode(ReleasePayload.self, from: data),
                      let rawTag = payload.tagName,
                      !rawTag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .unavailable(message: "暂时无法获取版本信息（Release 缺少版本号）")
                }
                let latest = Self.normalizedVersion(rawTag)
                let releaseURL = payload.htmlURL.flatMap(URL.init(string:))
                if Self.isNewer(latest, than: currentVersion) {
                    return .updateAvailable(latestVersion: latest, releaseURL: releaseURL)
                }
                return .upToDate(latestVersion: latest)
            case 404:
                return .unavailable(message: "暂时无法获取版本信息（仓库未公开或尚未发布 Release）")
            case 403:
                return .unavailable(message: "暂时无法获取版本信息（GitHub 访问受限，请稍后重试）")
            default:
                return .unavailable(message: "暂时无法获取版本信息（GitHub 返回 HTTP \(http.statusCode)）")
            }
        } catch let error as URLError {
            switch error.code {
            case .timedOut:
                return .unavailable(message: "检查更新超时，请稍后重试")
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                 .cannotConnectToHost, .dnsLookupFailed:
                return .unavailable(message: "网络不可达，无法检查更新")
            default:
                return .unavailable(message: "暂时无法获取版本信息（网络请求失败）")
            }
        } catch {
            return .unavailable(message: "暂时无法获取版本信息")
        }
    }

    // MARK: - 版本比较

    /// 去掉 `v` 前缀与预发布后缀，仅保留数字段用于比较。
    static func normalizedVersion(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("v") || value.hasPrefix("V") {
            value.removeFirst()
        }
        if let cut = value.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            value = String(value[..<cut])
        }
        return value
    }

    /// 按数字段逐级比较；仅当远端版本严格更高时返回 true。
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let lhs = numericComponents(candidate)
        let rhs = numericComponents(current)
        let count = max(lhs.count, rhs.count)
        guard count > 0 else { return false }
        for index in 0..<count {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left > right }
        }
        return false
    }

    private static func numericComponents(_ version: String) -> [Int] {
        normalizedVersion(version)
            .split(whereSeparator: { !$0.isNumber })
            .compactMap { Int($0) }
    }
}
