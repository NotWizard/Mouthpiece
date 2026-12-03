import CryptoKit
import Foundation

/// Ephemeral attribution owned by one dictation. It contains vocabulary and
/// request metadata, never audio, credentials, endpoints or transcript text.
/// A late request cannot modify the snapshot once the session is sealed.
final class LearningRequestLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var context: LearningSessionContext
    private var sealed = false

    init(context: LearningSessionContext) { self.context = context }

    func trace(stage: String, attemptID: UUID = UUID()) -> LearningRequestTrace {
        LearningRequestTrace(ledger: self, attemptID: attemptID, stage: stage)
    }

    fileprivate func submit(attemptID: UUID, stage: String, provider: String, model: String,
                            language: String?, vocabulary: LearningVocabularySnapshot) {
        lock.lock()
        defer { lock.unlock() }
        guard !sealed else { return }
        context.requests.append(LearningRequestRecord(
            originSessionID: context.originSessionID, attemptID: attemptID, stage: stage,
            provider: provider, requestedModel: model, language: language ?? "unspecified",
            requestedAt: Date(), vocabulary: vocabulary
        ))
    }

    fileprivate func adopt(attemptID: UUID, stage: String, completed: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !sealed else { return }
        for index in context.requests.indices where context.requests[index].stage == stage {
            context.requests[index].adopted = context.requests[index].attemptID == attemptID
            if context.requests[index].adopted { context.requests[index].completed = completed }
        }
    }

    func snapshot(seal: Bool = false) -> LearningSessionContext {
        lock.lock()
        defer { lock.unlock() }
        if seal { sealed = true }
        return context
    }

    func discard() {
        lock.lock()
        sealed = true
        context.requests.removeAll()
        lock.unlock()
    }
}

struct LearningRequestTrace: Equatable, Sendable {
    fileprivate let ledger: LearningRequestLedger
    let attemptID: UUID
    let stage: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ledger === rhs.ledger && lhs.attemptID == rhs.attemptID && lhs.stage == rhs.stage
    }

    /// Call immediately before submission, using the adapter's final fields.
    /// A recorded attempt does not assert receipt or vocabulary use by a server.
    func submitted(provider: String, model: String, language: String?, terms: [String],
                   requestedTerms: [String], mechanism: String, notCarriedReason: String? = nil) {
        let carried = Set(terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let requested = Set(requestedTerms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        ledger.submit(attemptID: attemptID, stage: stage, provider: provider, model: model, language: language,
                      vocabulary: LearningVocabularySnapshot(terms: terms, mechanism: mechanism,
                                                             omittedCount: requested.subtracting(carried).count,
                                                             notCarriedReason: notCarriedReason))
    }

    func adopt(completed: Bool = true) { ledger.adopt(attemptID: attemptID, stage: stage, completed: completed) }
}

extension LearningRequestLedger {
    static func makeContext(sessionID: UUID, startedAt: Date, settings: AppSettings,
                            target: TextInsertionTarget?, epoch: UUID) -> LearningSessionContext {
        var context = LearningSessionContext(originSessionID: sessionID, startedAt: startedAt,
            learningEnabled: settings.correctionLearningEnabled,
            reasoningConfiguration: processingConfiguration(settings),
            application: target?.applicationName ?? "", applicationBundleIdentifier: target?.bundleIdentifier)
        context.learningEpoch = epoch
        return context
    }

    static func processingConfiguration(_ settings: AppSettings) -> String {
        // Group applied processing settings without storing private prompts,
        // replacement text or endpoints. Inactive LLM settings are irrelevant.
        let usesModel = settings.useReasoningModel || settings.translationEnabled
        let reasoningModel = !usesModel ? "" : settings.reasoningModel.isEmpty
            ? ProviderCatalog.reasoningDefaultModel(for: settings.reasoningProvider) : settings.reasoningModel
        let usesCustomCloud = settings.cloudTranscriptionProvider == "custom"
            && (!settings.useLocalTranscription || settings.allowCloudFallback)
        let profile: [Any] = [usesModel ? settings.reasoningProvider : "", reasoningModel,
            usesModel ? settings.customPrompt : "",
            usesModel && settings.reasoningProvider == "custom" ? settings.reasoningBaseURL : "",
            usesCustomCloud ? settings.cloudTranscriptionBaseURL : "",
            settings.translationEnabled ? settings.translationTargetLanguage : "",
            usesModel && settings.bailianReasoningEnableThinking, usesModel && settings.deepseekReasoningEnableThinking,
            usesModel && settings.customReasoningEnableThinking,
            usesModel ? settings.terminologyProfile.avoidedTerms.joined(separator: "\n") : "",
            settings.terminologyProfile.replacementRules.sorted { $0.key < $1.key }.map { [$0.key, $0.value] }]
        let data = (try? JSONSerialization.data(withJSONObject: profile)) ?? Data()
        let digest = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "cleanup=\(settings.useReasoningModel);translation=\(settings.translationEnabled);profile=\(digest)"
    }
}
