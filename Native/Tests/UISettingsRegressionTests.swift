import XCTest
@testable import Mouthpiece

@MainActor
final class UISettingsRegressionTests: XCTestCase {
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
