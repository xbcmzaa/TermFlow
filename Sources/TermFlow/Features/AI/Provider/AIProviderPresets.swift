import Foundation

// MARK: - 服务商预设（标准对接协议）
//
// 预置服务商保持精简：海外 2 家 + 国内 12 家（共 14 家）。
// 入选标准：市占率靠前、自有模型优先；天翼云（息壤）按官方文档接入。
// 其余厂商走「自定义模型」或从服务商同步模型列表。
//
// 模型条目 = 真实 Model ID（用于请求）+ 官方文档里的展示名（用于界面）。
// 官方模型会随版本上下线，这里只放常用稳定版本，更多用下拉右侧「刷新」同步。
//
// 协议归类（除原生协议外，均为 OpenAI Chat Completions 兼容）：
//  - .anthropic          Anthropic Messages API
//  - .openAI             官方 Chat Completions
//  - .openAICompatible   各厂商「OpenAI 兼容」端点
//  - .gemini             GenerateContent
//  - .ollama             本地推理

/// 预置模型：Model ID 与展示名分开，界面显示文档里的版本名，请求仍用真实 ID
struct AIProviderPresetModel: Identifiable, Hashable {
    let id: String
    let name: String

    init(_ id: String, _ name: String) {
        self.id = id
        self.name = name
    }
}

struct AIProviderPreset: Identifiable, Hashable {
    let id: String
    let name: String
    /// 推荐值：卡片上给出「推荐」标记
    let isRecommended: Bool
    let kind: AIProviderKind
    let baseURL: String
    /// 常用模型（仅作速填，不限制用户再添加其他模型）
    let models: [AIProviderPresetModel]
    /// 一行说明，用于卡片/菜单的浅色描述
    let note: String

    /// 品牌色/字标：服务商识别展示用（不使用第三方 Logo 图片）
    var brand: (color: UInt32, mark: String) {
        let map: [String: (UInt32, String)] = [
            "anthropic": (0xD97757, "A"),
            "openai": (0x10A37F, "O"),
            "deepseek": (0x4D6BFE, "D"),
            "volcengine": (0x1664FF, "火"),
            "dashscope": (0xFF6A00, "阿"),
            "hunyuan": (0x0052D9, "腾"),
            "bigmodel": (0x2F5BFF, "智"),
            "kimi": (0x111111, "K"),
            "siliconflow": (0x6B4BFF, "硅"),
            "minimax": (0xF23F5D, "M"),
            "gitee": (0xC71D23, "模"),
            "tianyi": (0x0068B7, "天"),
            "baidu": (0x2932E1, "百"),
            "iflytek": (0x0066FF, "讯"),
        ]
        return map[id] ?? (0x6B7280, String(name.prefix(1)))
    }

    /// 官方 API Key 管理页（表单里的「获取 API 密钥」链接）；没有则隐藏
    var apiKeyURL: URL? {
        let map: [String: String] = [
            "anthropic": "https://console.anthropic.com/settings/keys",
            "openai": "https://platform.openai.com/api-keys",
            "deepseek": "https://platform.deepseek.com/api_keys",
            "volcengine": "https://console.volcengine.com/ark",
            "dashscope": "https://bailian.console.aliyun.com/",
            "hunyuan": "https://console.cloud.tencent.com/hunyuan/api-key",
            "bigmodel": "https://bigmodel.cn/usercenter/apikeys",
            "kimi": "https://platform.moonshot.cn/console/api-keys",
            "siliconflow": "https://cloud.siliconflow.cn/account/ak",
            "minimax": "https://platform.minimaxi.com/user-center/basic-information/interface-key",
            "gitee": "https://ai.gitee.com/serverless-api",
            "tianyi": "https://ctxirang.ctyun.cn/maas/service/serviceGroup",
            "baidu": "https://console.bce.baidu.com/iam/#/iam/apikey/list",
            "iflytek": "https://console.xfyun.cn/app/myapp",
        ]
        return map[id].flatMap(URL.init(string:))
    }

    static let all: [AIProviderPreset] = [
        // MARK: 海外
        AIProviderPreset(
            id: "anthropic", name: "Anthropic", isRecommended: true,
            kind: .anthropic, baseURL: "https://api.anthropic.com/v1",
            models: [
                AIProviderPresetModel("claude-sonnet-5-5", "Claude Sonnet 5.5"),
                AIProviderPresetModel("claude-opus-4-6", "Claude Opus 4.6"),
                AIProviderPresetModel("claude-haiku-4-5", "Claude Haiku 4.5"),
            ],
            note: "Messages 协议，Claude 官方接口"
        ),
        AIProviderPreset(
            id: "openai", name: "OpenAI", isRecommended: false,
            kind: .openAI, baseURL: "https://api.openai.com/v1",
            models: [
                AIProviderPresetModel("gpt-6", "GPT-6"),
                AIProviderPresetModel("gpt-5.6", "GPT-5.6"),
            ],
            note: "官方 Chat Completions 接口"
        ),

        // MARK: 国内
        AIProviderPreset(
            id: "deepseek", name: "DeepSeek", isRecommended: false,
            kind: .openAICompatible, baseURL: "https://api.deepseek.com",
            models: [
                AIProviderPresetModel("deepseek-flash", "DeepSeek-V4.1-Flash-1017"),
                AIProviderPresetModel("deepseek-v4-pro", "DeepSeek-V4-Pro-0813"),
            ],
            note: "OpenAI 兼容协议，1M 上下文"
        ),
        AIProviderPreset(
            id: "volcengine", name: "火山引擎（方舟）", isRecommended: false,
            kind: .openAICompatible, baseURL: "https://ark.cn-beijing.volces.com/api/v3",
            models: [
                AIProviderPresetModel("doubao-seed-2-1-turbo-260628", "豆包 Seed 2.1 Turbo"),
                AIProviderPresetModel("doubao-seed-2.0-mini", "豆包 Seed 2.0 Mini"),
            ],
            note: "OpenAI 兼容协议，豆包系列"
        ),
        AIProviderPreset(
            id: "dashscope", name: "阿里云百炼", isRecommended: false,
            kind: .openAICompatible, baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            models: [
                AIProviderPresetModel("qwen3.8-max", "Qwen3.8-Max"),
                AIProviderPresetModel("qwen3.8-flash", "Qwen3.8-Flash"),
            ],
            note: "OpenAI 兼容模式，通义千问"
        ),
        AIProviderPreset(
            id: "hunyuan", name: "腾讯云混元", isRecommended: false,
            kind: .openAICompatible, baseURL: "https://api.hunyuan.cloud.tencent.com/v1",
            models: [
                AIProviderPresetModel("hunyuan-turbos-latest", "混元 TurboS"),
            ],
            note: "OpenAI 兼容协议"
        ),
        AIProviderPreset(
            id: "bigmodel", name: "智谱 BigModel", isRecommended: false,
            kind: .openAICompatible, baseURL: "https://open.bigmodel.cn/api/paas/v4",
            models: [
                AIProviderPresetModel("glm-5.3", "GLM-5.3"),
                AIProviderPresetModel("glm-5.3-flash", "GLM-5.3-Flash"),
            ],
            note: "OpenAI 兼容协议，GLM 系列"
        ),
        AIProviderPreset(
            id: "kimi", name: "Kimi（月之暗面）", isRecommended: false,
            kind: .openAICompatible, baseURL: "https://api.moonshot.cn/v1",
            models: [
                AIProviderPresetModel("kimi-k3", "Kimi K3"),
            ],
            note: "OpenAI 兼容协议，1M 上下文"
        ),
        AIProviderPreset(
            id: "siliconflow", name: "硅基流动", isRecommended: false,
            kind: .openAICompatible, baseURL: "https://api.siliconflow.cn/v1",
            models: [],
            note: "OpenAI 兼容协议，聚合多家模型，填密钥后同步"
        ),
        AIProviderPreset(
            id: "minimax", name: "MiniMax", isRecommended: false,
            kind: .openAICompatible, baseURL: "https://api.minimaxi.com/v1",
            models: [
                AIProviderPresetModel("MiniMax-M3", "MiniMax M3"),
            ],
            note: "OpenAI 兼容协议，1M 上下文"
        ),
        AIProviderPreset(
            id: "gitee", name: "模力方舟", isRecommended: false,
            kind: .openAICompatible, baseURL: "https://ai.gitee.com/v1",
            models: [],
            note: "OpenAI 兼容协议，Gitee AI，填密钥后同步"
        ),
        AIProviderPreset(
            id: "baidu", name: "百度千帆（文心）", isRecommended: false,
            kind: .openAICompatible, baseURL: "https://qianfan.baidubce.com/v2",
            models: [],
            note: "OpenAI 兼容协议，模型 ID 以千帆控制台为准"
        ),
        AIProviderPreset(
            id: "iflytek", name: "讯飞星火", isRecommended: false,
            kind: .openAICompatible, baseURL: "https://spark-api-open.xf-yun.com/v1",
            models: [],
            note: "OpenAI 兼容协议，模型 ID 以星火控制台为准"
        ),
        AIProviderPreset(
            id: "tianyi", name: "天翼云（息壤）", isRecommended: false,
            kind: .openAICompatible, baseURL: "https://ai.ctaigw.cn/coding/v1",
            models: [],
            note: "OpenAI 兼容协议，星辰 TokenHub / 息壤"
        ),

        // MARK: 兜底
        AIProviderPreset(
            id: "custom", name: "自定义模型", isRecommended: false,
            kind: .openAICompatible, baseURL: "",
            models: [],
            note: "手动填写 Base URL 与模型"
        ),
    ]
}

extension AIProviderPreset {
    /// 由已配置的服务商反查预设：与模型管理页 existingProvider 同一匹配约定
    /// （kind + 归一化 baseURL 优先，仅 baseURL 兜底）。用于匹配预设的品牌色/字标。
    static func preset(matching config: AIProviderConfig) -> AIProviderPreset? {
        let normalized = config.normalizedBaseURL
        guard !normalized.isEmpty else { return nil }
        return all.first { $0.id != "custom" && $0.kind == config.kind && $0.baseURL == normalized }
            ?? all.first { $0.id != "custom" && $0.baseURL == normalized }
    }
}
