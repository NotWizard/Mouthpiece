import CryptoKit
import Foundation

/// One bounded retry budget for a stable batch, without transcript or credential data.
struct LearningRetryState: Codable, Equatable, Sendable {
    struct Sample: Codable, Equatable, Sendable {
        let id: Int64
        let revision: UUID
    }

    enum Failure: String, Codable, Sendable { case transient, configuration, response }

    var samples: [Sample]
    var configurationKey: String
    var attempts: Int
    var nextEligibleAt: Date?
    var failure: Failure?

    var isPaused: Bool { attempts >= 3 || failure == .configuration || failure == .response }

    var isValid: Bool {
        (2...100).contains(samples.count) && Set(samples.map(\.id)).count == samples.count
            && samples.allSatisfy { $0.id > 0 } && (1...3).contains(attempts)
            && configurationKey.count == 64 && configurationKey.allSatisfy(\.isHexDigit)
            && failure != nil && (isPaused ? nextEligibleAt == nil : nextEligibleAt != nil)
            && nextEligibleAt.map { $0.timeIntervalSince1970.isFinite } != false
    }

    func matches(_ batch: [CorrectionSample], configuration: String) -> Bool {
        configurationKey == configuration && samples == Self.samples(for: batch)
    }

    static func samples(for batch: [CorrectionSample]) -> [Sample] {
        batch.sorted { $0.id < $1.id }.map { Sample(id: $0.id, revision: $0.revision) }
    }

    static func nextAttempt(batch: [CorrectionSample], configuration: String,
                            previous: Self?, now: Date) -> Self {
        let attempts = (previous?.attempts ?? 0) + 1
        return Self(samples: samples(for: batch), configurationKey: configuration, attempts: attempts,
                    nextEligibleAt: delay(after: attempts).map { now.addingTimeInterval($0) }, failure: .transient)
    }

    mutating func recordFailure(_ error: Error, now: Date) {
        failure = LearningRetryPolicy.classify(error)
        nextEligibleAt = isPaused ? nil : Self.delay(after: attempts).map { now.addingTimeInterval($0) }
    }

    private static func delay(after attempts: Int) -> TimeInterval? {
        switch attempts { case 1: 300; case 2: 900; default: nil }
    }
}

enum LearningRetryPolicy {
    static func configurationKey(_ settings: AppSettings) -> String {
        let model = settings.reasoningModel.isEmpty ? ProviderCatalog.reasoningDefaultModel(for: settings.reasoningProvider) : settings.reasoningModel
        let thinking = ReasoningService.resolvedEnableThinking(provider: settings.reasoningProvider, settings: settings).map(String.init) ?? ""
        let fields = [settings.reasoningProvider, model,
                      settings.reasoningProvider == "custom" ? settings.reasoningBaseURL : "",
                      thinking]
        let data = try! JSONEncoder().encode(fields)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func classify(_ error: Error) -> LearningRetryState.Failure {
        if case ReasoningServiceError.providerStatus(let code) = error {
            return code == 408 || code == 429 || (500...599).contains(code) ? .transient : .configuration
        }
        if let error = error as? URLError {
            switch error.code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed, .notConnectedToInternet:
                return .transient
            default: return .configuration
            }
        }
        if case DictationSessionError.finalizeTimedOut = error { return .transient }
        if case ReasoningServiceError.missingAPIKey = error { return .configuration }
        if case ReasoningServiceError.invalidEndpoint = error { return .configuration }
        return .response
    }
}

/// Analysis-only permission; disabling a model does not stop local correction capture.
final class LearningAnalysisPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    private var submitted = false
    var isValid: Bool { lock.withLock { valid } }
    var didSubmit: Bool { lock.withLock { submitted } }
    /// Called by the HTTP authorization check, not while waiting for credentials.
    func authorizeSubmission() -> Bool {
        lock.withLock {
            guard valid else { return false }
            submitted = true
            return true
        }
    }
    func invalidate() { lock.withLock { valid = false } }
}
