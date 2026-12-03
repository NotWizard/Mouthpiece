import Foundation

extension UILanguage {
    var locale: Locale {
        localizationIdentifier.map { Locale(identifier: $0) } ?? .current
    }

    var localizationIdentifier: String? {
        switch self {
        case .simplifiedChinese: "zh-Hans"
        case .traditionalChinese: "zh-Hant"
        case .english: "en"
        case .system: nil
        }
    }
}

enum AppLocalization {
    static func error(_ error: Error, language: UILanguage) -> String {
        func message(_ key: String) -> String { string(key, language: language) }
        func detail(_ key: String, _ value: String) -> String {
            format(key, language: language, String(LogRedactor.redact(value).prefix(300)))
        }
        if let key = dataOperationErrorKey(error) { return message(key) }
        switch error {
        case let error as RecoveryError: return message(error.localizationKey)
        case is SessionPrivacyError: return message("error.privacyContextChanged")
        case is SettingsValidationError: return message("error.invalidEndpoint")
        case is SettingsRepositoryError: return message("error.settingsStore")
        case is HistoryRepositoryError: return message("error.historyStore")
        case let error as DictationSessionError:
            switch error {
            case .noSpeech: return message("error.noSpeech")
            case .maximumDurationReached: return message("error.recordingLimit")
            case .preparingTimedOut, .finalizeTimedOut: return message("error.timeout")
            }
        case let error as CorrectionLearningError:
            switch error {
            case .invalidResponse: return message("learning.error.response")
            case .tooMuchText: return message("learning.error.size")
            case .invalidCorrection: return message("learning.error.correction")
            case .historyMissing: return message("learning.error.historyMissing")
            case .excludedSource: return message("learning.error.excludedSource")
            case .insufficientContext: return message("learning.error.context")
            case .invalidReview: return message("learning.error.reviewRange")
            case .staleReview: return message("learning.error.reviewStale")
            }
        case let error as AudioCaptureError:
            switch error {
            case .permissionDenied: return message("error.microphonePermission")
            case .unavailableInput, .selectedInputUnavailable: return message("error.microphoneUnavailable")
            case .noAudioFrames: return message("error.noAudio")
            case .inputDeviceChanged: return message("error.microphoneChanged")
            case .converterCreationFailed, .converterFailed, .engineException: return message("error.microphoneStart")
            }
        case let error as TextInsertionError:
            switch error {
            case .targetUnavailable: return message("error.targetUnavailable")
            case .blockedSensitiveApplication(let name): return detail("error.protectedApplication", name)
            case .accessibilityPermissionDenied: return message("error.accessibilityPermission")
            case .targetBusy(let name): return detail("error.targetBusy", name)
            case .secureInputActive: return message("error.secureInput")
            case .insertionFailed: return message("error.insertionFailed")
            case .insertionUncertain: return message("error.insertionUncertain")
            case .clipboardUnavailable: return message("error.clipboardUnavailable")
            }
        case let error as ReasoningServiceError:
            switch error {
            case .missingAPIKey(let provider): return detail("error.missingAPIKey", provider)
            case .invalidEndpoint: return message("error.invalidEndpoint")
            case .providerResponse(let value): return detail("error.provider", value)
            case .providerStatus(let status): return format("error.providerStatus", language: language, status)
            case .incompleteResponse, .emptyResponse: return message("error.incompleteResponse")
            }
        case let error as LocalModelRuntimeError:
            switch error {
            case .binaryMissing, .binaryVerificationFailed: return message("speech.runtimeMissing")
            case .modelMissing: return message("error.modelMissing")
            case .unsupported: return message("speech.unsupportedPlatform")
            case .startupTimedOut: return message("error.timeout")
            case .noAvailablePort, .launchFailed, .invalidResponse: return message("error.localRuntime")
            }
        case let error as ModelInstallationError:
            switch error {
            case .unknownModel, .unsupported: return message("speech.unsupportedPlatform")
            case .invalidDownload, .checksumMismatch: return message("error.modelValidation")
            case .runtimeMissing: return message("speech.runtimeMissing")
            case .operationInProgress: return message("error.modelBusy")
            case .commandFailed(let value): return detail("error.provider", value)
            }
        case let error as URLError:
            switch error.code {
            case .timedOut: return message("error.timeout")
            case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost:
                return message("error.connection")
            case .badURL, .unsupportedURL: return message("error.invalidEndpoint")
            default: return detail("error.generic", error.localizedDescription)
            }
        case is CancellationError: return message("error.cancelled")
        default: return detail("error.generic", error.localizedDescription)
        }
    }

    private static func dataOperationErrorKey(_ error: Error) -> String? {
        switch error {
        case let error as RemoteResourceCleanupError:
            switch error {
            case .capacityExceeded: "error.remoteCleanupBacklog"
            case .ledgerUnavailable: "error.remoteCleanupLedgerUnavailable"
            }
        case let error as DictionaryMutationError:
            switch error {
            case .invalidWord: "personalization.error.invalidWord"
            case .duplicateWord: "personalization.error.duplicateWord"
            case .staleWord: "personalization.error.staleWord"
            }
        default: nil
        }
    }

    static func date(_ value: Date, language: UILanguage) -> String {
        value.formatted(Date.FormatStyle(date: .long, time: .shortened).locale(language.locale))
    }

    static func format(_ key: String, language: UILanguage, _ arguments: CVarArg...) -> String {
        String(format: string(key, language: language), locale: language.locale, arguments: arguments)
    }

    static func string(_ key: String, language: UILanguage) -> String {
        guard let identifier = language.localizationIdentifier,
              let path = Bundle.main.path(forResource: identifier, ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            return Bundle.main.localizedString(forKey: key, value: nil, table: nil)
        }
        return bundle.localizedString(forKey: key, value: nil, table: nil)
    }
}

extension Notification.Name {
    static let mouthpieceRuntimeSettingsChanged = Notification.Name("MouthpieceRuntimeSettingsChanged")
    static let mouthpieceToggleDictation = Notification.Name("MouthpieceToggleDictation")
}
