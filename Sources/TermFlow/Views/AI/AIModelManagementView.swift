import SwiftUI
import AppKit

// MARK: - 模型管理（v0.28.109）
//
// 结构与参考截图一致：
//   设置 › 模型 → 「模型管理」说明 + 「添加模型」→ 模型 / 服务商 / 操作 三列表格
//   添加模型 → 选择服务商（自定义模型 或 服务商宫格）→ 对应表单
// 内置模型只保留常用稳定版本；其余通过服务商的模型列表接口同步（见 AIModelCatalog）。

struct AIModelManagementPane: View {
    @ObservedObject var store: AIProviderStore

    @State private var addFlow: AddModelFlowRequest?
    @State private var editing: EditModelPayload?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            intro
            table
        }
        .sheet(item: $addFlow) { request in
            AddModelFlowSheet(store: store, request: request)
        }
        .sheet(item: $editing) { payload in
            CustomModelFormView(store: store,
                                onClose: { editing = nil },
                                editing: payload)
        }
        .onAppear {
#if DEBUG
            // 截图核对：TERMFLOW_VERIFY_MODEL_FLOW=picker|provider|custom
            switch ProcessInfo.processInfo.environment["TERMFLOW_VERIFY_MODEL_FLOW"] {
            case "picker":
                addFlow = .picker
            case "provider":
                if let preset = AIProviderPreset.all.first(where: { $0.id == "deepseek" }) {
                    addFlow = .provider(preset)
                }
            case "custom":
                addFlow = .custom
            default:
                break
            }
#endif
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("模型管理")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Text("配置 API key 添加更多可用模型，预置模型默认使用稳定版本。")
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Button {
                addFlow = .picker
            } label: {
                Label("添加模型", systemImage: "plus")
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            .controlSize(.small)
            .clickableCursor()
            .padding(.top, 6)
        }
    }

    // MARK: 表格

    private var table: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("模型")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("服务商")
                    .frame(width: 180, alignment: .leading)
                Text("操作")
                    .frame(width: 56, alignment: .trailing)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(TermFlowPalette.panelSubBackground)

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            if store.models.isEmpty {
                emptyRow
            } else {
                ForEach(Array(store.models.enumerated()), id: \.element.id) { index, model in
                    modelRow(model)
                    if index < store.models.count - 1 {
                        Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
                    }
                }
            }
        }
        .background(TermFlowPalette.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(TermFlowPalette.divider)
        )
    }

    private var emptyRow: some View {
        HStack(spacing: 0) {
            Text("暂无自定义模型，你可以")
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Button("在这里添加自定义模型") {
                addFlow = .custom
            }
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(TermFlowPalette.accent)
            .underline()
            .clickableCursor()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
    }

    private func modelRow(_ model: AIModelConfig) -> some View {
        let provider = store.providers.first { $0.id == model.providerID }
        let providerName = provider?.name ?? "未知服务商"
        let isDefault = store.activeModelID == model.id
        return HStack(spacing: 12) {
            HStack(spacing: 6) {
                Text(model.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                if isDefault {
                    Text("默认")
                        .font(.system(size: 9, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(TermFlowPalette.accent.opacity(0.12)))
                        .foregroundStyle(TermFlowPalette.accent)
                }
                Spacer(minLength: 8)
                if model.title != model.modelID {
                    Text(model.modelID)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(providerName)
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
                .frame(width: 180, alignment: .leading)

            HStack(spacing: 2) {
                if let provider {
                    TermFlowIconButton(systemImage: "pencil",
                                       size: .compact,
                                       help: "编辑模型与连接信息") {
                        editing = EditModelPayload(model: model, provider: provider)
                    }
                }
                TermFlowIconButton(systemImage: "trash",
                                   size: .compact,
                                   role: .destructive,
                                   help: "删除模型") {
                    store.removeModel(model.id)
                }
            }
            .frame(width: 56, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .contentShape(Rectangle())
        .onTapGesture { store.selectModel(model.id) }
        .help("点击设为默认模型：\(model.modelID)")
    }
}

// MARK: - 添加流程（选择服务商 / 两种表单）

/// 编辑模型：模型与其所属服务商一起回填
/// （服务商不再有独立管理入口，连接信息与密钥都在这里编辑）
struct EditModelPayload: Identifiable {
    let model: AIModelConfig
    let provider: AIProviderConfig
    var id: String { model.id }
}

/// 添加模型流程的入口状态（item 式 sheet：保证初始步骤与数据同时生效）
enum AddModelFlowRequest: Identifiable {
    case picker
    case provider(AIProviderPreset)
    case custom

    var id: String {
        switch self {
        case .picker: return "picker"
        case .provider(let preset): return "provider." + preset.id
        case .custom: return "custom"
        }
    }
}

struct AddModelFlowSheet: View {
    @ObservedObject var store: AIProviderStore
    let request: AddModelFlowRequest

    @Environment(\.dismiss) private var dismiss

    private enum Step: Equatable {
        case picker
        case preset(AIProviderPreset)
        case custom
    }

    @State private var step: Step

    init(store: AIProviderStore, request: AddModelFlowRequest) {
        self.store = store
        self.request = request
        switch request {
        case .picker:
            _step = State(initialValue: .picker)
        case .provider(let preset):
            _step = State(initialValue: .preset(preset))
        case .custom:
            _step = State(initialValue: .custom)
        }
    }

    var body: some View {
        Group {
            switch step {
            case .picker:
                AddModelPickerView(
                    onClose: { dismiss() },
                    onPick: { step = .preset($0) },
                    onCustom: { step = .custom }
                )
            case .preset(let preset):
                ProviderModelFormView(
                    store: store,
                    initialPreset: preset,
                    onBack: { step = .picker },
                    onClose: { dismiss() }
                )
            case .custom:
                CustomModelFormView(
                    store: store,
                    onBack: { step = .picker },
                    onClose: { dismiss() }
                )
            }
        }
    }
}

// MARK: 选择服务商

private struct AddModelPickerView: View {
    let onClose: () -> Void
    let onPick: (AIProviderPreset) -> Void
    let onCustom: () -> Void

    private var presets: [AIProviderPreset] {
        AIProviderPreset.all.filter { $0.id != "custom" }
    }

    private let columns = [GridItem(.flexible(), spacing: 10),
                           GridItem(.flexible(), spacing: 10)]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ModelFormHeader(title: "添加模型", onBack: nil, onClose: onClose)

            VStack(alignment: .leading, spacing: 14) {
                pickerTile(title: "自定义模型") {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(TermFlowPalette.cardBackground)
                        .overlay {
                            Image(systemName: "cube")
                                .font(.system(size: 12))
                                .foregroundStyle(TermFlowPalette.textPrimary)
                        }
                        .frame(width: 28, height: 28)
                } action: {
                    onCustom()
                }

                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(presets) { preset in
                        pickerTile(title: preset.name) {
                            ProviderMark(preset: preset)
                        } action: {
                            onPick(preset)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
        .frame(width: 560)
        .background(TermFlowPalette.panelBackground)
    }

    private func pickerTile<Leading: View>(title: String,
                                           @ViewBuilder leading: () -> Leading,
                                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                leading()

                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .padding(.horizontal, 10)
            .frame(height: 48)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(TermFlowPalette.panelSubBackground)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }
}

// MARK: - 通过服务商添加

private struct ProviderModelFormView: View {
    @ObservedObject var store: AIProviderStore
    let initialPreset: AIProviderPreset
    let onBack: () -> Void
    let onClose: () -> Void

    @State private var preset: AIProviderPreset
    @State private var availableModels: [AIProviderPresetModel]
    @State private var selectedModelID: String
    @State private var displayName = ""
    @State private var apiKey = ""
    @State private var showKey = false
    @State private var advancedExpanded = true

    @State private var inputTokens = ""
    @State private var outputTokens = ""
    @State private var toolRounds = "500"
    @State private var temperature = ""
    @State private var topP = ""
    @State private var topK = ""

    @State private var syncing = false
    @State private var syncMessage: String?
    @State private var errorMessage: String?
    @State private var isSaving = false

    init(store: AIProviderStore,
         initialPreset: AIProviderPreset,
         onBack: @escaping () -> Void,
         onClose: @escaping () -> Void) {
        self.store = store
        self.initialPreset = initialPreset
        self.onBack = onBack
        self.onClose = onClose
        let cached = AIModelCatalog().cachedModels(for: initialPreset.baseURL)
        let merged = Self.merge(initialPreset.models, cached)
        _preset = State(initialValue: initialPreset)
        _availableModels = State(initialValue: merged)
        _selectedModelID = State(initialValue: merged.first?.id ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            ModelFormHeader(title: "通过服务商添加", onBack: onBack, onClose: onClose)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    providerField
                    modelField
                    displayNameField
                    apiKeyField
                    advancedSection
                    if let syncMessage {
                        Text(syncMessage)
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.statusError)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
            }

            ModelFormFooter(addDisabled: !canAdd || isSaving,
                            onReset: reset,
                            onAdd: add)
        }
        .frame(width: 560, height: 660)
        .background(TermFlowPalette.panelBackground)
    }

    // MARK: 字段

    private var providerField: some View {
        VStack(alignment: .leading, spacing: 7) {
            RequiredLabel(text: "服务商", required: true)
            FormMenuField(items: AIProviderPreset.all.filter { $0.id != "custom" },
                          selection: presetBinding,
                          title: { $0.name })
        }
    }

    private var modelField: some View {
        VStack(alignment: .leading, spacing: 7) {
            RequiredLabel(text: "模型", required: true)
            HStack(spacing: 6) {
                if availableModels.isEmpty {
                    FormTextField(placeholder: "输入模型 ID", text: $selectedModelID,
                                  monospaced: true)
                } else {
                    FormMenuField(items: availableModels,
                                  selection: selectedModelBinding,
                                  title: { $0.name })
                    Button {
                        refreshModels()
                    } label: {
                        Group {
                            if syncing {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                        }
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .frame(width: 30, height: 34)
                        .background(FormFieldBackground())
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                    .disabled(syncing)
                    .help("从服务商同步最新模型列表")
                }
            }
            Text(availableModels.isEmpty
                 ? "该服务商暂无内置模型，可直接填写模型 ID，或配置密钥后点刷新同步。"
                 : "预置为常用稳定版本；点右侧刷新可从服务商拉取最新模型。")
                .font(.system(size: 10.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var displayNameField: some View {
        VStack(alignment: .leading, spacing: 7) {
            RequiredLabel(text: "模型展示名称")
            HStack(spacing: 0) {
                TextField("请输入模型展示名称", text: $displayName)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .padding(.horizontal, 10)
                Text("\(displayName.count)/64")
                    .font(.system(size: 10.5))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .padding(.trailing, 10)
            }
            .frame(height: 34)
            .background(FormFieldBackground())
            .onChange(of: displayName) { _, value in
                if value.count > 64 { displayName = String(value.prefix(64)) }
            }
            Text("在模型列表中展示的名称，未设置时默认显示 Model ID。")
                .font(.system(size: 10.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
    }

    private var apiKeyField: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                RequiredLabel(text: "API 密钥", required: preset.kind != .ollama)
                Spacer(minLength: 8)
                if let url = preset.apiKeyURL {
                    Link("获取 API 密钥", destination: url)
                        .font(.system(size: 11))
                        .underline()
                }
            }
            FormSecureField(placeholder: "请输入 API Key",
                            text: $apiKey,
                            showText: $showKey)
        }
    }

    private var advancedSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            AdvancedToggle(expanded: $advancedExpanded)
            if advancedExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    Text("上下文窗口（Token）")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    TokenValueRow(label: "输入", text: $inputTokens,
                                  presets: [("128k", 131_072), ("256k", 262_144),
                                            ("512k", 524_288), ("1M", 1_048_576)])
                    TokenValueRow(label: "输出", text: $outputTokens,
                                  presets: [("4k", 4_096), ("16k", 16_384),
                                            ("32k", 32_768), ("128k", 131_072)])
                }

                VStack(alignment: .leading, spacing: 7) {
                    RequiredLabel(text: "工具调用轮数")
                    FormTextField(placeholder: "请输入数值", text: $toolRounds)
                }

                VStack(alignment: .leading, spacing: 7) {
                    RequiredLabel(text: "思考模式")
                    InfoBox(text: "当前模型支持思考强度调节。添加后，可在聊天界面的模型列表中选择不同的思考强度。")
                }

                VStack(alignment: .leading, spacing: 7) {
                    RequiredLabel(text: "采样参数")
                    LabeledNumberRow(label: "Temperature",
                                     placeholder: "留空使用最佳配置，或输入 0 ~ 2 之间的数值",
                                     text: $temperature)
                    LabeledNumberRow(label: "Top P",
                                     placeholder: "留空使用最佳配置，或输入 0 ~ 1 之间的数值",
                                     text: $topP)
                    LabeledNumberRow(label: "Top K",
                                     placeholder: "留空使用最佳配置，或输入 1 ~ 100 之间的数值",
                                     text: $topK)
                }
            }
        }
    }

    // MARK: 绑定

    /// 下拉显示官方文档里的模型名，请求仍用真实 Model ID
    private var selectedModel: AIProviderPresetModel {
        availableModels.first { $0.id == selectedModelID }
            ?? AIProviderPresetModel(selectedModelID, selectedModelID)
    }

    private var selectedModelBinding: Binding<AIProviderPresetModel> {
        Binding(get: { selectedModel }, set: { selectedModelID = $0.id })
    }

    private var presetBinding: Binding<AIProviderPreset> {
        Binding(
            get: { preset },
            set: { applyPreset($0) }
        )
    }

    private func applyPreset(_ newPreset: AIProviderPreset) {
        preset = newPreset
        let merged = Self.merge(newPreset.models,
                                AIModelCatalog().cachedModels(for: newPreset.baseURL))
        availableModels = merged
        selectedModelID = merged.first?.id ?? ""
        apiKey = ""
        errorMessage = nil
        syncMessage = nil
    }

    private var canAdd: Bool {
        !selectedModelID.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var existingProvider: AIProviderConfig? {
        let normalized = normalizedURL(preset.baseURL)
        return store.providers.first {
            $0.kind == preset.kind && $0.normalizedBaseURL == normalized
        } ?? store.providers.first {
            $0.normalizedBaseURL == normalized
        }
    }

    // MARK: 动作

    private func refreshModels() {
        guard !syncing else { return }
        syncing = true
        syncMessage = nil
        Task {
            do {
                let key: String?
                if !apiKey.isEmpty {
                    key = apiKey
                } else if let existing = existingProvider {
                    key = await SecretStore.shared.readSecretAsync(account: existing.apiKeyAccount)
                } else {
                    key = nil
                }
                let ids = try await AIModelCatalog()
                    .listModels(kind: preset.kind, baseURL: preset.baseURL, apiKey: key)
                let merged = Self.merge(preset.models, ids)
                availableModels = merged
                if selectedModelID.isEmpty { selectedModelID = merged.first?.id ?? "" }
                syncMessage = "已同步 \(ids.count) 个模型"
            } catch {
                syncMessage = error.localizedDescription
            }
            syncing = false
        }
    }

    private func reset() {
        displayName = ""
        apiKey = ""
        advancedExpanded = true
        inputTokens = ""
        outputTokens = ""
        toolRounds = "500"
        temperature = ""
        topP = ""
        topK = ""
        errorMessage = nil
        syncMessage = nil
    }

    private func add() {
        let modelID = selectedModelID.trimmingCharacters(in: .whitespaces)
        guard !modelID.isEmpty else {
            errorMessage = "请选择或填写模型 ID"
            return
        }
        let existing = existingProvider
        if preset.kind != .ollama,
           apiKey.trimmingCharacters(in: .whitespaces).isEmpty,
           !(existing.map { store.hasAPIKey(for: $0.id) } ?? false) {
            errorMessage = "请输入 API 密钥"
            return
        }
        errorMessage = nil
        isSaving = true
        Task {
            do {
                let provider = try await resolveProvider(existing: existing)
                let capabilities: AIModelCapabilities =
                    preset.kind == .ollama ? .ollamaChat : .openAIChat
                let config = AIModelConfig(
                    providerID: provider.id,
                    modelID: modelID,
                    displayName: displayName.trimmingCharacters(in: .whitespaces).isEmpty
                        ? selectedModel.name : displayName.trimmingCharacters(in: .whitespaces),
                    capabilities: capabilities,
                    contextInputTokens: Int(inputTokens),
                    contextOutputTokens: Int(outputTokens),
                    toolRoundLimit: Int(toolRounds),
                    modelFamily: nil,
                    reasoningParameter: nil,
                    reasoningValues: [],
                    temperature: Double(temperature),
                    topP: Double(topP),
                    topK: Int(topK)
                )
                if store.models.contains(where: { $0.id == config.id }) {
                    errorMessage = "该模型已存在"
                    isSaving = false
                    return
                }
                store.addModel(config)
                isSaving = false
                onClose()
            } catch {
                errorMessage = error.localizedDescription
                isSaving = false
            }
        }
    }

    private func resolveProvider(existing: AIProviderConfig?) async throws -> AIProviderConfig {
        if let existing {
            if !apiKey.isEmpty {
                try await store.updateProvider(existing, apiKey: apiKey)
            }
            return existing
        }
        let config = AIProviderConfig(kind: preset.kind,
                                      name: preset.name,
                                      baseURL: preset.baseURL)
        try await store.addProvider(config, apiKey: apiKey.isEmpty ? nil : apiKey)
        return config
    }

    // MARK: 辅助

    /// 合并「预置模型（带展示名）」与同步回来的 Model ID；按 ID 去重，预置名优先
    static func merge(_ first: [AIProviderPresetModel],
                      _ second: [String]) -> [AIProviderPresetModel] {
        var seen = Set<String>()
        var result: [AIProviderPresetModel] = []
        for model in first where !model.id.isEmpty && !seen.contains(model.id) {
            seen.insert(model.id)
            result.append(model)
        }
        for id in second where !id.isEmpty && !seen.contains(id) {
            seen.insert(id)
            result.append(AIProviderPresetModel(id, id))
        }
        return result
    }

    private func normalizedURL(_ value: String) -> String {
        var result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasSuffix("/") { result.removeLast() }
        return result
    }
}

// MARK: - 自定义模型

private struct CustomModelFormView: View {
    @ObservedObject var store: AIProviderStore
    let onBack: (() -> Void)?
    let onClose: () -> Void
    /// 非空 = 编辑模式：回填服务商与模型，保存时一起更新
    let editing: EditModelPayload?

    init(store: AIProviderStore,
         onBack: (() -> Void)? = nil,
         onClose: @escaping () -> Void,
         editing: EditModelPayload? = nil) {
        self.store = store
        self.onBack = onBack
        self.onClose = onClose
        self.editing = editing
        guard let editing else { return }
        let provider = editing.provider
        let model = editing.model
        _format = State(initialValue: provider.kind == .openAI ? .openAICompatible : provider.kind)
        _baseURL = State(initialValue: provider.baseURL)
        _isFullURL = State(initialValue: provider.isFullURL)
        _modelID = State(initialValue: model.modelID)
        _displayName = State(initialValue: model.displayName == model.modelID ? "" : model.displayName)
        _modelFamily = State(initialValue: model.modelFamily ?? "默认")
        _inputTokens = State(initialValue: model.contextInputTokens.map(String.init) ?? "")
        _outputTokens = State(initialValue: model.contextOutputTokens.map(String.init) ?? "")
        _toolRounds = State(initialValue: model.toolRoundLimit.map(String.init) ?? "500")
        _supportsImage = State(initialValue: model.capabilities.vision)
        _reasoningParameter = State(initialValue: model.reasoningParameter ?? "")
        _reasoningValues = State(initialValue: model.reasoningValues)
        _temperature = State(initialValue: model.temperature.map(Self.numberText) ?? "")
        _topP = State(initialValue: model.topP.map(Self.numberText) ?? "")
        _topK = State(initialValue: model.topK.map(String.init) ?? "")
    }

    @State private var format: AIProviderKind = .openAICompatible
    @State private var baseURL = ""
    @State private var isFullURL = false
    @State private var modelID = ""
    @State private var displayName = ""
    @State private var apiKey = ""
    @State private var showKey = false
    @State private var advancedExpanded = true

    @State private var modelFamily = "默认"
    @State private var inputTokens = ""
    @State private var outputTokens = ""
    @State private var toolRounds = "500"
    @State private var supportsImage = false
    @State private var reasoningParameter = ""
    @State private var reasoningValues: [String] = []
    @State private var reasoningDraft = ""
    @State private var temperature = ""
    @State private var topP = ""
    @State private var topK = ""

    @State private var errorMessage: String?
    @State private var isSaving = false

    private let formats: [AIProviderKind] = [.openAICompatible, .anthropic, .gemini, .ollama]
    private let families = ["默认", "OpenAI", "Claude", "Gemini", "Qwen", "Llama",
                            "GLM", "DeepSeek", "Mistral"]

    var body: some View {
        VStack(spacing: 0) {
            ModelFormHeader(title: editing == nil ? "自定义模型" : "编辑模型",
                            onBack: onBack,
                            onClose: onClose)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    formatField
                    baseURLField
                    modelIDField
                    displayNameField
                    apiKeyField
                    advancedSection
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.statusError)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
            }

            ModelFormFooter(addTitle: editing == nil ? "添加模型" : "保存修改",
                            addDisabled: !canAdd || isSaving,
                            onReset: reset,
                            onAdd: add)
        }
        .frame(width: 560, height: 660)
        .background(TermFlowPalette.panelBackground)
    }

    // MARK: 字段

    private var formatField: some View {
        VStack(alignment: .leading, spacing: 7) {
            RequiredLabel(text: "API 格式", required: true)
            FormMenuField(items: formats,
                          selection: formatBinding,
                          title: { Self.formatTitle($0) })
        }
    }

    private var baseURLField: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                RequiredLabel(text: "自定义请求地址", required: true)
                Spacer(minLength: 8)
                if format == .openAICompatible {
                    HStack(spacing: 6) {
                        Image(systemName: "link")
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                        Text("完整 URL")
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                        Toggle("", isOn: $isFullURL)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                    }
                }
            }
            FormTextField(placeholder: "例如 https://api.openai.com/v1",
                          text: $baseURL,
                          monospaced: true)
            Text(isFullURL
                 ? "按完整地址请求，不再追加 /chat/completions。"
                 : "请填写兼容 OpenAI API 的服务端点地址，不要以斜杠结尾。/chat/completions 将会被补充到你填写的地址末尾。")
                .font(.system(size: 10.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var modelIDField: some View {
        VStack(alignment: .leading, spacing: 7) {
            RequiredLabel(text: "模型 ID", required: true)
            FormTextField(placeholder: "输入模型 ID", text: $modelID, monospaced: true)
                .disabled(editing != nil)
                .opacity(editing == nil ? 1 : 0.6)
            if editing != nil {
                Text("模型 ID 用于标识模型，创建后不可修改；如需更换请删除后重新添加。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
    }

    private var displayNameField: some View {
        VStack(alignment: .leading, spacing: 7) {
            RequiredLabel(text: "模型展示名称")
            HStack(spacing: 0) {
                TextField("请输入模型展示名称", text: $displayName)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .padding(.horizontal, 10)
                Text("\(displayName.count)/64")
                    .font(.system(size: 10.5))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .padding(.trailing, 10)
            }
            .frame(height: 34)
            .background(FormFieldBackground())
            .onChange(of: displayName) { _, value in
                if value.count > 64 { displayName = String(value.prefix(64)) }
            }
            Text("在模型列表中展示的名称，未设置时默认显示 Model ID。")
                .font(.system(size: 10.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
    }

    private var apiKeyField: some View {
        VStack(alignment: .leading, spacing: 7) {
            RequiredLabel(text: "API 密钥", required: format != .ollama)
            FormSecureField(placeholder: "请输入 API Key",
                            text: $apiKey,
                            showText: $showKey)
        }
    }

    private var advancedSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            AdvancedToggle(expanded: $advancedExpanded)
            if advancedExpanded {
                VStack(alignment: .leading, spacing: 7) {
                    RequiredLabel(text: "模型系列")
                    FormMenuField(items: families, selection: $modelFamily, title: { $0 })
                    Text("针对特定模型系列优化了 Prompt 和超参，未选择时使用默认配置。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("上下文窗口（Token）")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    TokenValueRow(label: "输入", text: $inputTokens,
                                  presets: [("128k", 131_072), ("256k", 262_144),
                                            ("512k", 524_288), ("1M", 1_048_576)])
                    TokenValueRow(label: "输出", text: $outputTokens,
                                  presets: [("4k", 4_096), ("16k", 16_384),
                                            ("32k", 32_768), ("128k", 131_072)])
                }

                VStack(alignment: .leading, spacing: 7) {
                    RequiredLabel(text: "工具调用轮数")
                    FormTextField(placeholder: "请输入数值", text: $toolRounds)
                }

                VStack(alignment: .leading, spacing: 7) {
                    RequiredLabel(text: "支持图片输入")
                    HStack(spacing: 18) {
                        radioOption("支持", selected: supportsImage) { supportsImage = true }
                        radioOption("不支持", selected: !supportsImage) { supportsImage = false }
                    }
                }

                VStack(alignment: .leading, spacing: 7) {
                    RequiredLabel(text: "思考模式")
                    Text("根据模型 API 文档填写思考强度参数路径，例如 reasoning_effort 或 reasoning.effort，嵌套字段用点号分隔。下方填写模型支持的强度值，按回车添加。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 0) {
                        Text("参数名")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .frame(width: 70)
                            .frame(maxHeight: .infinity)
                            .background(TermFlowPalette.panelSubBackground.opacity(0.6))
                        Rectangle().fill(TermFlowPalette.divider).frame(width: 1)
                        TextField("reasoning_effort", text: $reasoningParameter)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .padding(.horizontal, 8)
                    }
                    .frame(height: 34)
                    .background(FormFieldBackground())
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    reasoningValueEditor
                }

                VStack(alignment: .leading, spacing: 7) {
                    RequiredLabel(text: "采样参数")
                    LabeledNumberRow(label: "Temperature",
                                     placeholder: "留空使用最佳配置，或输入 0 ~ 2 之间的数值",
                                     text: $temperature)
                    LabeledNumberRow(label: "Top P",
                                     placeholder: "留空使用最佳配置，或输入 0 ~ 1 之间的数值",
                                     text: $topP)
                    LabeledNumberRow(label: "Top K",
                                     placeholder: "留空使用最佳配置，或输入 1 ~ 100 之间的数值",
                                     text: $topK)
                }
            }
        }
    }

    private var reasoningValueEditor: some View {
        HStack(spacing: 6) {
            Text("可选值列表")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .fixedSize()

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(reasoningValues, id: \.self) { value in
                        HStack(spacing: 4) {
                            Text(value)
                                .font(.system(size: 11))
                                .foregroundStyle(TermFlowPalette.textPrimary)
                            Button {
                                reasoningValues.removeAll { $0 == value }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8, weight: .semibold))
                                    .termFlowIconHover(tint: TermFlowPalette.textTertiary, cornerRadius: 3)
                            }
                            .buttonStyle(.plain)
                            .clickableCursor()
                            .help("移除该可选值")
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(TermFlowPalette.panelSubBackground)
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 6) {
                    ForEach(["默认", "关闭"], id: \.self) { suggestion in
                        if !reasoningValues.contains(suggestion) {
                            Button(suggestion) { addReasoningValue(suggestion) }
                                .buttonStyle(.plain)
                                .font(.system(size: 11))
                                .foregroundStyle(TermFlowPalette.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(TermFlowPalette.panelSubBackground)
                                )
                                .clickableCursor()
                        }
                    }
                    TextField("输入思考强度，如 low、high，回车添加", text: $reasoningDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                        .onSubmit { addReasoningValue(reasoningDraft) }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(FormFieldBackground())
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    // MARK: 绑定 / 辅助

    private var formatBinding: Binding<AIProviderKind> {
        Binding(
            get: { format },
            set: { newFormat in
                format = newFormat
                if newFormat != .openAICompatible { isFullURL = false }
                if let defaultURL = Self.defaultURL(for: newFormat) {
                    baseURL = defaultURL
                }
            }
        )
    }

    static func formatTitle(_ kind: AIProviderKind) -> String {
        switch kind {
        case .anthropic: return "Anthropic Messages 格式"
        case .gemini: return "Google Gemini 格式"
        case .ollama: return "Ollama 格式"
        default: return "OpenAI Chat Completions 格式"
        }
    }

    private static func defaultURL(for kind: AIProviderKind) -> String? {
        switch kind {
        case .anthropic: return kind.defaultBaseURL
        case .gemini: return kind.defaultBaseURL
        case .ollama: return kind.defaultBaseURL
        default: return nil
        }
    }

    private func addReasoningValue(_ raw: String) {
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, !reasoningValues.contains(value) else {
            reasoningDraft = ""
            return
        }
        reasoningValues.append(value)
        reasoningDraft = ""
    }

    private func radioOption(_ title: String,
                             selected: Bool,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                ZStack {
                    Circle()
                        .strokeBorder(selected ? TermFlowPalette.accent
                                      : TermFlowPalette.textTertiary.opacity(0.6),
                                      lineWidth: selected ? 1.5 : 1.2)
                        .frame(width: 14, height: 14)
                    if selected {
                        Circle().fill(TermFlowPalette.accent).frame(width: 6, height: 6)
                    }
                }
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textPrimary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }

    private var canAdd: Bool {
        !baseURL.trimmingCharacters(in: .whitespaces).isEmpty
            && !modelID.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var existingProvider: AIProviderConfig? {
        let normalized = normalizedURL(baseURL)
        guard !normalized.isEmpty else { return nil }
        return store.providers.first {
            $0.kind == format && $0.normalizedBaseURL == normalized
        } ?? store.providers.first {
            $0.normalizedBaseURL == normalized
        }
    }

    private func reset() {
        format = .openAICompatible
        baseURL = ""
        isFullURL = false
        modelID = ""
        displayName = ""
        apiKey = ""
        advancedExpanded = true
        modelFamily = "默认"
        inputTokens = ""
        outputTokens = ""
        toolRounds = "500"
        supportsImage = false
        reasoningParameter = ""
        reasoningValues = []
        reasoningDraft = ""
        temperature = ""
        topP = ""
        topK = ""
        errorMessage = nil
    }

    private static func numberText(_ value: Double) -> String {
        String(format: "%g", value)
    }

    private func add() {
        if let editing {
            save(editing)
            return
        }
        let trimmedURL = normalizedURL(baseURL)
        let trimmedModelID = modelID.trimmingCharacters(in: .whitespaces)
        guard !trimmedURL.isEmpty else {
            errorMessage = "请填写自定义请求地址"
            return
        }
        guard URL(string: trimmedURL)?.host != nil else {
            errorMessage = "请求地址格式不正确"
            return
        }
        guard !trimmedModelID.isEmpty else {
            errorMessage = "请填写模型 ID"
            return
        }
        let existing = existingProvider
        if format != .ollama,
           apiKey.trimmingCharacters(in: .whitespaces).isEmpty,
           !(existing.map { store.hasAPIKey(for: $0.id) } ?? false) {
            errorMessage = "请输入 API 密钥"
            return
        }
        errorMessage = nil
        isSaving = true
        Task {
            do {
                let provider = try await resolveProvider(existing: existing, url: trimmedURL)
                var capabilities: AIModelCapabilities =
                    format == .ollama ? .ollamaChat : .openAIChat
                capabilities.vision = supportsImage
                let config = AIModelConfig(
                    providerID: provider.id,
                    modelID: trimmedModelID,
                    displayName: displayName.trimmingCharacters(in: .whitespaces).isEmpty
                        ? nil : displayName.trimmingCharacters(in: .whitespaces),
                    capabilities: capabilities,
                    contextInputTokens: Int(inputTokens),
                    contextOutputTokens: Int(outputTokens),
                    toolRoundLimit: Int(toolRounds),
                    modelFamily: modelFamily == "默认" ? nil : modelFamily,
                    reasoningParameter: reasoningParameter
                        .trimmingCharacters(in: .whitespaces).isEmpty
                        ? nil : reasoningParameter.trimmingCharacters(in: .whitespaces),
                    reasoningValues: reasoningValues,
                    temperature: Double(temperature),
                    topP: Double(topP),
                    topK: Int(topK)
                )
                if store.models.contains(where: { $0.id == config.id }) {
                    errorMessage = "该模型已存在"
                    isSaving = false
                    return
                }
                store.addModel(config)
                isSaving = false
                onClose()
            } catch {
                errorMessage = error.localizedDescription
                isSaving = false
            }
        }
    }

    /// 编辑模式保存：服务商连接信息与模型配置一起更新
    private func save(_ payload: EditModelPayload) {
        let trimmedURL = normalizedURL(baseURL)
        guard URL(string: trimmedURL)?.host != nil else {
            errorMessage = "请求地址格式不正确"
            return
        }
        var provider = payload.provider
        if provider.kind != .openAI {
            provider.kind = format
        }
        provider.baseURL = trimmedURL
        provider.isFullURL = isFullURL
        provider.requiresAPIKey = format != .ollama

        var model = payload.model
        let trimmedName = displayName.trimmingCharacters(in: .whitespaces)
        model.displayName = trimmedName.isEmpty ? model.modelID : trimmedName
        var capabilities: AIModelCapabilities =
            format == .ollama ? .ollamaChat : .openAIChat
        capabilities.vision = supportsImage
        model.capabilities = capabilities
        model.contextInputTokens = Int(inputTokens)
        model.contextOutputTokens = Int(outputTokens)
        model.toolRoundLimit = Int(toolRounds)
        model.modelFamily = modelFamily == "默认" ? nil : modelFamily
        let trimmedParameter = reasoningParameter.trimmingCharacters(in: .whitespaces)
        model.reasoningParameter = trimmedParameter.isEmpty ? nil : trimmedParameter
        model.reasoningValues = reasoningValues
        model.temperature = Double(temperature)
        model.topP = Double(topP)
        model.topK = Int(topK)

        errorMessage = nil
        isSaving = true
        Task {
            do {
                try await store.updateProvider(provider,
                                               apiKey: apiKey.isEmpty ? nil : apiKey)
                store.updateModel(model)
                isSaving = false
                onClose()
            } catch {
                errorMessage = error.localizedDescription
                isSaving = false
            }
        }
    }

    private func resolveProvider(existing: AIProviderConfig?,
                                 url: String) async throws -> AIProviderConfig {
        if let existing {
            if !apiKey.isEmpty {
                try await store.updateProvider(existing, apiKey: apiKey)
            }
            return existing
        }
        let host = URL(string: url)?.host ?? "自定义模型"
        let config = AIProviderConfig(kind: format,
                                      name: host,
                                      baseURL: url,
                                      requiresAPIKey: format != .ollama,
                                      isFullURL: isFullURL)
        try await store.addProvider(config, apiKey: apiKey.isEmpty ? nil : apiKey)
        return config
    }

    private func normalizedURL(_ value: String) -> String {
        var result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasSuffix("/") { result.removeLast() }
        return result
    }
}

/// 厂商官方 Logo 加载器：随包内置的 SVG 矢量资源，离线可用、Retina 下清晰。
/// 图标以 `currentColor` 占位，运行时按明暗模式替换为可读中性色，保证深浅色都可辨识；
/// 风格与系统符号一致（单色），不引入额外底色/字标。
@MainActor
enum AIProviderLogo {
    private static var cache: [String: NSImage] = [:]

    /// 指定预设 id 的官方 Logo；无内置素材返回 nil（调用方回退系统符号）。
    static func image(id: String, isDark: Bool) -> NSImage? {
        let key = "\(id)-\(isDark ? "dark" : "light")"
        if let cached = cache[key] { return cached }
        guard let url = url(for: id),
              var svg = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        svg = svg.replacingOccurrences(of: "currentColor", with: isDark ? "#F5F5F7" : "#1D1D1F")
        guard let data = svg.data(using: .utf8),
              let image = NSImage(data: data) else { return nil }
        cache[key] = image
        return image
    }

    private static func url(for id: String) -> URL? {
        Bundle.module.url(forResource: id, withExtension: "svg", subdirectory: "ProviderLogos")
            ?? Bundle.module.url(forResource: id, withExtension: "svg")
    }
}

/// 服务商徽标：优先显示厂商官方 Logo；无内置素材的（自定义模型 / 天翼云）回退系统符号。
struct ProviderMark: View {
    let preset: AIProviderPreset
    var size: CGFloat = 28
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if let logo = AIProviderLogo.image(id: preset.id, isDark: colorScheme == .dark) {
                Image(nsImage: logo)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: size, height: size)
            } else {
                Image(systemName: fallbackSymbol)
                    .font(.system(size: size * 0.66, weight: .regular))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }

    private var fallbackSymbol: String {
        switch preset.id {
        case "tianyi": return "cloud.fill"
        default: return "sparkles"
        }
    }
}

// MARK: - 表单组件

private struct ModelFormHeader: View {
    let title: String
    let onBack: (() -> Void)?
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let onBack {
                Button(action: onBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help("返回")
            }
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .frame(height: 54)
    }
}

private struct RequiredLabel: View {
    let text: String
    var required = false

    var body: some View {
        HStack(spacing: 2) {
            if required {
                Text("*")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.red.opacity(0.85))
            }
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TermFlowPalette.textPrimary)
        }
    }
}

private struct FormFieldBackground: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(TermFlowPalette.segmentTrack)
    }
}

private struct FormTextField: View {
    let placeholder: String
    @Binding var text: String
    var monospaced = false

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: monospaced ? .monospaced : .default))
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(FormFieldBackground())
    }
}

private struct FormSecureField: View {
    let placeholder: String
    @Binding var text: String
    @Binding var showText: Bool

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if showText {
                    TextField(placeholder, text: $text)
                } else {
                    SecureField(placeholder, text: $text)
                }
            }
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: .monospaced))
            .padding(.leading, 10)

            Button {
                showText.toggle()
            } label: {
                Image(systemName: showText ? "eye.slash" : "eye")
                    .font(.system(size: 11))
                    .frame(width: 30, height: 34)
                    .termFlowIconHover(tint: TermFlowPalette.textTertiary, cornerRadius: 5)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help(showText ? "隐藏密钥" : "显示密钥")
        }
        .frame(height: 34)
        .background(FormFieldBackground())
    }
}

private struct FormMenuField<Item: Hashable>: View {
    let items: [Item]
    @Binding var selection: Item
    let title: (Item) -> String

    var body: some View {
        Menu {
            ForEach(items, id: \.self) { item in
                Button(title(item)) { selection = item }
            }
        } label: {
            HStack(spacing: 6) {
                Text(title(selection))
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(FormFieldBackground())
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .clickableCursor()
    }
}

private struct TokenValueRow: View {
    let label: String
    @Binding var text: String
    let presets: [(String, Int)]

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 0) {
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 52)
                    .frame(maxHeight: .infinity)
                    .background(TermFlowPalette.panelSubBackground.opacity(0.6))
                Rectangle().fill(TermFlowPalette.divider).frame(width: 1)
                TextField("请输入数值，留空则使用最佳默认值", text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .padding(.horizontal, 8)
            }
            .frame(height: 34)
            .background(FormFieldBackground())
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            HStack(spacing: 8) {
                ForEach(presets, id: \.1) { item in
                    Button(item.0) { text = String(item.1) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .clickableCursor()
                }
            }
            .fixedSize()
        }
    }
}

private struct LabeledNumberRow: View {
    let label: String
    let placeholder: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 0) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: 88)
                .frame(maxHeight: .infinity)
                .background(TermFlowPalette.panelSubBackground.opacity(0.6))
            Rectangle().fill(TermFlowPalette.divider).frame(width: 1)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 8)
        }
        .frame(height: 34)
        .background(FormFieldBackground())
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct AdvancedToggle: View {
    @Binding var expanded: Bool

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
        } label: {
            HStack(spacing: 6) {
                Text("高级配置")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .rotationEffect(.degrees(expanded ? 0 : -90))
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }
}

private struct InfoBox: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.accent)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(TermFlowPalette.accent.opacity(0.07))
        )
    }
}

private struct ModelFormFooter: View {
    var hint = "连通性测试会发起一次真实请求，会消耗少量模型 Token"
    var addTitle = "添加模型"
    var addDisabled = false
    let onReset: () -> Void
    let onAdd: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text(hint)
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(2)
                Spacer(minLength: 8)
                TermFlowSecondaryButton("重置", controlSize: .small, action: onReset)
                TermFlowPrimaryButton(addTitle, controlSize: .small, action: onAdd)
                    .disabled(addDisabled)
                    .opacity(addDisabled ? 0.45 : 1)
            }
            .padding(.horizontal, 20)
            .frame(height: 56)
        }
    }
}
