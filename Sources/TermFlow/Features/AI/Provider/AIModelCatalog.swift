import Foundation

// MARK: - 服务商模型清单同步（v0.28.109）
//
// 背景：官方模型 ID 会随服务商上架/下线变化，而应用未必频繁更新。
// 因此内置模型只保留常用稳定版本，其余通过服务商自带的模型列表接口实时获取：
//   - OpenAI / OpenAI 兼容：GET {base}/models
//   - Anthropic：        GET {base}/models
//   - Gemini：           GET {base}/models（x-goog-api-key）
//   - Ollama：           GET {base}/api/tags
// 同步结果按 Base URL 缓存到 UserDefaults，下次打开表单即可直接选择。

struct AIModelCatalog: Sendable {
    let session: URLSession

    private static let cachePrefix = "termflow.ai.modelCatalog.v1."

    init(session: URLSession = .shared) {
        self.session = session
    }

    /// 本地缓存的模型 ID（上次同步成功的结果）
    func cachedModels(for baseURL: String) -> [String] {
        let key = Self.cachePrefix + Self.cacheKey(baseURL)
        return UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    /// 请求服务商模型列表；返回按字母排序、去重后的 Model ID
    func listModels(kind: AIProviderKind,
                    baseURL: String,
                    apiKey: String?,
                    timeout: TimeInterval = 15) async throws -> [String] {
        let base = Self.trimTrailingSlash(baseURL)
        guard !base.isEmpty else { throw AIModelCatalogError.invalidBaseURL }

        var request: URLRequest
        switch kind {
        case .openAI, .openAICompatible, .anthropic:
            guard let url = URL(string: base + "/models") else {
                throw AIModelCatalogError.invalidBaseURL
            }
            request = URLRequest(url: url)
            if kind == .anthropic {
                request.setValue(apiKey ?? "", forHTTPHeaderField: "x-api-key")
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            } else if let apiKey, !apiKey.isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }

        case .gemini:
            guard var components = URLComponents(string: base + "/models") else {
                throw AIModelCatalogError.invalidBaseURL
            }
            components.queryItems = [URLQueryItem(name: "pageSize", value: "1000")]
            guard let url = components.url else { throw AIModelCatalogError.invalidBaseURL }
            request = URLRequest(url: url)
            if let apiKey, !apiKey.isEmpty {
                request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            }

        case .ollama:
            guard let url = URL(string: base + "/api/tags") else {
                throw AIModelCatalogError.invalidBaseURL
            }
            request = URLRequest(url: url)
        }

        request.httpMethod = "GET"
        request.timeoutInterval = max(5, timeout)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            if error.code == .timedOut { throw AIModelCatalogError.timeout }
            throw AIModelCatalogError.transport(error.localizedDescription)
        } catch {
            throw AIModelCatalogError.transport(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw AIModelCatalogError.transport("未收到 HTTP 响应")
        }
        switch http.statusCode {
        case 200...299: break
        case 401, 403: throw AIModelCatalogError.unauthorized(http.statusCode)
        case 404, 405, 501: throw AIModelCatalogError.notSupported
        default: throw AIModelCatalogError.httpStatus(http.statusCode)
        }

        let ids = try Self.decodeIDs(kind: kind, data: data)
        let result = Array(Set(ids)).sorted()
        if !result.isEmpty {
            let key = Self.cachePrefix + Self.cacheKey(baseURL)
            UserDefaults.standard.set(result, forKey: key)
        }
        return result
    }

    // MARK: 解析

    private struct OpenAIModelList: Decodable {
        struct Item: Decodable { let id: String }
        let data: [Item]
    }

    private struct GeminiModelList: Decodable {
        struct Item: Decodable { let name: String }
        let models: [Item]
    }

    private struct OllamaModelList: Decodable {
        struct Item: Decodable { let name: String }
        let models: [Item]
    }

    private static func decodeIDs(kind: AIProviderKind, data: Data) throws -> [String] {
        let decoder = JSONDecoder()
        switch kind {
        case .openAI, .openAICompatible, .anthropic:
            guard let list = try? decoder.decode(OpenAIModelList.self, from: data) else {
                throw AIModelCatalogError.invalidResponse
            }
            return list.data.map(\.id)
        case .gemini:
            guard let list = try? decoder.decode(GeminiModelList.self, from: data) else {
                throw AIModelCatalogError.invalidResponse
            }
            return list.models.map { $0.name.replacingOccurrences(of: "models/", with: "") }
        case .ollama:
            guard let list = try? decoder.decode(OllamaModelList.self, from: data) else {
                throw AIModelCatalogError.invalidResponse
            }
            return list.models.map(\.name)
        }
    }

    private static func cacheKey(_ baseURL: String) -> String {
        trimTrailingSlash(baseURL)
            .replacingOccurrences(of: "://", with: "_")
            .replacingOccurrences(of: "/", with: "_")
    }

    private static func trimTrailingSlash(_ value: String) -> String {
        var result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasSuffix("/") { result.removeLast() }
        return result
    }
}

enum AIModelCatalogError: LocalizedError {
    case invalidBaseURL
    case unauthorized(Int)
    case notSupported
    case httpStatus(Int)
    case timeout
    case transport(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL: return "请求地址无效"
        case .unauthorized(let code): return "鉴权失败（HTTP \(code)），请检查 API Key"
        case .notSupported: return "该服务商未提供模型列表接口，请手动填写模型 ID"
        case .httpStatus(let code): return "获取模型列表失败（HTTP \(code)）"
        case .timeout: return "获取模型列表超时"
        case .transport(let reason): return "获取模型列表失败：\(reason)"
        case .invalidResponse: return "模型列表响应格式不符合预期"
        }
    }
}
