import Foundation

struct RecoveryRoute: Equatable, Hashable, Identifiable, Sendable {
    enum Kind: String, Sendable { case local, cloud }
    let kind: Kind
    let provider: String
    let model: String
    let host: String
    let endpoint: String
    var id: String { [kind.rawValue, provider, model, endpoint].joined(separator: "|") }
}

struct RecoverySnapshot: Equatable, Identifiable, Sendable {
    enum Phase: Sendable { case available, transcribing, preview }
    let id: UUID
    let originSessionID: UUID
    let createdAt: Date
    let expiresAt: Date
    let durationSeconds: Double
    let isPartial: Bool
    var failureMessage: String
    var attemptID: UUID?
    var phase: Phase = .available
    var route: RecoveryRoute?
    var previewText: String?
    var savedRecordID: Int64?
}

enum RecoveryError: LocalizedError, Equatable {
    case unavailable, busy, routeChanged, historyDisabled

    var localizationKey: String {
        switch self {
        case .unavailable: "recovery.error.unavailable"
        case .busy: "recovery.error.busy"
        case .routeChanged: "recovery.error.routeChanged"
        case .historyDisabled: "recovery.error.historyDisabled"
        }
    }

    var errorDescription: String? { NSLocalizedString(localizationKey, comment: "") }
}

/// One retained recording; request encoders may make temporary copies, but no
/// recovery audio, credentials or preview is persisted implicitly.
struct RecoveryAudio {
    var snapshot: RecoverySnapshot
    var pcm: Data
    let source: TextInsertionTarget?
    var policy: AppSettings
    var failure: Error
    var permit: SessionPrivacyPermit?
    var observation: SessionPrivacyObservation?
    var savedRecord: TranscriptionRecord?
    var learningContext: LearningSessionContext?
    var requestLedger: LearningRequestLedger?
}
