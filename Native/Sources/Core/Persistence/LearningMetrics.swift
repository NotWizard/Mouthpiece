import CryptoKit
import Foundation

/// Captured after the provider adapter has constructed its request fields.
/// This describes a client request, not the provider's use of the vocabulary.
struct LearningVocabularySnapshot: Codable, Equatable, Sendable {
    var terms: [String]
    var mechanism: String
    var omittedCount = 0
    var notCarriedReason: String?

    var version: String {
        var digest = SHA256()
        let fields = ["v1", mechanism, String(omittedCount), notCarriedReason == nil ? "0" : "1",
                      notCarriedReason ?? "", String(terms.count)] + terms
        for field in fields { digest.update(data: Data("\(field.utf8.count):\(field)".utf8)) }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct LearningRequestRecord: Codable, Equatable, Sendable {
    var id = UUID()
    var originSessionID: UUID
    var attemptID: UUID
    var stage: String
    var provider: String
    var requestedModel: String
    var language: String
    var requestedAt: Date
    var vocabulary: LearningVocabularySnapshot
    /// A complete response was received; this does not assert vocabulary use.
    var completed = false
    /// The client selected this request's output, not a server acknowledgement.
    var adopted = false
}

struct LearningSessionContext: Codable, Equatable, Sendable {
    var originSessionID: UUID
    var startedAt: Date
    var learningEnabled: Bool
    var reasoningConfiguration: String
    var application = ""
    var applicationBundleIdentifier: String?
    var learningEpoch: UUID?
    var requests: [LearningRequestRecord] = []
}

struct LearningObservation: Codable, Equatable, Sendable {
    var startedAt: Date
    var endedAt: Date?
    var complete = false
}

struct LearningTextRange: Codable, Equatable, Sendable {
    var location: Int
    var length: Int

    func text(in value: String, allowEmpty: Bool = false) -> String? {
        guard location >= 0, length >= (allowEmpty ? 0 : 1), location <= value.utf16.count,
              length <= value.utf16.count - location,
              let range = Range(NSRange(location: location, length: length), in: value),
              range.lowerBound == value.endIndex || value.indices.contains(range.lowerBound),
              range.upperBound == value.endIndex || value.indices.contains(range.upperBound) else { return nil }
        return String(value[range])
    }
}

struct LearningTermReview: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Sendable {
        case expectedCorrect, neededCorrection, intentionalRewrite
    }

    var stableTermID: UUID
    var sampleRevision: UUID
    var originalRange: LearningTextRange?
    /// Refers to corrected text when present, otherwise the original output.
    var finalRange: LearningTextRange
    var outcome: Outcome
}

struct LearningReviewTerm: Identifiable, Equatable, Sendable {
    var id: String { stableID.uuidString + ":" + spelling }
    var stableID: UUID
    var spelling: String
}

struct LearningReviewDraft: Equatable, Sendable {
    var recordID: Int64
    var sampleRevision: UUID
    var original: String
    var final: String
    var eligibleTerms: [LearningReviewTerm]
}

struct LearnedTermEvent: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case accepted, disabled, reenabled, renamed, ignored
    }

    var id = UUID()
    var stableTermID: UUID
    var kind: Kind
    var timestamp: Date
    var spelling: String
    var previousSpelling: String?
    var relatedStableTermID: UUID?
}

struct LearningMetricCount: Equatable, Sendable {
    var numerator = 0
    var denominator = 0
    var ratio: Double? { denominator > 0 ? Double(numerator) / Double(denominator) : nil }
}

struct LearningMetricGroup: Hashable, Sendable {
    var stage: String
    var provider: String
    var requestedModel: String
    var language: String
    var reasoningConfiguration: String
}

struct LearningTermMetrics: Identifiable, Equatable, Sendable {
    var id: String {
        [stableTermID.uuidString, term, group.stage, group.provider, group.requestedModel,
         group.language, group.reasoningConfiguration].map { "\($0.utf8.count):\($0)" }.joined()
    }
    var stableTermID: UUID
    var term: String
    var group: LearningMetricGroup
    var recurrence = LearningMetricCount()
    var suspectedMisuse = LearningMetricCount()
    var observedSessions = 0
    var unknownSessions = 0
    var unknownAlignmentSessions = 0
}

struct LearningMetricsReport: Equatable, Sendable {
    var coverage = LearningMetricCount()
    var unknownSessions = 0
    var legacyHistoryCount = 0
    var terms: [LearningTermMetrics] = []
}

struct LearningMetricExposure: Sendable {
    var term: LearningReviewTerm
    var groups: [LearningMetricGroup]
}
