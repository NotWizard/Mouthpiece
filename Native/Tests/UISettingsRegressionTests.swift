import AppKit
import SwiftUI
import XCTest
@testable import Mouthpiece

@MainActor
final class UISettingsRegressionTests: XCTestCase {
    func testMinimumControlPanelKeepsSplitInsideViewportInEveryLanguage() async throws {
        for language in [UILanguage.english, .simplifiedChinese, .traditionalChinese] {
            let suite = "ControlPanelGeometry.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let repository = SettingsRepository(defaults: defaults)
            defer { repository.flush(); defaults.removePersistentDomain(forName: suite) }
            var settings = AppSettings()
            settings.onboardingCompleted = true
            settings.uiLanguage = language
            try repository.save(settings)
            defaults.set("privacy", forKey: "controlPanel.selectedSection")
            let environment = AppEnvironment(bootstrap: false, settingsRepository: repository)
            XCTAssertFalse(environment.permissions.accessibility, "Keep the long permission banner in this regression")
            let view = ControlPanelView().defaultAppStorage(defaults)
                .environmentObject(environment).environment(\.locale, language.locale)
            let host = NSHostingController(rootView: view)
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
            window.setContentSize(NSSize(width: 860, height: 640))
            defer { window.close() }
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            host.view.layoutSubtreeIfNeeded()
            func findSplit(_ view: NSView) -> NSSplitView? {
                if let split = view as? NSSplitView { return split }
                return view.subviews.lazy.compactMap(findSplit).first
            }
            let split = try XCTUnwrap(findSplit(host.view))
            let frame = split.convert(split.bounds, to: host.view)
            XCTAssertEqual(host.view.bounds.size.width, 860, accuracy: 1)
            XCTAssertEqual(host.view.bounds.size.height, 640, accuracy: 1)
            XCTAssertGreaterThanOrEqual(frame.minY, -1, "\(language): header must not be above the viewport")
            XCTAssertLessThanOrEqual(frame.maxY, host.view.bounds.maxY + 1, "\(language): long content belongs in the scroll view")
        }
    }

    func testUnconfirmedPasteNoticeSurvivesCapsuleAndClearsForNextSession() {
        let environment = AppEnvironment(bootstrap: false)
        var completed = DictationSnapshot(sessionID: UUID(), phase: .completed, partialText: "finished text",
                                           audioLevel: 0, errorMessage: nil, isTranslation: false,
                                           insertionOutcome: .pasteEventSent)
        environment.updateInsertionNotice(from: completed)
        environment.updateInsertionNotice(from: .idle)
        XCTAssertEqual(environment.lastInsertionOutcome, .pasteEventSent)
        XCTAssertEqual(CapsuleContentKind.resolve(completed), .status, "Completion must show the delivery status instead of hiding it behind transcript text")
        XCTAssertTrue(AppLocalization.string(TextInsertionOutcome.pasteEventSent.detailKey, language: .english).contains("not confirmed"))
        environment.dismissInsertionNotice()
        XCTAssertNil(environment.lastInsertionOutcome)
        completed.insertionOutcome = .confirmedAccessibility
        environment.updateInsertionNotice(from: completed)
        XCTAssertEqual(environment.lastInsertionOutcome, .confirmedAccessibility)
        completed.phase = .preparing
        environment.updateInsertionNotice(from: completed)
        XCTAssertNil(environment.lastInsertionOutcome)
    }

    func testInsertionTimeoutWrapperPreservesOutcomeAndCancelsExpiredWork() async throws {
        let result = try await DictationCoordinator.reasoningWithTimeout(Task<TextInsertionOutcome, Error> { .pasteEventSent })
        XCTAssertEqual(result, .pasteEventSent)
        let pending = Task<TextInsertionOutcome, Error> {
            try await Task.sleep(for: .seconds(5))
            return .confirmedAccessibility
        }
        do {
            _ = try await DictationCoordinator.reasoningWithTimeout(pending, timeout: .milliseconds(20))
            XCTFail("A timed-out insertion cannot report confirmed delivery")
        } catch DictationSessionError.finalizeTimedOut {
            XCTAssertTrue(pending.isCancelled)
        }
    }

    func testVisibleLearningErrorRetranslatesAndClearedErrorStaysCleared() async throws {
        let suite = "UISettingsRegressionTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let repository = SettingsRepository(defaults: defaults)
        defer { repository.flush(); defaults.removePersistentDomain(forName: suite) }
        var settings = AppSettings()
        settings.uiLanguage = .english
        settings.correctionLearningEnabled = true
        try repository.save(settings)
        let environment = AppEnvironment(bootstrap: false, settingsRepository: repository)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LearningError-\(UUID())")
        let history = try HistoryRepository(databaseURL: directory.appendingPathComponent("history.sqlite"))
        do {
            try await environment.learning.configure(history: history) { _, _, _ in [] }
            await environment.learning.accept(LearnedTerm(term: "Missing term", category: "technical", evidence: []))
            let english = environment.learning.errorMessage
            XCTAssertEqual(english, AppLocalization.error(CorrectionLearningError.historyMissing, language: .english))
            settings.uiLanguage = .simplifiedChinese
            environment.saveSettings(settings)
            XCTAssertEqual(environment.learning.errorMessage,
                           AppLocalization.error(CorrectionLearningError.historyMissing, language: .simplifiedChinese))
            XCTAssertNotEqual(environment.learning.errorMessage, english)
            await environment.learning.clear()
            settings.uiLanguage = .english
            environment.saveSettings(settings)
            XCTAssertNil(environment.learning.errorMessage)
        } catch {
            await environment.learning.shutdown()
            try? await history.close()
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        await environment.learning.shutdown()
        try await history.close()
        try FileManager.default.removeItem(at: directory)
    }

    func testLocalModelAvailabilityRequiresRuntimeAndSupportedPlatform() {
        XCTAssertFalse(LocalTranscriptionRows.isReady(modelInstalled: true, runtimeAvailable: false, platformSupported: true),
                       "Retained model weights alone cannot make a missing bundled runtime usable")
        XCTAssertFalse(LocalTranscriptionRows.isReady(modelInstalled: true, runtimeAvailable: true, platformSupported: false),
                       "A downloaded model cannot enable an unsupported platform")
        XCTAssertFalse(LocalTranscriptionRows.isReady(modelInstalled: false, runtimeAvailable: true, platformSupported: true),
                       "A bundled runtime without model weights is not ready")
        XCTAssertTrue(LocalTranscriptionRows.isReady(modelInstalled: true, runtimeAvailable: true, platformSupported: true))
    }

    func testCloudProviderRoundTripKeepsCustomModelsAndEndpoint() {
        var settings = AppSettings()
        settings.cloudTranscriptionProvider = "custom"
        settings.cloudTranscriptionModel = "personal-asr-v2"
        settings.cloudTranscriptionBaseURL = "https://speech.example.com/v1"

        settings = CloudTranscriptionSupport.select("deepgram", in: settings)
        XCTAssertEqual(settings.cloudTranscriptionModel, "nova-3")
        settings.cloudTranscriptionModel = "nova-3-specialized"
        settings = CloudTranscriptionSupport.select("custom", in: settings)
        XCTAssertEqual(settings.cloudTranscriptionModel, "personal-asr-v2")
        XCTAssertEqual(settings.cloudTranscriptionBaseURL, "https://speech.example.com/v1")
        settings = CloudTranscriptionSupport.select("deepgram", in: settings)
        XCTAssertEqual(settings.cloudTranscriptionModel, "nova-3-specialized")
    }

    func testDeferredFieldCannotCommitToAnotherProvider() {
        XCTAssertTrue(DeferredSettingTextField.canCommit(ownerProvider: "openai", currentProvider: "openai"))
        XCTAssertFalse(DeferredSettingTextField.canCommit(ownerProvider: "openai", currentProvider: "custom"))
        XCTAssertTrue(DeferredSettingTextField.canCommit(ownerProvider: nil, currentProvider: nil))
    }

    func testApplicationExclusionsRequireExactBundleIdentifiers() {
        XCTAssertTrue(PrivacyDiagnosticsView.validBundleID(" com.example.my-app "))
        for value in ["", "com.*", "com..app", "com.example/app", "https://example.com", "app"] {
            XCTAssertFalse(PrivacyDiagnosticsView.validBundleID(value), value)
        }
    }

    func testRetiredModelWarningDoesNotFlagCustomOrCurrentModels() {
        XCTAssertTrue(ReasoningProviderSupport.isRetiredDefault("gemini-2.0-flash"))
        XCTAssertTrue(ReasoningProviderSupport.isRetiredDefault("claude-3-5-haiku-latest"))
        XCTAssertFalse(ReasoningProviderSupport.isRetiredDefault("my-personal-model"))
        XCTAssertFalse(ReasoningProviderSupport.isRetiredDefault(ProviderCatalog.reasoningDefaultModel(for: "gemini")))
    }

    func testErrorAndDateUseSelectedLanguage() {
        let english = AppLocalization.error(SettingsValidationError.invalidEndpoint, language: .english)
        let chinese = AppLocalization.error(SettingsValidationError.invalidEndpoint, language: .simplifiedChinese)
        XCTAssertTrue(english.contains("HTTPS"))
        XCTAssertTrue(chinese.contains("请输入"))
        XCTAssertNotEqual(english, chinese)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertNotEqual(AppLocalization.date(date, language: .english), AppLocalization.date(date, language: .simplifiedChinese))
    }

    func testGenericErrorDetailsAreBoundedAndRedacted() {
        let error = NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey:
            "Authorization: Bearer secret-token " + String(repeating: "x", count: 1_000)])
        let message = AppLocalization.error(error, language: .english)
        XCTAssertFalse(message.contains("secret-token"))
        XCTAssertLessThan(message.count, 400)
    }

    func testInvalidEndpointDoesNotReplaceSavedSettings() throws {
        let suite = "UISettingsRegressionTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let repository = SettingsRepository(defaults: defaults)
        let environment = AppEnvironment(bootstrap: false, settingsRepository: repository)
        var settings = environment.settings
        settings.reasoningProvider = "custom"
        settings.reasoningBaseURL = "https://safe.example.com/v1"
        environment.saveSettings(settings)
        settings.reasoningBaseURL = "https://user:password@example.com/v1"
        environment.saveSettings(settings)
        XCTAssertEqual(environment.settings.reasoningBaseURL, "https://safe.example.com/v1")
        XCTAssertNotNil(environment.operationError)
    }

    func testPromptPreviewUsesCurrentDraftWithoutSavingIt() async throws {
        let suite = "UISettingsRegressionTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let repository = SettingsRepository(defaults: defaults)
        var saved = AppSettings()
        saved.customPrompt = "Saved instructions"
        saved.translationEnabled = true
        saved.translationTargetLanguage = "French"
        try repository.save(saved)
        let environment = AppEnvironment(bootstrap: false, settingsRepository: repository)
        let output = try await environment.previewReasoning(text: "sample input", prompt: "Unsaved draft") { text, settings in
            XCTAssertEqual(text, "sample input")
            XCTAssertEqual(settings.customPrompt, "Unsaved draft")
            XCTAssertTrue(settings.useReasoningModel)
            XCTAssertFalse(settings.translationEnabled)
            return "preview output"
        }
        XCTAssertEqual(output, "preview output")
        XCTAssertEqual(environment.settings.customPrompt, "Saved instructions")
        XCTAssertTrue(environment.settings.translationEnabled)
        XCTAssertEqual(repository.load().customPrompt, "Saved instructions")

        do {
            _ = try await environment.previewReasoning(text: "sample", prompt: "Another draft") { _, _ in
                throw CancellationError()
            }
            XCTFail("Cancelled preview should not succeed")
        } catch is CancellationError {
            XCTAssertEqual(environment.settings.customPrompt, "Saved instructions")
            XCTAssertTrue(environment.settings.translationEnabled)
        }
    }
}
