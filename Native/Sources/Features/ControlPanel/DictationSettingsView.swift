import SwiftUI

struct DictationSettingsView: View {
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        SettingsPage(title: "speech.title", subtitle: "speech.subtitle") {
            SettingsSection(title: "speech.source") {
                TranscriptionModePicker(showsDivider: environment.settings.useLocalTranscription)
                if environment.settings.useLocalTranscription {
                    LocalTranscriptionRows()
                }
            }

            if !environment.settings.useLocalTranscription {
                CloudProviderSelector()
                SettingsSection(title: "speech.configuration") {
                    CloudTranscriptionRows()
                }
            }

            SettingsSection(title: "speech.language") {
                SettingsRow(
                    icon: "character.book.closed",
                    title: "speech.spokenLanguage",
                    showsDivider: environment.settings.useLocalTranscription
                ) {
                    Picker("speech.spokenLanguage", selection: settingBinding(environment, \.preferredLanguage)) {
                        Text("language.auto").tag("auto")
                        Text("language.zhHans").tag("zh-CN")
                        Text("language.zhHant").tag("zh-TW")
                        Text("language.english").tag("en")
                        Text("language.japanese").tag("ja")
                    }
                    .labelsHidden()
                    .frame(width: 160, alignment: .trailing)
                }
                if environment.settings.useLocalTranscription {
                    SettingsRow(icon: "arrow.triangle.branch", title: "speech.fallback", showsDivider: false) {
                        Toggle("speech.fallback", isOn: settingBinding(environment, \.allowCloudFallback))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                } else {
                    SettingsRow(icon: "arrow.triangle.branch", title: "speech.localFallback", detail: "speech.localFallback.detail") {
                        Toggle("speech.localFallback", isOn: settingBinding(environment, \.allowLocalFallback))
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                    if environment.settings.allowLocalFallback {
                        SettingsRow(icon: "cpu", title: "speech.fallbackModel", detail: "speech.fallbackModel.detail", showsDivider: false) {
                            Picker("speech.fallbackModel", selection: settingBinding(environment, \.fallbackWhisperModel)) {
                                ForEach(LocalModelCatalog.models(for: .whisper)) { model in
                                    Text("\(model.displayName) · \(model.sizeLabel)").tag(model.id)
                                }
                            }.labelsHidden().frame(width: 240)
                        }
                    }
                }
            }
        }
    }
}

struct TranscriptionModePicker: View {
    @EnvironmentObject private var environment: AppEnvironment
    var showsDivider = true

    var body: some View {
        SettingsRow(icon: "cloud", title: "speech.location", showsDivider: showsDivider) {
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                Picker("speech.location", selection: settingBinding(environment, \.useLocalTranscription)) {
                    Text("speech.cloud").tag(false)
                    Text("speech.local").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize(horizontal: true, vertical: false)
            }
            .frame(width: 320)
            .onChange(of: environment.settings.useLocalTranscription) { _, usesLocal in
                if usesLocal {
                    environment.refreshLocalModelStatus()
                }
            }
        }
    }
}

struct CloudProviderSelector: View {
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        ProviderSelectionGrid(
            title: "speech.provider",
            providers: CloudTranscriptionSupport.providers,
            selectedID: environment.settings.cloudTranscriptionProvider,
            onSelect: select
        )
    }

    private func select(_ provider: String) {
        environment.saveSettings(CloudTranscriptionSupport.select(provider, in: environment.settings))
    }
}

extension CloudTranscriptionSupport {
    static func select(_ provider: String, in current: AppSettings) -> AppSettings {
        var settings = current
        settings.cloudTranscriptionModelsByProvider[settings.cloudTranscriptionProvider] = settings.cloudTranscriptionModel
        if settings.cloudTranscriptionProvider == "bailian",
           BailianASRModel(rawValue: settings.cloudTranscriptionModel) != nil {
            settings.bailianTranscriptionModel = settings.cloudTranscriptionModel
        }
        settings.cloudTranscriptionProvider = provider
        settings.cloudTranscriptionModel = settings.cloudTranscriptionModelsByProvider[provider] ?? CloudTranscriptionSupport.model(
            afterSelecting: provider,
            current: "",
            rememberedBailianModel: settings.bailianTranscriptionModel
        )
        // Only the custom provider uses this address; switching vendors must
        // not erase the custom endpoint the user will return to.
        return settings
    }
}

struct CloudTranscriptionRows: View {
    @EnvironmentObject private var environment: AppEnvironment
    var onCredentialSaved: ((Bool) -> Void)?

    init(onCredentialSaved: ((Bool) -> Void)? = nil) {
        self.onCredentialSaved = onCredentialSaved
    }

    var body: some View {
        CredentialEditor(
            account: CloudTranscriptionSupport.credential(for: environment.settings.cloudTranscriptionProvider),
            showsDivider: true
        ) {
            onCredentialSaved?($0)
        }
        .id(CloudTranscriptionSupport.credential(for: environment.settings.cloudTranscriptionProvider))
        SettingsRow(
            icon: "cube",
            title: "speech.model",
            showsDivider: modelShowsDivider
        ) {
            if environment.settings.cloudTranscriptionProvider == "bailian" {
                HStack(spacing: 8) {
                    Picker("speech.model", selection: bailianModelBinding) {
                        ForEach(BailianASRModel.allCases, id: \.rawValue) { model in
                            Text(LocalizedStringKey(model.titleKey)).tag(model.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(width: SettingsControlMetrics.configurationFieldWidth - 32)
                    ModelHelpIcon(LocalizedStringKey(selectedBailianModel.helpKey))
                }
                .frame(width: SettingsControlMetrics.configurationFieldWidth, alignment: .trailing)
            } else if environment.settings.cloudTranscriptionProvider == "volcengine" {
                HStack(spacing: 8) {
                    Text("speech.volcengineModel")
                        .foregroundStyle(.secondary)
                    ModelHelpIcon("speech.volcengineOnly")
                }
                .frame(width: SettingsControlMetrics.configurationFieldWidth, alignment: .trailing)
            } else if let provider = ASRModelDiscoveryService.Provider(rawValue: environment.settings.cloudTranscriptionProvider) {
                HStack(spacing: 8) {
                    ASRModelBrowserButton(provider: provider).id(provider)
                    modelField(width: nil)
                }
                .frame(width: SettingsControlMetrics.configurationFieldWidth, alignment: .trailing)
            } else {
                modelField(width: SettingsControlMetrics.configurationFieldWidth)
            }
        }
        if environment.settings.cloudTranscriptionProvider == "custom" {
            SettingsRow(icon: "link", title: "processing.baseURL", showsDivider: false) {
                DeferredSettingTextField(
                    "http://127.0.0.1:8080/v1",
                    value: environment.settings.cloudTranscriptionBaseURL,
                    keyPath: \.cloudTranscriptionBaseURL,
                    width: 280,
                    ownerProvider: environment.settings.cloudTranscriptionProvider
                )
                .id("asr-url-" + environment.settings.cloudTranscriptionProvider)
            }
        } else {
            realtimeRow
        }
    }

    private func modelField(width: CGFloat?) -> some View {
        DeferredSettingTextField(
            "speech.model.placeholder",
            value: environment.settings.cloudTranscriptionModel,
            keyPath: \.cloudTranscriptionModel,
            width: width,
            ownerProvider: environment.settings.cloudTranscriptionProvider
        )
        .id("asr-model-" + environment.settings.cloudTranscriptionProvider)
    }

    private var supportsRealtime: Bool {
        ["deepgram", "soniox", "assemblyai"]
            .contains(environment.settings.cloudTranscriptionProvider)
    }

    private var modelShowsDivider: Bool {
        supportsRealtime || environment.settings.cloudTranscriptionProvider == "custom"
    }

    private var selectedBailianModel: BailianASRModel {
        BailianASRModel(rawValue: environment.settings.cloudTranscriptionModel) ?? .defaultModel
    }

    private var bailianModelBinding: Binding<String> {
        Binding(
            get: { selectedBailianModel.rawValue },
            set: { value in
                guard BailianASRModel(rawValue: value) != nil else { return }
                var settings = environment.settings
                settings.cloudTranscriptionModel = value
                settings.bailianTranscriptionModel = value
                environment.saveSettings(settings)
            }
        )
    }

    @ViewBuilder
    private var realtimeRow: some View {
        switch environment.settings.cloudTranscriptionProvider {
        case "deepgram":
            SettingsRow(icon: "bolt", title: "speech.realtime", showsDivider: false) {
                Toggle("speech.realtime", isOn: settingBinding(environment, \.deepgramStreamingEnabled))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
        case "soniox":
            SettingsRow(icon: "bolt", title: "speech.realtime", showsDivider: false) {
                Toggle("speech.realtime", isOn: settingBinding(environment, \.sonioxRealtimeEnabled))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
        case "assemblyai":
            SettingsRow(icon: "bolt", title: "speech.realtime", showsDivider: false) {
                Toggle("speech.realtime", isOn: settingBinding(environment, \.assemblyAIStreaming))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
        default:
            EmptyView()
        }
    }
}

private struct ASRModelBrowserButton: View {
    let provider: ASRModelDiscoveryService.Provider
    @State private var isPresented = false

    var body: some View {
        Button("speech.models.browse") { isPresented = true }
            .controlSize(.small)
            .fixedSize()
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                ASRModelBrowser(provider: provider) { isPresented = false }
            }
    }
}

private struct ASRModelBrowser: View {
    private enum LoadState {
        case loading, missingKey, failed(String), loaded([ASRModelOption])
    }

    @EnvironmentObject private var environment: AppEnvironment
    let provider: ASRModelDiscoveryService.Provider
    let dismiss: () -> Void
    @State private var state = LoadState.loading
    @State private var query = ""
    @State private var requestID = 0

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                TextField("speech.models.search", text: $query)
                    .textFieldStyle(.roundedBorder)
                Button { refresh() } label: {
                    Label("speech.models.refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .help("speech.models.refresh")
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(12)
        .frame(width: 356, height: 276)
        .task(id: requestID) { await load() }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .loading:
            ProgressView().controlSize(.small)
        case .missingKey:
            Text("speech.models.missingKey").foregroundStyle(.secondary)
        case .failed(let message):
            VStack(spacing: 10) {
                Text(message).foregroundStyle(.secondary)
                Button("common.retry") { refresh() }
            }
            .multilineTextAlignment(.center)
        case .loaded(let models):
            let results = models.filter {
                query.isEmpty || $0.id.localizedCaseInsensitiveContains(query) || $0.displayName.localizedCaseInsensitiveContains(query)
            }
            if results.isEmpty {
                Text("speech.models.empty").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(results) { model in
                            Button { select(model.id) } label: { modelRow(model) }
                                .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func modelRow(_ model: ASRModelOption) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.id).font(.callout).monospaced()
                if model.displayName != model.id {
                    Text(model.displayName).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if model.supportsRealtime { capability("speech.models.realtime") }
            if model.supportsBatch { capability("speech.models.batch") }
            Image(systemName: "checkmark")
                .foregroundStyle(Color.accentColor)
                .opacity(environment.settings.cloudTranscriptionModel == model.id ? 1 : 0)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .accessibilityAddTraits(environment.settings.cloudTranscriptionModel == model.id ? .isSelected : [])
    }

    private func capability(_ label: LocalizedStringKey) -> some View {
        Text(label)
            .font(.caption2)
            .fixedSize()
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(.quaternary, in: Capsule())
    }

    private func refresh() {
        state = .loading
        requestID += 1
    }

    private func load() async {
        let requested = requestID
        let next: LoadState
        do {
            let key = try await environment.credential(CloudTranscriptionSupport.credential(for: provider.rawValue))
            let realtime = provider == .deepgram ? environment.settings.deepgramStreamingEnabled : environment.settings.sonioxRealtimeEnabled
            next = try await .loaded(ASRModelDiscoveryService().models(for: provider, apiKey: key, preferRealtime: realtime))
        } catch ASRModelDiscoveryService.DiscoveryError.missingAPIKey {
            next = .missingKey
        } catch ASRModelDiscoveryService.DiscoveryError.http(let message) {
            next = .failed(message)
        } catch {
            next = .failed(AppLocalization.string("speech.models.loadFailed", language: environment.settings.uiLanguage))
        }
        guard !Task.isCancelled, requestID == requested, environment.settings.cloudTranscriptionProvider == provider.rawValue else { return }
        state = next
    }

    private func select(_ id: String) {
        var settings = environment.settings
        guard settings.cloudTranscriptionProvider == provider.rawValue else { return }
        settings.cloudTranscriptionModel = id
        settings.cloudTranscriptionModelsByProvider[provider.rawValue] = id
        environment.saveSettings(settings)
        dismiss()
    }
}

private struct ModelHelpIcon: View {
    let message: LocalizedStringKey
    @State private var showsHelp = false

    init(_ message: LocalizedStringKey) {
        self.message = message
    }

    var body: some View {
        Button { showsHelp.toggle() } label: {
            Image(systemName: "info.circle")
            .foregroundStyle(.tertiary)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
            .buttonStyle(.plain)
            .popover(isPresented: $showsHelp, arrowEdge: .top) {
                Text(message)
                    .font(.caption)
                    .frame(maxWidth: 260, alignment: .leading)
                    .padding(10)
            }
            .help(message)
            .accessibilityLabel(message)
    }
}

struct LocalTranscriptionRows: View {
    @EnvironmentObject private var environment: AppEnvironment
    var onAvailabilityChange: ((Bool) -> Void)?

    init(onAvailabilityChange: ((Bool) -> Void)? = nil) {
        self.onAvailabilityChange = onAvailabilityChange
    }

    var body: some View {
        SettingsRow(icon: "cpu", title: "speech.localEngine") {
            Picker("speech.localEngine", selection: settingBinding(environment, \.localTranscriptionProvider)) {
                Text("Whisper").tag(LocalTranscriptionProvider.whisper)
                Text("Parakeet").tag(LocalTranscriptionProvider.parakeet)
                Text("Qwen ASR MLX").tag(LocalTranscriptionProvider.qwen)
            }
            .labelsHidden()
            .frame(width: 180, alignment: .trailing)
            .onChange(of: environment.settings.localTranscriptionProvider) { _, provider in
                ensureDefaultModel(for: provider)
                environment.refreshLocalModelStatus()
            }
        }
        SettingsRow(icon: "shippingbox", title: "speech.localModel") {
            Picker("speech.localModel", selection: localModelBinding) {
                ForEach(LocalModelCatalog.models(for: environment.settings.localTranscriptionProvider)) { model in
                    Text("\(model.displayName) · \(model.sizeLabel)").tag(model.id)
                }
            }
            .labelsHidden()
            .frame(width: 260, alignment: .trailing)
            .onChange(of: selectedModelID) { _, _ in environment.refreshLocalModelStatus() }
        }
        SettingsRow(icon: "internaldrive", title: "speech.modelStatus", showsDivider: false) {
            HStack(spacing: 8) {
                installationStatus
                Button {
                    environment.selectedLocalModelInstalled
                        ? environment.removeSelectedLocalModel()
                        : environment.installSelectedLocalModel()
                } label: {
                    Image(systemName: environment.selectedLocalModelInstalled ? "trash" : "arrow.down.circle")
                }
                .help(environment.selectedLocalModelInstalled ? "speech.removeModel" : "speech.installModel")
                .accessibilityLabel(environment.selectedLocalModelInstalled ? "speech.removeModel" : "speech.installModel")
                .disabled(isInstalling || (!environment.selectedLocalModelInstalled
                          && (!environment.selectedLocalModelSupported || !environment.selectedLocalRuntimeAvailable)))
                if isInstalling {
                    Button("common.cancel") { environment.cancelLocalModelOperation() }
                }
            }
        }
        .task(id: "\(environment.settings.localTranscriptionProvider.rawValue):\(selectedModelID)") {
            ensureDefaultModel(for: environment.settings.localTranscriptionProvider)
            environment.refreshLocalModelStatus()
            onAvailabilityChange?(localModelReady)
        }
        .onChange(of: localModelReady) { _, ready in
            onAvailabilityChange?(ready)
        }
    }

    private var localModelReady: Bool {
        Self.isReady(modelInstalled: environment.selectedLocalModelInstalled,
                     runtimeAvailable: environment.selectedLocalRuntimeAvailable,
                     platformSupported: environment.selectedLocalModelSupported)
    }

    nonisolated static func isReady(modelInstalled: Bool, runtimeAvailable: Bool, platformSupported: Bool) -> Bool {
        modelInstalled && runtimeAvailable && platformSupported
    }

    @ViewBuilder
    private var installationStatus: some View {
        switch environment.modelInstallationState {
        case .installing:
            VStack(alignment: .leading, spacing: 4) {
                InlineStatus("speech.installing", kind: .progress)
                if let progress = environment.localModelDownloadProgress {
                    ProgressView(value: progress)
                        .accessibilityLabel("speech.downloadProgress")
                        .frame(width: 150)
                }
            }
        case .failed(_, let message):
            InlineStatus(verbatim: message, kind: .error)
                .frame(maxWidth: 220)
                .help(message)
        default:
            if !environment.selectedLocalModelSupported {
                InlineStatus("speech.unsupportedPlatform", kind: .warning)
            } else if !environment.selectedLocalRuntimeAvailable {
                InlineStatus("speech.runtimeMissing", kind: .warning)
            } else {
                InlineStatus(
                    environment.selectedLocalModelInstalled ? "speech.installed" : "speech.notInstalled",
                    kind: environment.selectedLocalModelInstalled ? .success : .neutral
                )
            }
        }
    }

    private var localModelBinding: Binding<String> {
        let keyPath: WritableKeyPath<AppSettings, String>
        switch environment.settings.localTranscriptionProvider {
        case .whisper: keyPath = \.whisperModel
        case .parakeet: keyPath = \.parakeetModel
        case .qwen: keyPath = \.qwenASRModel
        }
        return settingBinding(environment, keyPath)
    }

    private var selectedModelID: String { localModelBinding.wrappedValue }

    private var isInstalling: Bool {
        if case .installing = environment.modelInstallationState { return true }
        return false
    }

    private func ensureDefaultModel(for provider: LocalTranscriptionProvider) {
        let models = LocalModelCatalog.models(for: provider)
        guard let first = models.first else { return }
        if !models.contains(where: { $0.id == selectedModelID }) {
            localModelBinding.wrappedValue = first.id
        }
    }
}

enum CloudTranscriptionSupport {
    static let providers = [
        ProviderChoice(id: "bailian", title: "provider.bailian", assetName: "provider-alibaba-cloud", fallbackIcon: "cloud", rendersAsTemplate: false),
        ProviderChoice(id: "volcengine", title: "provider.volcengine", assetName: "provider-volcengine", fallbackIcon: "waveform", rendersAsTemplate: false),
        ProviderChoice(id: "openai", title: "provider.openai", assetName: "provider-openai", fallbackIcon: "sparkles"),
        ProviderChoice(id: "deepgram", title: "provider.deepgram", assetName: "provider-deepgram", fallbackIcon: "waveform", rendersAsTemplate: false),
        ProviderChoice(id: "soniox", title: "provider.soniox", assetName: "provider-soniox", assetExtension: "png", fallbackIcon: "waveform", rendersAsTemplate: false),
        ProviderChoice(id: "assemblyai", title: "provider.assemblyai", assetName: "provider-assemblyai", assetExtension: "png", fallbackIcon: "waveform", rendersAsTemplate: false),
        ProviderChoice(id: "groq", title: "provider.groq", assetName: "provider-groq", fallbackIcon: "bolt", rendersAsTemplate: false),
        ProviderChoice(id: "mistral", title: "provider.mistral", assetName: "provider-mistral", assetExtension: "png", fallbackIcon: "wind", rendersAsTemplate: false),
        ProviderChoice(id: "openrouter", title: "provider.openrouter", assetName: "provider-openrouter", fallbackIcon: "arrow.triangle.branch"),
        ProviderChoice(id: "custom", title: "provider.custom", assetName: nil, fallbackIcon: "slider.horizontal.3"),
    ]

    static func displayName(for provider: String, language: UILanguage) -> String {
        guard providers.contains(where: { $0.id == provider }) else { return provider.capitalized }
        return AppLocalization.string("provider.\(provider)", language: language)
    }

    static func credential(for provider: String) -> CredentialAccount {
        switch provider {
        case "bailian": .bailian
        case "volcengine": .volcengine
        case "deepgram": .deepgram
        case "soniox": .soniox
        case "groq": .groq
        case "mistral": .mistral
        case "openrouter": .openRouter
        case "assemblyai": .assemblyAI
        case "custom": .customTranscription
        default: .openAI
        }
    }

    static func defaultModel(for provider: String) -> String? {
        [
            "bailian": BailianRealtimeProvider.defaultModel,
            "volcengine": VolcengineRealtimeProvider.model,
            "openai": "gpt-transcribe",
            "deepgram": "nova-3",
            "soniox": "stt-rt-v5",
            "assemblyai": "universal-3-6-pro",
            "groq": "whisper-large-v3-turbo",
            "mistral": "voxtral-mini-latest",
            "openrouter": "microsoft/mai-transcribe-2",
        ][provider]
    }

    static func model(
        afterSelecting provider: String,
        current: String,
        rememberedBailianModel: String? = nil
    ) -> String {
        if provider == "bailian" {
            return BailianASRModel(rawValue: current)?.rawValue
                ?? rememberedBailianModel.flatMap(BailianASRModel.init(rawValue:))?.rawValue
                ?? BailianRealtimeProvider.defaultModel
        }
        if provider == "volcengine" { return VolcengineRealtimeProvider.model }
        guard let fallback = defaultModel(for: provider) else { return current }
        let knownDefaults = Set(providers.compactMap { defaultModel(for: $0.id) })
            .union(BailianASRModel.allCases.map(\.rawValue))
        let clean = current.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty || knownDefaults.contains(clean) ? fallback : current
    }

}
