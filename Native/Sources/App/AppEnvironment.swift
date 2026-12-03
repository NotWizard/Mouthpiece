import AppKit
import Foundation
import ServiceManagement

@MainActor
final class AppEnvironment: ObservableObject {
    nonisolated static var isTestHost: Bool {
        let values = ProcessInfo.processInfo.environment
        return values["MOUTHPIECE_TEST_HOST"] == "1"
            || values["XCTestConfigurationFilePath"] != nil
            || values["XCTestBundlePath"] != nil
    }

    @Published private(set) var isReady = false
    @Published private(set) var settings = AppSettings()
    @Published private(set) var transcriptions: [TranscriptionRecord] = []
    @Published private(set) var hasMoreHistory = false
    @Published private(set) var permissions = PermissionSnapshot(microphone: false, accessibility: false)
    // Sparkle's update-discovery callbacks land here; the sidebar renders its
    // "update available" row from this mirror. Low frequency by design — see
    // the session/model split comment above before publishing anything hotter.
    @Published private(set) var updateVersion: String?
    @Published private(set) var microphones: [AudioInputDevice] = []
    @Published private(set) var dictionaryWords: [String] = []
    @Published private(set) var vocabularySyncStatus: BailianVocabularyService.SyncStatus?
    @Published private(set) var selectedLocalModelInstalled = false
    @Published private(set) var selectedLocalRuntimeAvailable = false
    @Published private(set) var selectedLocalModelSupported = true
    @Published private(set) var localModelDownloadProgress: Double?
    @Published private(set) var modelInstallationState = ModelInstallationState.idle
    // P2-7: `startupError` is the FATAL channel — only the two genuine
    // init failures write it (a corrupted settings store in init(), the
    // initialize() catch), and the control panel / onboarding keep it on
    // screen until the user dismisses it. Every recoverable runtime
    // failure (history write, credential save, launch-at-login toggle,
    // hotkey re-registration after a permission refresh) now lands on
    // `operationError` instead, so a failed history delete can no longer
    // erase the startup diagnostic — and a startup error can no longer
    // hide an operation failure by occupying the only slot.
    @Published private(set) var startupError: String?
    @Published private(set) var operationError: String?
    @Published private(set) var lastInsertionOutcome: TextInsertionOutcome?
    @Published private(set) var recovery: RecoverySnapshot?
    @Published private(set) var recoveryRoutes: [RecoveryRoute] = []
    @Published private(set) var recoveryError: String?
    @Published private(set) var recoveryBusy = false
    @Published private(set) var learningMetrics = LearningMetricsReport()
    @Published private(set) var learningMetricsBusy = false
    @Published private(set) var learningMetricsError: String?
    private var recoveryRevision: UInt64 = 0
    private var recoveryPublisherID = UUID()
    private var recoveryFailure: Error?
    private var recoveryOperation: Task<Void, Never>?
    private var recoveryOperationID = UUID()
    private var metricsTask: Task<Void, Never>?
    private var metricsRevision = 0
    private var learningReviewPermit = SessionPrivacyPermit(onRevoked: {})
    private var operationFailure: Error?
    // P2-14: `initialize()` used to set `isReady = true` on BOTH its
    // success and its failure tail, so an init that never built the
    // DictationCoordinator still reported a live app: the dictation UI
    // stayed armed and the hotkey path hit `guard let coordinator else
    // { return }` in complete silence, with no explanation and no way to
    // retry. The failure tail now leaves `isReady = false` and records the
    // reason here, which both keeps the P2-13 lifecycle guards
    // short-circuited and gives the control panel something actionable to
    // show. Non-nil implies `isReady == false`; `retryInitialize()` and
    // the success tail are the only clearers.
    @Published private(set) var degradedReason: String?
    // P2-14: Test seam. Counts launched initialization attempts (the one
    // from init(bootstrap:) plus every retryInitialize()), so the
    // regression test can prove a retry genuinely re-attempts instead of
    // only clearing the banner.
    private(set) var initializeAttemptCount = 0
    // P2-13: Test seam. Counts how many times the activation-observer
    // handler body has executed past the `isReady` guard. Regression
    // tests read this to deterministically confirm that a pre-init
    // activation event short-circuits before mutating any state —
    // independent of the host's audio devices or granted permissions.
    private(set) var recoverSystemIntegrationsInvocationCount = 0

    // P2-6: The ~50 Hz dictation state (phase / partial transcript /
    // audio level) lives here, on its own ObservableObject, so only the
    // capsule/HUD side subscribes to the per-frame stream. Deliberately a
    // plain `let` and NOT `@Published`: publishing the reference would
    // forward every inner change to AppEnvironment's own
    // `objectWillChange` and put the whole control panel back on the 50 Hz
    // invalidation path this split exists to remove.
    let session = DictationSessionModel()
    let settingsRepository: SettingsRepository
    let keychain: any CredentialStore
    private let vocabularyService: BailianVocabularyService
    private let vocabularySyncEnabled: Bool
    private var vocabularySyncTask: Task<Void, Never>?
    private var vocabularySyncRevision = 0
    private var vocabularyStatusEventRevision: UInt64 = 0
    let audio = AudioCaptureService()
    let audioCues = AudioCueService()
    let permissionsService = PermissionService()
    let insertion = TextInsertionService()
    let learning = CorrectionLearningController()
    let correctionHotkey = HotkeyService()
    let capsule = CapsuleController()
    let hotkey = HotkeyService()
    let translationHotkey = HotkeyService(swallowMatchedEvents: true)
    let escapeHotkey = HotkeyService(swallowMatchedEvents: true)
    let modelInstaller = LocalModelInstallationService()
    let updates = UpdateController()

    private var history: HistoryRepository?
    private var logger: DebugLogStore?
    private var coordinator: DictationCoordinator?
    private var hotkeyPressedAt: ContinuousClock.Instant?
    private var pendingMainHotkeyTask: Task<Void, Never>?
    private var mainHotkeyActivationPending = false
    private var toggleDictationObserver: NSObjectProtocol?
    private var applicationObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var escapeLocalMonitor: Any?
    private var activeActivation: DictationActivation = .main
    private var isShuttingDown = false
    private var localModelStatusRequest = 0
    private var dictionarySaveRevision = 0
    private var privacyRevision = 0
    private var dictionarySaveTask: Task<Bool, Never>?
    private var dictionaryCacheRevision = 0
    private var initializationTask: Task<Void, Never>?
    // P2-14: guards `startInitialization()` so a second Retry click (or a
    // retry racing the bootstrap attempt) cannot run two initializations
    // against the same coordinator/history slots.
    private var isInitializing = false
    private var localModelOperationTask: Task<Void, Never>?
    private var localModelOperationID: UUID?
    private static let historyPageSize = 200
    private var historyQuery = ""
    private var historyLoadRevision = 0

    init(bootstrap: Bool = true, autoMarkReady: Bool = true, settingsRepository: SettingsRepository? = nil,
         credentialStore: (any CredentialStore)? = nil, vocabularyService: BailianVocabularyService? = nil,
         historyRepository: HistoryRepository? = nil) {
        self.settingsRepository = settingsRepository ?? SettingsRepository()
        keychain = credentialStore ?? KeychainStore()
        self.vocabularyService = vocabularyService ?? .shared
        vocabularySyncEnabled = !Self.isTestHost || (credentialStore != nil && vocabularyService != nil)
        updates.onAvailabilityChange = { [weak self] in
            guard let self else { return }
            self.updateVersion = self.updates.availableVersion
        }
        if Self.isTestHost && !bootstrap {
            history = historyRepository
            settings = self.settingsRepository.load()
            learning.settings = settings
            dictionaryWords = settings.terminologyProfile.preferredTerms
            isReady = autoMarkReady
            return
        }
        if self.settingsRepository.loadFailed {
            reportStartupFailure(AppLocalization.error(SettingsRepositoryError.corruptedStore, language: settings.uiLanguage))
        }
        toggleDictationObserver = NotificationCenter.default.addObserver(
            forName: .mouthpieceToggleDictation,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.toggleDictation() }
        }
        registerLifecycleObservers()
        AppDelegate.shutdownHandler = { [weak self] in
            await self?.shutdown()
        }
        if bootstrap {
            startInitialization()
        } else if autoMarkReady {
            // P2-13: existing `bootstrap: false` callers (production
            // never uses it; tests such as `testEnvironmentStartsReady`
            // depend on it) keep the previous isReady = true semantics.
            // Passing `autoMarkReady: false` lets a regression test hold
            // the environment at isReady = false to simulate a pre-init
            // activation window.
            isReady = true
        }
    }

    func saveSettings(_ next: AppSettings) {
        do {
            var next = next
            next.terminologyProfile.preferredTerms = dictionaryWords
            try next.validateEndpoints()
            let previous = settings
            settings = try settingsRepository.update { $0 = next }
            learning.settings = settings
            privacyRevision += 1
            learningReviewPermit.invalidate()
            learningReviewPermit = SessionPrivacyPermit(onRevoked: {})
            let privacySettings = settings
            let revision = privacyRevision
            Task { [weak self] in
                await self?.coordinator?.updatePrivacyPolicy(privacySettings, revision: revision)
            }
            if let operationFailure { operationError = AppLocalization.error(operationFailure, language: settings.uiLanguage) }
            if let recoveryFailure { recoveryError = AppLocalization.error(recoveryFailure, language: settings.uiLanguage) }
            if recovery?.phase == .available { loadRecoveryRoutes() }
            refreshLearningMetrics()
            if previous.cloudTranscriptionProvider != settings.cloudTranscriptionProvider
                || previous.cloudTranscriptionModel != settings.cloudTranscriptionModel
                || previous.useLocalTranscription != settings.useLocalTranscription {
                synchronizeVocabularyIfNeeded()
            }
            if Self.isTestHost { return }
            updateCorrectionHotkey()
            let changes = RuntimeSettingsChanges(previous: previous, current: settings)
            if changes.debugLogging {
                synchronizeDebugLogging(settings.debugLoggingEnabled)
            }
            if changes.hotkeys {
                cancelPendingMainHotkey()
                updateHotkeyRegistrations()
            }
            if changes.systemIntegrations { applySystemSettings() }
            if changes.localModel { refreshLocalModelStatus() }
            if previous.historyRetentionDays != settings.historyRetentionDays
                || previous.historyMaximumRecords != settings.historyMaximumRecords {
                Task { [weak self] in
                    guard let self, let history = self.history else { return }
                    await history.configureRetention(days: self.settings.historyRetentionDays,
                                                     maximumRecords: self.settings.historyMaximumRecords)
                    do {
                        _ = try await history.prune()
                        try await self.reloadHistory()
                        await self.learning.refresh()
                    } catch { self.report(error) }
                }
            }
        } catch {
            report(error)
        }
    }

    func refreshHistory() {
        // P2-21: `[weak self]` prevents the fire-and-forget Task from
        // strongly retaining the environment past `shutdown()`. If the
        // environment has been released by the time the closure runs,
        // both `self?.reloadHistory()` and the error branch turn into
        // no-ops via optional-chaining.
        Task { [weak self] in
            do {
                try await self?.reloadHistory()
            } catch {
                self?.report(error)
            }
        }
    }

    func searchHistory(_ query: String) {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean != historyQuery else { return }
        historyQuery = clean
        refreshHistory()
    }

    func loadMoreHistory() {
        guard let history, hasMoreHistory else { return }
        historyLoadRevision += 1
        let revision = historyLoadRevision
        let query = historyQuery
        let offset = transcriptions.count
        // P2-21: `[weak self]` keeps the closure from strongly retaining
        // the environment across the DB fetch — a stalled SQLite call
        // used to pin the AppEnvironment alive past `shutdown()`. The
        // post-await `guard let self` re-strengthens only to write the
        // page in; the error branch stays weak so it silently drops on
        // a released environment.
        Task { [weak self] in
            do {
                let page = try await Self.fetchHistoryPage(history: history, query: query, offset: offset)
                guard let self, revision == self.historyLoadRevision else { return }
                self.transcriptions += page
                self.hasMoreHistory = page.count == Self.historyPageSize
            } catch {
                self?.report(error)
            }
        }
    }

    func clearHistory() {
        // P2-21: `[weak self]` keeps the closure from retaining the
        // environment past `shutdown()`; the actor-isolated
        // `history.clear()` still commits on its own actor even if the
        // environment is released mid-write, and the reload/error
        // branches then no-op through `self?`.
        Task { [weak self] in
            do {
                guard let history = self?.history else { return }
                try await history.clear()
                try await self?.reloadHistory()
                await self?.learning.refresh()
            } catch {
                self?.report(error)
            }
        }
    }

    func deleteTranscription(_ id: Int64) {
        // P2-21: same weak-self rationale as `clearHistory()`.
        Task { [weak self] in
            do {
                guard let history = self?.history else { return }
                try await history.delete(id: id)
                try await self?.reloadHistory()
                await self?.learning.refresh()
            } catch {
                self?.report(error)
            }
        }
    }

    func restoreTranscription(_ record: TranscriptionRecord) {
        // P2-21: same weak-self rationale as `clearHistory()`.
        Task { [weak self] in
            do {
                guard let history = self?.history else { return }
                try await history.restore(record)
                try await self?.reloadHistory()
            } catch {
                self?.report(error)
            }
        }
    }

    func addDictionaryWord(_ word: String) async -> Bool {
        await mutateDictionary { try await $0.addDictionaryWord(word) }
    }

    func renameDictionaryWord(_ old: String, to new: String) async -> Bool {
        await mutateDictionary { try await $0.renameDictionaryWord(old, to: new) }
    }

    func removeDictionaryWord(_ word: String) async -> Bool {
        await mutateDictionary { try await $0.removeDictionaryWord(word) }
    }

    private func mutateDictionary(_ update: @escaping @Sendable (HistoryRepository) async throws -> Void) async -> Bool {
        guard !isShuttingDown else { return false }
        dictionarySaveRevision += 1
        let revision = dictionarySaveRevision
        let previousSave = dictionarySaveTask
        let task = Task { [weak self] in
            _ = await previousSave?.value
            guard let self else { return false }
            defer {
                if revision == self.dictionarySaveRevision {
                    self.dictionarySaveTask = nil
                }
            }
            guard let history = self.history else {
                self.report(HistoryRepositoryError.closed)
                return false
            }
            do {
                try await update(history)
                await self.refreshDictionaryCache()
                return true
            } catch {
                self.report(error)
                return false
            }
        }
        dictionarySaveTask = task
        return await task.value
    }

    private func applyDictionaryCache(_ words: [String]) {
        dictionaryWords = words
        settings.terminologyProfile.preferredTerms = words
        learning.settings = settings
        // SQLite is authoritative. A cache-write failure must not undo an approved term.
        do { try settingsRepository.save(settings) } catch { report(error) }
        synchronizeVocabularyIfNeeded()
        refreshLearningMetrics()
    }

    private func synchronizeVocabularyIfNeeded() {
        guard vocabularySyncEnabled, !isShuttingDown else { return }
        vocabularySyncRevision += 1
        let revision = vocabularySyncRevision
        vocabularySyncTask?.cancel()
        let terms = dictionaryWords
        // Local fallback uses Bailian's batch route with inline terms, never
        // the FunASR remote resource used by the realtime cloud route.
        let applicable = !settings.useLocalTranscription
            && settings.cloudTranscriptionProvider == "bailian"
            && settings.cloudTranscriptionModel == BailianASRModel.funASR.rawValue
            && !terms.isEmpty
        vocabularySyncStatus = applicable ? .init(phase: .idle, revision: 0, eventRevision: 0, termCount: terms.count) : nil
        let keychain = keychain
        let service = vocabularyService
        vocabularySyncTask = Task { [weak self] in
            guard let self, !Task.isCancelled, revision == self.vocabularySyncRevision else { return }
            if !applicable {
                await service.cancelSynchronization()
                return
            }
            let key = try? await keychain.read(.bailian)
            guard !Task.isCancelled, !self.isShuttingDown, revision == self.vocabularySyncRevision else { return }
            guard let key, !key.isEmpty else {
                await service.cancelSynchronization()
                return
            }
            await service.scheduleSynchronization(apiKey: key, terms: terms)
            guard !Task.isCancelled, !self.isShuttingDown, revision == self.vocabularySyncRevision else { return }
            await service.setStatusObserver { [weak self] status in
                guard let self, !self.isShuttingDown, revision == self.vocabularySyncRevision,
                      status.eventRevision >= self.vocabularyStatusEventRevision else { return }
                self.vocabularyStatusEventRevision = status.eventRevision
                self.vocabularySyncStatus = status
            }
        }
    }

    func retryVocabularySynchronization() {
        synchronizeVocabularyIfNeeded()
    }

    #if DEBUG
    func vocabularySynchronizationForTesting() -> Task<Void, Never>? {
        vocabularySyncTask
    }
    #endif

    private func refreshDictionaryCache() async {
        guard let history else { return }
        dictionaryCacheRevision += 1
        let revision = dictionaryCacheRevision
        do {
            let words = try await history.dictionary()
            guard revision == dictionaryCacheRevision else { return }
            applyDictionaryCache(words)
        } catch { report(error) }
    }

    func backupHistory(to destination: URL) async throws {
        guard let history else { throw HistoryRepositoryError.sqlite(message: "History is not ready.") }
        try await history.exportBackup(to: destination)
    }

    func credential(_ account: CredentialAccount) async throws -> String {
        if ProcessInfo.processInfo.environment["MOUTHPIECE_UI_FIXTURE"] == "1" { return "" }
        return try await keychain.read(account) ?? ""
    }

    func saveCredential(_ value: String, account: CredentialAccount) async throws {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty {
            try await keychain.delete(account)
        } else {
            try await keychain.write(clean, for: account)
        }
        if account == .bailian { synchronizeVocabularyIfNeeded() }
        let reasoningAccount: CredentialAccount = switch settings.reasoningProvider {
        case "bailian": .bailian
        case "deepseek": .deepSeek
        case "groq": .groq
        case "custom": .customReasoning
        case "anthropic": .anthropic
        case "gemini": .gemini
        default: .openAI
        }
        if account == reasoningAccount { learning.analysisConfigurationChanged() }
    }

    func requestMicrophonePermission() {
        // P2-21: The TCC prompt suspends for as long as the user takes
        // to answer, so `[weak self]` is required to prevent that wait
        // from pinning the environment alive past `shutdown()`. The
        // service itself is captured directly so the request still
        // completes; `self?.refreshPermissions()` no-ops on a released
        // environment.
        Task { [weak self, permissionsService] in
            _ = await permissionsService.requestMicrophone()
            self?.refreshPermissions()
        }
    }

    func requestAccessibilityPermission() {
        permissionsService.requestAccessibility(language: settings.uiLanguage) { [weak self] in
            self?.refreshPermissions()
        }
    }

    func openMicrophoneSettings() { permissionsService.openMicrophoneSettings() }
    func openAccessibilitySettings() { permissionsService.openAccessibilitySettings() }

    func refreshPermissions() {
        permissions = permissionsService.current()
        updateHotkeyRegistrations()
    }

    func shutdown() async {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        vocabularySyncRevision += 1
        vocabularySyncTask?.cancel()
        vocabularySyncStatus = nil
        learningReviewPermit.invalidate()
        recoveryOperation?.cancel()
        metricsTask?.cancel()
        let cleanup = Task { await self.finishShutdown() }
        await Self.awaitStopWithTimeout(cleanup, timeout: .seconds(8))
        insertion.flushPendingRestore()
    }

    private func finishShutdown() async {
        if vocabularySyncEnabled {
            await vocabularyService.setStatusObserver(nil)
            await vocabularyService.cancelSynchronization()
        }
        // P3-5: SettingsRepository.save() debounces the UserDefaults write, so
        // the very last user mutation (a slider dragged moments before quit,
        // a checkbox toggle right before Cmd+Q) can still sit in memory when
        // shutdown fires. Flushing first — before any awaits — persists the
        // pending blob synchronously so it survives termination.
        settingsRepository.flush()
        correctionHotkey.stop()
        await learning.shutdown()
        // P2-14: a quick Cmd+Q used to reach `coordinator.shutdown()` below,
        // which cancels the frame task, resets the state machine and drops
        // the retained PCM — the sentence the user was still speaking
        // vanished with no history row and no insertion. Give a live
        // session the real stop() path (finalize -> insert -> history
        // write) first, but strictly time-boxed: quitting must not hang on
        // a half-dead provider socket. The clipboard restore is flushed
        // AFTER that, because stop()'s insertion is what registers it.
        if let coordinator, session.phase.isActive {
            let stopTask = Task { await coordinator.stop() }
            await Self.awaitStopWithTimeout(stopTask)
        }
        insertion.flushPendingRestore()
        initializationTask?.cancel()
        hotkey.stop()
        translationHotkey.stop()
        escapeHotkey.stop()
        stopEscapeLocalMonitor()
        removeLifecycleObservers()
        cancelPendingMainHotkey()
        hotkeyPressedAt = nil
        localModelOperationTask?.cancel()
        await initializationTask?.value
        initializationTask = nil
        await localModelOperationTask?.value
        localModelOperationTask = nil
        _ = await dictionarySaveTask?.value
        settingsRepository.flush()
        await coordinator?.shutdown()
        await logger?.write(.info, "Application shutdown completed")
    }

    func completeOnboarding() {
        var next = settings
        next.onboardingCompleted = true
        saveSettings(next)
        updateHotkeyRegistrations()
    }

    // P2-7: the sole writer of the fatal channel — called by init()'s
    // corrupted-store branch and initialize()'s catch. Internal (not
    // private) so `testOperationErrorDoesNotOverwriteStartupError` can
    // seed the exact state those two paths produce without corrupting the
    // real UserDefaults settings store.
    func reportStartupFailure(_ message: String) { startupError = message }

    // P2-14: initialize()'s failure tail. Still writes the fatal channel so
    // the existing alert/banner fires unchanged, and additionally holds the
    // app in the degraded state: `isReady = false` keeps every P2-13
    // lifecycle guard (toggleDictation / recoverSystemIntegrations /
    // prepareForSleep) short-circuited instead of driving a nil
    // coordinator, and `degradedReason` gives the control panel the text
    // plus the Retry affordance. Internal (not private) so the regression
    // test can seed exactly this state without having to break the host's
    // Application Support directory or SQLite — the same rationale as
    // P2-7's reportStartupFailure, and the same real production writer.
    func reportInitializationFailure(_ error: Error) {
        let reason = AppLocalization.error(error, language: settings.uiLanguage)
        reportStartupFailure(reason)
        isReady = false
        degradedReason = reason
    }

    // P2-14: the degraded state's only exit. Clears the banner state first
    // (a second failure re-arms it) and then re-runs the very same
    // initialization path used at startup; `startInitialization()`'s
    // `isInitializing` guard makes a double-click a no-op.
    func retryInitialize() {
        guard !isInitializing, !isShuttingDown else { return }
        degradedReason = nil
        dismissStartupError()
        startInitialization()
    }

    // P2-7: transient channel. Recoverable runtime failures land here and
    // are shown as an auto-dismissing toast, so they neither overwrite nor
    // get blocked by a fatal `startupError`.
    func report(_ error: Error) {
        operationFailure = error
        operationError = AppLocalization.error(error, language: settings.uiLanguage)
    }

    func dismissStartupError() { startupError = nil }
    func dismissOperationError() { operationFailure = nil; operationError = nil }

    func updateInsertionNotice(from snapshot: DictationSnapshot) {
        switch snapshot.phase {
        case .completed: lastInsertionOutcome = snapshot.insertionOutcome
        case .preparing, .failed, .cancelled: lastInsertionOutcome = nil
        default: break // Retain the result after the transient capsule returns to idle.
        }
    }

    func dismissInsertionNotice() { lastInsertionOutcome = nil }
    func checkForUpdates() { updates.checkForUpdates() }

    func suspendHotkeysForCapture() {
        cancelPendingMainHotkey()
        hotkey.stop()
        translationHotkey.stop()
        escapeHotkey.stop()
        stopEscapeLocalMonitor()
    }

    func resumeHotkeysAfterCapture() {
        updateHotkeyRegistrations()
    }

    func refreshLocalModelStatus() {
        let provider = settings.localTranscriptionProvider
        let model = selectedLocalModelID
        localModelStatusRequest += 1
        let request = localModelStatusRequest
        selectedLocalModelInstalled = false
        selectedLocalRuntimeAvailable = false
        selectedLocalModelSupported = LocalModelCatalog.isSupported(provider: provider)
        if localModelOperationTask == nil,
           modelInstallationState.modelID != nil,
           modelInstallationState.modelID != model {
            modelInstallationState = .idle
        }
        // P2-21: `[weak self]` prevents the fire-and-forget lookup from
        // keeping the environment alive past `shutdown()`. The installer
        // is captured directly so the async probe still runs; the
        // post-await request-vs-current guard requires `self` and the
        // mutation is skipped cleanly if the environment was released
        // while the check was in flight.
        Task { [weak self, modelInstaller] in
            let installed = await modelInstaller.isInstalled(provider: provider, model: model)
            let runtimeAvailable = await modelInstaller.runtimeAvailable(provider: provider)
            guard let self,
                  request == self.localModelStatusRequest,
                  provider == self.settings.localTranscriptionProvider,
                  model == self.selectedLocalModelID else { return }
            self.selectedLocalModelInstalled = installed
            self.selectedLocalRuntimeAvailable = runtimeAvailable
        }
    }

    func installSelectedLocalModel() {
        guard localModelOperationTask == nil else { return }
        let provider = settings.localTranscriptionProvider
        let model = selectedLocalModelID
        let operationID = UUID()
        localModelOperationID = operationID
        localModelOperationTask = Task { [weak self] in
            guard let self else { return }
            defer { finishLocalModelOperation() }
            do {
                try await modelInstaller.install(provider: provider, model: model, onState: { [weak self] state in
                    Task { @MainActor in
                        guard let self,
                              self.localModelOperationID == operationID,
                              provider == self.settings.localTranscriptionProvider,
                              model == self.selectedLocalModelID else { return }
                        if case .failed = state { return }
                        self.modelInstallationState = state
                    }
                }, onProgress: { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.localModelOperationID == operationID,
                              provider == self.settings.localTranscriptionProvider,
                              model == self.selectedLocalModelID else { return }
                        self.localModelDownloadProgress = progress
                    }
                })
                guard provider == settings.localTranscriptionProvider, model == selectedLocalModelID else { return }
                modelInstallationState = .installed(model: model)
            } catch {
                guard provider == settings.localTranscriptionProvider,
                      model == selectedLocalModelID else { return }
                if Task.isCancelled { modelInstallationState = .idle; return }
                modelInstallationState = .failed(model: model, message: AppLocalization.error(error, language: settings.uiLanguage))
            }
        }
    }

    func removeSelectedLocalModel() {
        guard localModelOperationTask == nil else { return }
        let provider = settings.localTranscriptionProvider
        let model = selectedLocalModelID
        localModelOperationID = UUID()
        localModelOperationTask = Task { [weak self] in
            guard let self else { return }
            defer { finishLocalModelOperation() }
            do {
                try await modelInstaller.remove(provider: provider, model: model)
                guard provider == settings.localTranscriptionProvider,
                      model == selectedLocalModelID else { return }
                modelInstallationState = .idle
            } catch {
                guard provider == settings.localTranscriptionProvider,
                      model == selectedLocalModelID else { return }
                if Task.isCancelled { modelInstallationState = .idle; return }
                modelInstallationState = .failed(model: model, message: AppLocalization.error(error, language: settings.uiLanguage))
            }
        }
    }

    private func finishLocalModelOperation() {
        localModelOperationID = nil
        localModelOperationTask = nil
        localModelDownloadProgress = nil
        guard !isShuttingDown else { return }
        if modelInstallationState.modelID != nil,
           modelInstallationState.modelID != selectedLocalModelID {
            modelInstallationState = .idle
        }
        refreshLocalModelStatus()
    }

    func startDictation(translation: Bool = false) {
        guard let coordinator else { return }
        activeActivation = translation ? .translation : .main
        if settings.audioCuesEnabled { audioCues.playStart(preset: settings.soundPreset) }
        var sessionSettings = settings
        sessionSettings.translationEnabled = translation
        let revision = privacyRevision
        Task { await coordinator.start(settings: sessionSettings, privacyRevision: revision) }
    }

    func stopDictation() {
        guard let coordinator else { return }
        if settings.audioCuesEnabled { audioCues.playStop(preset: settings.soundPreset) }
        // P2-21: `[weak self]` prevents a stalled `coordinator.stop()`
        // from keeping the environment alive past `shutdown()`. The
        // local `coordinator` is captured strongly so its own actor
        // still drives the stop; the history refresh no-ops via
        // `self?` if the environment has been released.
        Task { [weak self] in
            await coordinator.stop()
            self?.refreshHistory()
        }
    }

    func cancelDictation() {
        guard let coordinator else { return }
        if settings.audioCuesEnabled { audioCues.playStop(preset: settings.soundPreset) }
        Task { await coordinator.cancel() }
    }

    func previewReasoning(
        text: String, prompt: String,
        process: (@Sendable (String, AppSettings) async throws -> String)? = nil
    ) async throws -> String {
        var preview = settings
        preview.customPrompt = prompt
        preview.useReasoningModel = true
        preview.translationEnabled = false
        try preview.validateEndpoints()
        let service = ReasoningService(keychain: keychain)
        let configuration = preview
        let operation = Task {
            if let process { return try await process(text, configuration) }
            return try await service.process(text, settings: configuration, target: nil)
        }
        return try await DictationCoordinator.reasoningWithTimeout(operation, timeout: .seconds(30))
    }

    func cancelLocalModelOperation() {
        localModelOperationTask?.cancel()
    }

    // P2-14: the single place an initialization attempt is launched —
    // init(bootstrap:) at startup and retryInitialize() from the degraded
    // control panel — so both share one re-entrancy guard and one counter.
    private func startInitialization() {
        guard !isInitializing, !isShuttingDown else { return }
        isInitializing = true
        initializeAttemptCount += 1
        initializationTask = Task { [weak self] in
            await self?.initialize()
        }
    }

    private func initialize() async {
        defer { isInitializing = false }
        do {
            try ensureInitializationCanContinue()
            try AppPaths.prepareApplicationSupport()
            settings = settingsRepository.load()
            learning.settings = settings
            let history = try HistoryRepository()
            self.history = history
            await history.configureRetention(days: settings.historyRetentionDays, maximumRecords: settings.historyMaximumRecords)
            let learningReasoning = ReasoningService(keychain: keychain)
            do {
                try await learning.configure(history: history) { samples, excluded, settings, permit in
                    try await learningReasoning.extractCorrectionTerms(samples: samples, excludedTerms: excluded, settings: settings,
                                                                       isAuthorized: { permit.authorizeSubmission() })
                }
            } catch { report(error) }
            let logger = DebugLogStore(enabled: settings.debugLoggingEnabled)
            self.logger = logger
            try? await logger.prune()
            try ensureInitializationCanContinue()
            // F1: 启动打开库后执行一次历史保留清理；失败仅记日志，不阻断初始化。
            do {
                let pruned = try await history.prune()
                if pruned > 0 { await logger.write(.info, "History prune removed \(pruned) records") }
            } catch {
                await logger.write(.warning, "History prune failed: \(error.localizedDescription)")
            }
            try ensureInitializationCanContinue()
            try await reloadHistory()
            try ensureInitializationCanContinue()
            let storedDictionary = try await history.migrateDictionaryIfNeeded(preferredTerms: settings.terminologyProfile.preferredTerms)
            try ensureInitializationCanContinue()
            applyDictionaryCache(storedDictionary)
            learning.onDictionaryChanged = { [weak self] _ in
                Task { await self?.refreshDictionaryCache() }
            }
            microphones = audio.availableInputDevices()
            permissions = permissionsService.current()

            let publisherID = UUID()
            recoveryPublisherID = publisherID
            recoveryRevision = 0
            let coordinator = DictationCoordinator(
                audio: audio,
                history: history,
                keychain: keychain,
                logger: logger,
                insertion: insertion,
                capsule: capsule,
                onFailure: { [weak self] error in self?.report(error) },
                onRecovery: { [weak self] snapshot, revision in
                    guard let self, self.recoveryPublisherID == publisherID else { return }
                    self.applyRecoverySnapshot(snapshot, revision: revision)
                },
                onTranscriptionSaved: { [weak self] record, target, before in
                    guard let self, !self.isShuttingDown else { return }
                    self.learning.receive(record, target: target, before: before)
                }
            ) { [weak self] snapshot in
                // P2-6: the ~50 Hz write site. Writing the snapshot into
                // `session` (its own ObservableObject) keeps the per-frame
                // level/partial stream off AppEnvironment's publisher; the
                // coarse follow-up below stays here because it only fires on
                // real phase/session transitions.
                let phaseChanged = self?.session.phase != snapshot.phase
                self?.session.apply(snapshot)
                if phaseChanged { self?.updateInsertionNotice(from: snapshot) }
                if phaseChanged, snapshot.phase == .completed || snapshot.phase == .failed {
                    self?.refreshHistory()
                }
                self?.learning.isDictating = snapshot.phase.isActive
                self?.escapeHotkey.setSwallowArmed(snapshot.phase.isActive)
            }
            self.coordinator = coordinator
            hotkey.onPress = { [weak self] in self?.handleHotkeyPress() }
            correctionHotkey.onPress = { [weak self] in self?.learning.captureSelectedCorrection() }
            hotkey.onRelease = { [weak self] in self?.handleHotkeyRelease() }
            escapeHotkey.onPress = { [weak self] in self?.handleEscape(53) }
            escapeHotkey.setSwallowArmed(false)
            translationHotkey.onPress = { [weak self] in self?.handleTranslationHotkeyPress() }
            // 翻译热键只应在主听写键按住期间吞键，闲置时放行全局组合键。
            translationHotkey.setSwallowArmed(false)
            updateHotkeyRegistrations()
            applySystemSettings()
            refreshLocalModelStatus()
            degradedReason = nil
            isReady = true
        } catch {
            guard !isShuttingDown, !Task.isCancelled else { return }
            // P2-14: pre-fix this tail also ran `isReady = true`, so a
            // half-initialised app (no coordinator, no hotkey callbacks)
            // presented itself as fully live.
            reportInitializationFailure(error)
        }
    }

    private func ensureInitializationCanContinue() throws {
        try Task.checkCancellation()
        if isShuttingDown { throw CancellationError() }
    }

    private func reloadHistory() async throws {
        guard let history else { return }
        historyLoadRevision += 1
        let revision = historyLoadRevision
        let query = historyQuery
        let page = try await Self.fetchHistoryPage(history: history, query: query, offset: 0)
        guard revision == historyLoadRevision else { return }
        transcriptions = page
        hasMoreHistory = page.count == Self.historyPageSize
        refreshLearningMetrics()
    }

    private static func fetchHistoryPage(
        history: HistoryRepository,
        query: String,
        offset: Int
    ) async throws -> [TranscriptionRecord] {
        query.isEmpty
            ? try await history.recent(limit: historyPageSize, offset: offset)
            : try await history.search(query: query, limit: historyPageSize, offset: offset)
    }

    private var selectedLocalModelID: String {
        switch settings.localTranscriptionProvider {
        case .whisper: settings.whisperModel
        case .parakeet: settings.parakeetModel.isEmpty ? "parakeet-tdt-0.6b-v3" : settings.parakeetModel
        case .qwen: settings.qwenASRModel
        }
    }

    private func applySystemSettings() {
        applyActivationPolicy(settings.showInDock ? .regular : .accessory)
        capsule.setLanguage(settings.uiLanguage)
        NotificationCenter.default.post(
            name: .mouthpieceRuntimeSettingsChanged,
            object: nil,
            userInfo: [
                "language": settings.uiLanguage.rawValue,
                "showInMenuBar": settings.showInMenuBar,
                "showInDock": settings.showInDock,
            ]
        )
        do {
            switch LaunchAtLoginAction.resolve(
                enabled: settings.launchAtLogin,
                status: SMAppService.mainApp.status
            ) {
            case .register:
                try SMAppService.mainApp.register()
            case .unregister:
                try SMAppService.mainApp.unregister()
            case .none:
                break
            }
        } catch {
            report(error)
        }
    }

    private func applyActivationPolicy(_ policy: NSApplication.ActivationPolicy) {
        guard NSApp.activationPolicy() != policy else { return }
        // Switching to .accessory deactivates the app, dropping the control
        // panel behind the previously frontmost app; restore activation when
        // the app was active before the switch.
        let wasActive = NSApp.isActive
        NSApp.setActivationPolicy(policy)
        guard wasActive else { return }
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.keyWindow ?? NSApp.mainWindow
            ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) {
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func synchronizeDebugLogging(_ enabled: Bool) {
        Task { [weak self] in
            guard let self, self.settings.debugLoggingEnabled == enabled else { return }
            await self.logger?.setEnabled(enabled)
        }
    }

    private func toggleDictation() {
        // P2-13: The mouthpieceToggleDictation observer is registered
        // in init() before the async initialize() finishes wiring the
        // coordinator and hotkey callbacks. A menu-bar toggle-dictation
        // click that arrives during that window must not race the
        // half-initialised state — short-circuit until isReady is set
        // at the tail of initialize().
        guard isReady else { return }
        session.phase.isActive ? stopDictation() : startDictation(translation: false)
    }

    private func handleHotkeyPress() {
        hotkeyPressedAt = .now
        // 主键按下期间才允许翻译后缀组合被吞掉，见 updateTranslationHotkey。
        translationHotkey.setSwallowArmed(true)
        guard effectiveTranslationHotkey != nil, settings.translationEnabled else {
            performMainHotkeyPress()
            return
        }

        cancelPendingMainHotkey(resetPressTime: false)
        mainHotkeyActivationPending = true
        pendingMainHotkeyTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(140))
            } catch {
                return
            }
            // A suffix press can cancel this task after the sleep already
            // resumed; without this check the main press still fires and
            // races the translation restart for the session slot.
            guard let self, !Task.isCancelled else { return }
            self.mainHotkeyActivationPending = false
            self.pendingMainHotkeyTask = nil
            self.performMainHotkeyPress()
        }
    }

    private func performMainHotkeyPress() {
        switch settings.hotkeyBehavior {
        case .toggle:
            session.phase.isActive ? stopDictation() : startDictation(translation: false)
        case .pushToTalk:
            if !session.phase.isActive { startDictation(translation: false) }
        case .automatic:
            session.phase.isActive ? stopDictation() : startDictation(translation: false)
        }
    }

    private func handleHotkeyRelease() {
        // 主键松开后恢复放行翻译组合键，避免闲置时吞掉全局 Cmd+, 等按键。
        translationHotkey.setSwallowArmed(false)
        let shouldCompletePendingPress = mainHotkeyActivationPending
        cancelPendingMainHotkey(resetPressTime: false)
        if shouldCompletePendingPress {
            performMainHotkeyPress()
        }
        performMainHotkeyRelease()
    }

    private func performMainHotkeyRelease() {
        defer { hotkeyPressedAt = nil }
        guard activeActivation == .main else { return }
        switch settings.hotkeyBehavior {
        case .pushToTalk:
            stopDictation()
        case .automatic:
            guard let hotkeyPressedAt else { return }
            if hotkeyPressedAt.duration(to: .now) >= .milliseconds(450) {
                stopDictation()
            }
        case .toggle:
            break
        }
    }

    private func handleTranslationHotkeyPress() {
        guard settings.translationEnabled, effectiveTranslationHotkey != nil,
              let coordinator else { return }
        guard hotkeyPressedAt != nil else {
            Task { [logger] in
                await logger?.write(.debug, "Translation hotkey ignored: main key not held")
            }
            return
        }
        cancelPendingMainHotkey(resetPressTime: false)
        if session.phase.isActive, activeActivation == .translation {
            stopDictation()
            return
        }
        activeActivation = .translation
        if settings.audioCuesEnabled { audioCues.playStart(preset: settings.soundPreset) }
        var sessionSettings = settings
        sessionSettings.translationEnabled = true
        let revision = privacyRevision
        Task { [weak self] in
            // The coordinator decides cancel-vs-start against its real state;
            // the @Published snapshot read here lags the actor, and racing the
            // main hotkey used to skip the cancel and leave the activation
            // owner pointing at a session that never switched.
            let started = await coordinator.restartForTranslation(settings: sessionSettings, privacyRevision: revision)
            guard let self, !started else { return }
            // The translation session did not take effect (start failed);
            // hand the activation back so push-to-talk release still stops
            // whatever is running.
            self.activeActivation = .main
        }
    }

    private func updateHotkeyRegistrations() {
        updateCorrectionHotkey()
        updateEscapeHotkey()
        guard settings.onboardingCompleted, permissions.accessibility else {
            hotkey.stop()
            translationHotkey.stop()
            return
        }

        do {
            try hotkey.update(key: settings.dictationKey)
        } catch {
            hotkey.stop()
            translationHotkey.stop()
            report(error)
            return
        }
        updateTranslationHotkey()
    }

    private func updateCorrectionHotkey() {
        guard !isShuttingDown, settings.onboardingCompleted, permissions.accessibility,
              settings.correctionLearningEnabled else {
            correctionHotkey.stop()
            return
        }
        do { try correctionHotkey.update(key: "Command+Option+Shift+L") }
        catch { report(error) }
    }

    private func updateTranslationHotkey() {
        guard permissions.accessibility,
              settings.translationEnabled,
              let key = effectiveTranslationHotkey else {
            translationHotkey.stop()
            return
        }
        do {
            try translationHotkey.update(key: key)
            // 新建的 tap 默认吞键；仅当主听写键正按住时才保持吞键。
            translationHotkey.setSwallowArmed(hotkeyPressedAt != nil)
        } catch {
            translationHotkey.stop()
            report(error)
        }
    }

    nonisolated static func shouldCancelForEscape(keyCode: UInt16, enabled: Bool, isActive: Bool) -> Bool {
        keyCode == 53 && enabled && isActive
    }

    private func updateEscapeHotkey() {
        stopEscapeLocalMonitor()
        guard settings.escapeCancelsRecording else {
            escapeHotkey.stop()
            return
        }
        guard permissions.accessibility else {
            escapeHotkey.stop()
            installEscapeLocalMonitor()
            return
        }
        do {
            try escapeHotkey.update(key: "Escape")
        } catch {
            escapeHotkey.stop()
            report(error)
            installEscapeLocalMonitor()
        }
    }

    private func installEscapeLocalMonitor() {
        escapeLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            let keyCode = event.keyCode
            Task { @MainActor in self?.handleEscape(keyCode) }
            return event
        })
    }

    private func stopEscapeLocalMonitor() {
        guard let escapeLocalMonitor else { return }
        NSEvent.removeMonitor(escapeLocalMonitor)
        self.escapeLocalMonitor = nil
    }

    private func handleEscape(_ keyCode: UInt16) {
        guard Self.shouldCancelForEscape(
            keyCode: keyCode,
            enabled: settings.escapeCancelsRecording,
            isActive: session.phase.isActive
        ) else { return }
        cancelPendingMainHotkey()
        // P2-21: match the translation-hotkey log site's `[logger]`
        // capture so the fire-and-forget debug write does not retain
        // the environment past `shutdown()`.
        Task { [logger] in await logger?.write(.debug, "Escape cancellation requested") }
        cancelDictation()
    }

    private var effectiveTranslationHotkey: String? {
        TranslationHotkey.combination(
            dictationKey: settings.dictationKey,
            suffix: settings.translationHotkeySuffix
        )
    }

    private func cancelPendingMainHotkey(resetPressTime: Bool = true) {
        pendingMainHotkeyTask?.cancel()
        pendingMainHotkeyTask = nil
        mainHotkeyActivationPending = false
        if resetPressTime { hotkeyPressedAt = nil }
    }

    private func registerLifecycleObservers() {
        applicationObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.recoverSystemIntegrations() }
        })

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.prepareForSleep() }
        })
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                self?.recoverSystemIntegrations()
            }
        })
    }

    private func removeLifecycleObservers() {
        if let toggleDictationObserver {
            NotificationCenter.default.removeObserver(toggleDictationObserver)
            self.toggleDictationObserver = nil
        }
        applicationObservers.forEach(NotificationCenter.default.removeObserver)
        applicationObservers.removeAll()
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach(workspaceCenter.removeObserver)
        workspaceObservers.removeAll()
    }

    private func prepareForSleep() async {
        // P2-13: The willSleep observer is registered in init() before
        // the async initialize() finishes. A sleep notification during
        // that window must not tear down hotkey taps that were never
        // started or await a nil coordinator — short-circuit until
        // initialize() sets isReady.
        guard isReady else { return }
        cancelPendingMainHotkey()
        hotkey.stop()
        translationHotkey.stop()
        escapeHotkey.stop()
        stopEscapeLocalMonitor()
        hotkeyPressedAt = nil
        await coordinator?.shutdown()
    }

    // P2-13: `internal` (not `private`) so the regression test
    // `testActivationBeforeInitializeDoesNotArmSwallowing` can invoke
    // the handler directly to simulate a pre-init NSApplication /
    // NSWorkspace activation event.
    func recoverSystemIntegrations() {
        // P2-13: didBecomeActive and didWake observers are registered
        // in init() before the async initialize() finishes wiring the
        // coordinator, hotkey onPress/onRelease callbacks, and the
        // explicit `translationHotkey/escapeHotkey.setSwallowArmed(false)`
        // resets. Without this guard a notification arriving during the
        // init window would run refreshPermissions() ->
        // updateHotkeyRegistrations() which starts CGEventTap hotkeys
        // whose HotkeyService.swallowArmed still defaults to `true`,
        // swallowing user keystrokes with no handler wired. Return early
        // until initialize() sets isReady at its own tail.
        guard isReady, !isShuttingDown else { return }
        recoverSystemIntegrationsInvocationCount += 1
        microphones = audio.availableInputDevices()
        refreshPermissions()
        capsule.repositionIfVisible()
    }
}

// MARK: - Bounded quit-time flush (P2-14)

private extension AppEnvironment {
    // Bounded variant of `await coordinator.stop()` for `shutdown()`.
    // stop() finalizes through the network (bounded at 8 s by the
    // coordinator's own finishWithTimeout), reasoning, insertion and the
    // history write, but a socket that never answers and ignores
    // cancellation would otherwise park the quit sequence forever with the
    // user staring at a beach ball — `applicationShouldTerminate` already
    // returned `.terminateLater` and only replies after this returns. Race
    // the stop against a watchdog so the first winner resumes the
    // continuation even when the loser refuses to unwind (a `withTaskGroup`
    // variant would still block on the group's implicit join). This mirrors
    // DictationCoordinator's P2-2 `awaitDrainWithTimeout` shape, which
    // lives in a fileprivate extension there and so cannot be called from
    // this file. Losing an unfinishable tail beats blocking quit; dropping
    // the whole recording — the pre-fix behavior — is worse than both.
    nonisolated static func awaitStopWithTimeout(
        _ stopTask: Task<Void, Never>,
        timeout: Duration = .seconds(3)
    ) async {
        let gate = ShutdownClaimGate()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Task {
                await stopTask.value
                if gate.claim() { continuation.resume() }
            }
            Task {
                try? await Task.sleep(for: timeout)
                if gate.claim() {
                    stopTask.cancel()
                    continuation.resume()
                }
            }
        }
    }
}

// Single-winner gate for the racer above: exactly one of the two branches
// may resume the continuation. Same contract as DictationCoordinator's
// ClaimGate (P2-2/P2-4), duplicated here only because that one is nested
// and private to the coordinator.
private final class ShutdownClaimGate: @unchecked Sendable {
    private var claimed = false
    private let lock = NSLock()

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

private enum DictationActivation {
    case main
    case translation
}

enum LaunchAtLoginAction: Equatable {
    case register
    case unregister
    case none

    static func resolve(enabled: Bool, status: SMAppService.Status) -> Self {
        if enabled, status == .notRegistered { return .register }
        if !enabled, status == .enabled || status == .requiresApproval { return .unregister }
        return .none
    }
}

struct RuntimeSettingsChanges: Equatable {
    let debugLogging: Bool
    let hotkeys: Bool
    let systemIntegrations: Bool
    let localModel: Bool

    init(debugLogging: Bool, hotkeys: Bool, systemIntegrations: Bool, localModel: Bool) {
        self.debugLogging = debugLogging
        self.hotkeys = hotkeys
        self.systemIntegrations = systemIntegrations
        self.localModel = localModel
    }

    init(previous: AppSettings, current: AppSettings) {
        debugLogging = previous.debugLoggingEnabled != current.debugLoggingEnabled
        hotkeys = previous.dictationKey != current.dictationKey
            || previous.translationHotkeySuffix != current.translationHotkeySuffix
            || previous.translationEnabled != current.translationEnabled
            || previous.escapeCancelsRecording != current.escapeCancelsRecording
        systemIntegrations = previous.uiLanguage != current.uiLanguage
            || previous.launchAtLogin != current.launchAtLogin
            || previous.showInDock != current.showInDock
            || previous.showInMenuBar != current.showInMenuBar
        localModel = previous.useLocalTranscription != current.useLocalTranscription
            || previous.localTranscriptionProvider != current.localTranscriptionProvider
            || previous.whisperModel != current.whisperModel
            || previous.parakeetModel != current.parakeetModel
            || previous.qwenASRModel != current.qwenASRModel
    }
}

private extension ModelInstallationState {
    var modelID: String? {
        switch self {
        case .idle: nil
        case .installing(let model, _), .installed(let model), .failed(let model, _): model
        }
    }
}

extension AppEnvironment {
    #if DEBUG
    func useHistoryForTesting(_ repository: HistoryRepository) {
        precondition(Self.isTestHost)
        history = repository
    }
    #endif

    func applyRecoverySnapshot(_ snapshot: RecoverySnapshot?, revision: UInt64) {
        guard revision > recoveryRevision else { return }
        recoveryRevision = revision
        let changed = recovery?.id != snapshot?.id
        recovery = snapshot
        if changed {
            recoveryOperation?.cancel()
            recoveryOperationID = UUID()
            recoveryBusy = false
            recoveryFailure = nil
            recoveryError = nil
            recoveryRoutes = []
        }
        if changed, snapshot?.phase == .available { loadRecoveryRoutes() }
    }

    func loadRecoveryRoutes() {
        guard let coordinator, let id = recovery?.id, recovery?.phase == .available, !isShuttingDown else { return }
        beginRecoveryOperation(id: id) { environment, settings, revision in
            let routes = try await coordinator.recoveryRoutes(id: id, settings: settings, privacyRevision: revision)
            try Task.checkCancellation()
            guard environment.recovery?.id == id else { return }
            environment.recoveryRoutes = routes
        }
    }

    func retryRecovery(route: RecoveryRoute) {
        guard let coordinator, let id = recovery?.id, !recoveryBusy, !isShuttingDown else { return }
        beginRecoveryOperation(id: id) { _, settings, revision in
            try await coordinator.retryRecovery(id: id, route: route, settings: settings, privacyRevision: revision)
        }
    }

    func discardRecovery() {
        guard let coordinator, let id = recovery?.id else { return }
        recoveryOperation?.cancel()
        recoveryOperationID = UUID()
        recoveryBusy = false
        recoveryError = nil
        recoveryFailure = nil
        Task { await coordinator.discardRecovery(id: id) }
    }

    func saveRecoveryPreview() {
        guard let coordinator, let id = recovery?.id, !recoveryBusy, !isShuttingDown else { return }
        beginRecoveryOperation(id: id) { environment, settings, revision in
            _ = try await coordinator.saveRecoveryPreview(id: id, settings: settings, privacyRevision: revision)
            environment.refreshHistory()
        }
    }

    func copyRecoveryPreview() {
        guard let coordinator, let id = recovery?.id, !recoveryBusy, !isShuttingDown else { return }
        beginRecoveryOperation(id: id) { _, settings, revision in
            try await coordinator.copyRecoveryPreview(id: id, settings: settings, privacyRevision: revision)
        }
    }

    private func beginRecoveryOperation(id: UUID,
        operation: @escaping @MainActor (AppEnvironment, AppSettings, Int) async throws -> Void) {
        recoveryOperation?.cancel()
        let token = UUID()
        recoveryOperationID = token
        recoveryBusy = true
        recoveryError = nil
        recoveryFailure = nil
        let settings = settings
        let revision = privacyRevision
        recoveryOperation = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.recoveryOperationID == token {
                    self.recoveryBusy = false
                    self.recoveryOperation = nil
                }
            }
            do { try await operation(self, settings, revision) }
            catch is CancellationError { return }
            catch {
                guard self.recoveryOperationID == token, self.recovery?.id == id, !self.isShuttingDown else { return }
                self.recoveryFailure = error
                self.recoveryError = AppLocalization.error(error, language: self.settings.uiLanguage)
            }
        }
    }

    func refreshLearningMetrics() {
        guard let history, !isShuttingDown else { return }
        metricsTask?.cancel()
        metricsRevision += 1
        let revision = metricsRevision
        let excluded = settings.correctionExcludedApplications
        learningMetricsBusy = true
        learningMetricsError = nil
        metricsTask = Task { [weak self] in
            do {
                let report = try await history.learningMetrics(excludedApplications: excluded)
                guard let self, self.metricsRevision == revision, !Task.isCancelled, !self.isShuttingDown else { return }
                self.learningMetrics = report
                self.learningMetricsBusy = false
                self.metricsTask = nil
            } catch is CancellationError {
                // A changed/cleared history invalidates an in-flight snapshot.
                // Keep the last result until a fresh request; this is not a failure.
                guard let self, self.metricsRevision == revision, !self.isShuttingDown else { return }
                self.learningMetricsBusy = false
                self.metricsTask = nil
            } catch {
                guard let self, self.metricsRevision == revision, !Task.isCancelled, !self.isShuttingDown else { return }
                self.learningMetricsBusy = false
                self.metricsTask = nil
                self.learningMetricsError = AppLocalization.error(error, language: self.settings.uiLanguage)
            }
        }
    }

    func clearLearningAndRefreshMetrics() async {
        guard !isShuttingDown else { return }
        await learning.clear()
        refreshLearningMetrics()
    }

    func loadLearningReview(recordID: Int64) async throws -> LearningReviewDraft {
        guard let history, !isShuttingDown else { throw CorrectionLearningError.historyMissing }
        return try await history.loadLearningReview(recordID: recordID,
                                                   excludedApplications: settings.correctionExcludedApplications)
    }

    func saveLearningReview(recordID: Int64, review: LearningTermReview) async throws {
        guard let history, !isShuttingDown else { throw CorrectionLearningError.historyMissing }
        guard settings.correctionLearningEnabled, settings.historyEnabled else { throw CancellationError() }
        let permit = learningReviewPermit
        try await history.saveLearningReview(recordID: recordID, review: review,
            excludedApplications: settings.correctionExcludedApplications, canSave: { permit.isValid })
        await learning.refresh()
        refreshLearningMetrics()
    }
}
