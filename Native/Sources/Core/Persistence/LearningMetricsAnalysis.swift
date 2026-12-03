import Foundation

struct LearningMetricsSession: Sendable {
    var historyID: Int64
    var completion: String
    var context: LearningSessionContext?
    var sample: CorrectionSample?
}

enum LearningReviewValidator {
    static func isValid(_ review: LearningTermReview, sample: CorrectionSample, spellings: [String]) -> Bool {
        guard review.sampleRevision == sample.revision, let originalRange = review.originalRange,
              let before = originalRange.text(in: sample.original),
              let after = review.finalRange.text(in: sample.corrected ?? sample.original,
                                                allowEmpty: review.outcome == .intentionalRewrite) else { return false }
        switch review.outcome {
        case .expectedCorrect:
            guard before == after, spellings.contains(before),
                  LearningTextAlignment.occurrences(of: before, in: sample.original).contains(originalRange),
                  LearningTextAlignment.occurrences(of: after, in: sample.corrected ?? sample.original).contains(review.finalRange) else { return false }
        case .neededCorrection:
            guard before != after, spellings.contains(after),
                  LearningTextAlignment.occurrences(of: after, in: sample.corrected ?? sample.original).contains(review.finalRange) else { return false }
        case .intentionalRewrite:
            guard before != after, spellings.contains(before),
                  LearningTextAlignment.occurrences(of: before, in: sample.original).contains(originalRange) else { return false }
        }
        return LearningTextAlignment.reviewIsAligned(original: sample.original, final: sample.corrected ?? sample.original,
                       before: originalRange, after: review.finalRange,
                       needsChange: review.outcome != .expectedCorrect)
    }
}

enum LearningMetricsAnalyzer {
    static func report(sessions: [LearningMetricsSession], events: [LearnedTermEvent],
                       trainingSources: [UUID: Set<UUID>], excludedApplications: [String]) throws -> LearningMetricsReport {
        try Task.checkCancellation()
        var report = LearningMetricsReport()
        report.legacyHistoryCount = sessions.filter { $0.context == nil }.count
        // A recovered/retried origin remains one observation. Do not borrow an
        // older successful request when its latest saved result has no trace.
        var origins: [UUID: LearningMetricsSession] = [:]
        for session in sessions {
            guard let origin = session.context?.originSessionID else { continue }
            if session.historyID > (origins[origin]?.historyID ?? Int64.min) { origins[origin] = session }
        }
        // Matchers are local to this one immutable report, not a persistent
        // cache. Reuse their compiled patterns across retained observations.
        var matchers: [String: NSRegularExpression] = [:]
        for event in events {
            let spelling = event.spelling.precomposedStringWithCanonicalMapping
            if matchers[spelling] == nil { matchers[spelling] = LearningTextAlignment.presenceMatcher(for: spelling) }
        }
        var rows: [String: LearningTermMetrics] = [:]
        for session in origins.values.sorted(by: { $0.historyID < $1.historyID }) {
            try Task.checkCancellation()
            guard let context = session.context, context.learningEnabled, session.completion == "complete" else { continue }
            guard sourceAllowed(sample: session.sample, context: context, excludedApplications: excludedApplications) else { continue }
            let sample = session.sample
            let exposed = exposures(context: context, events: events, trainingSources: trainingSources)
            let validReviews = (sample?.termReviews ?? []).filter { review in
                guard let sample else { return false }
                let spellings = exposed.filter { $0.term.stableID == review.stableTermID }.map { $0.term.spelling }
                return LearningReviewValidator.isValid(review, sample: sample, spellings: spellings)
            }
            let complete = sample.map(observedCompletely) ?? false
            let searchable = complete ? (sample?.original.precomposedStringWithCanonicalMapping ?? "") : ""
            let searchRange = NSRange(location: 0, length: searchable.utf16.count)
            report.coverage.denominator += 1
            if complete || !validReviews.isEmpty { report.coverage.numerator += 1 }
            else { report.unknownSessions += 1 }
            for exposure in exposed {
                try Task.checkCancellation()
                let identity = exposure.term.stableID, spelling = exposure.term.spelling
                let reviews = validReviews.filter { $0.stableTermID == identity }
                for group in exposure.groups {
                    let initial = LearningTermMetrics(stableTermID: identity, term: spelling, group: group)
                    var row = rows[initial.id] ?? initial
                    if complete || !reviews.isEmpty { row.observedSessions += 1 } else { row.unknownSessions += 1 }
                    if reviews.contains(where: { $0.outcome == .neededCorrection || $0.outcome == .expectedCorrect }) {
                        row.recurrence.denominator += 1
                        if reviews.contains(where: { $0.outcome == .neededCorrection }) { row.recurrence.numerator += 1 }
                    }
                    if complete, let sample {
                        if matchers[spelling.precomposedStringWithCanonicalMapping]?.firstMatch(in: searchable, range: searchRange) != nil {
                            if let removed = LearningTextAlignment.removedOccurrences(of: spelling, original: sample.original,
                                final: sample.corrected ?? sample.original, reviews: reviews) {
                                row.suspectedMisuse.denominator += 1
                                if !removed.isEmpty { row.suspectedMisuse.numerator += 1 }
                            } else { row.unknownAlignmentSessions += 1 }
                        }
                    }
                    rows[initial.id] = row
                }
            }
        }
        report.terms = rows.values.sorted { $0.id < $1.id }
        return report
    }

    static func activeSpelling(events: [LearnedTermEvent], before date: Date) -> String? {
        var spelling: String?
        for event in events.enumerated().sorted(by: { left, right in
            left.element.timestamp == right.element.timestamp ? left.offset < right.offset : left.element.timestamp < right.element.timestamp
        }).map(\.element) where event.timestamp < date {
            switch event.kind {
            case .accepted, .reenabled: spelling = event.spelling
            // Independent manual words can remain in requests after disabling a
            // learned entry. Exposure is decided by the recorded request below.
            case .disabled, .ignored: break
            case .renamed:
                if event.relatedStableTermID != nil { spelling = nil }
                else if spelling != nil { spelling = event.spelling }
            }
        }
        return spelling
    }

    private static func observedCompletely(_ sample: CorrectionSample) -> Bool {
        guard sample.ready, let observation = sample.observation, observation.complete,
              let end = observation.endedAt else { return false }
        return end >= observation.startedAt
    }

    static func sourceAllowed(sample: CorrectionSample?, context: LearningSessionContext, excludedApplications: [String]) -> Bool {
        var source = sample ?? CorrectionSample(id: 0, original: "", timestamp: context.startedAt, application: context.application)
        if source.application.isEmpty { source.application = context.application }
        if source.applicationBundleIdentifier == nil { source.applicationBundleIdentifier = context.applicationBundleIdentifier }
        let excluded = CorrectionSample.normalizedExcludedApplications(excludedApplications)
        let origin = CorrectionSample.normalizedExcludedApplications([context.application, context.applicationBundleIdentifier ?? ""])
        guard Set(origin).isDisjoint(with: excluded) else { return false }
        return source.isEligibleForLearning(excludedApplications: excludedApplications)
    }

    static func exposures(context: LearningSessionContext, events: [LearnedTermEvent],
                          trainingSources: [UUID: Set<UUID>]) -> [LearningMetricExposure] {
        guard context.learningEnabled else { return [] }
        let selected = context.requests.filter {
            $0.originSessionID == context.originSessionID && $0.completed && $0.adopted
                && $0.requestedAt >= context.startedAt && ["asr", "reasoning"].contains($0.stage)
        }
        let groups = Dictionary(grouping: selected) {
            LearningMetricGroup(stage: $0.stage, provider: $0.provider, requestedModel: $0.requestedModel,
                                language: $0.language, reasoningConfiguration: context.reasoningConfiguration)
        }
        let words = groups.mapValues { requests in
            Set(requests.filter { $0.vocabulary.notCarriedReason == nil }.flatMap { $0.vocabulary.terms }
                .map { $0.lowercased().precomposedStringWithCanonicalMapping })
        }
        return Dictionary(grouping: events, by: \.stableTermID).compactMap { identity, history in
            guard !trainingSources[identity, default: []].contains(context.originSessionID),
                  let spelling = activeSpelling(events: history, before: context.startedAt) else { return nil }
            let carried = words.compactMap { group, terms in
                terms.contains(spelling.lowercased().precomposedStringWithCanonicalMapping) ? group : nil
            }
            guard !carried.isEmpty else { return nil }
            return LearningMetricExposure(term: LearningReviewTerm(stableID: identity, spelling: spelling), groups: carried)
        }
    }
}
