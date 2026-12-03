import Foundation
import XCTest
@testable import Mouthpiece

final class LearningMetricsAnalysisTests: XCTestCase {
    private let identity = UUID()
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func session(_ id: Int64, original: String = "Mouthpiece", corrected: String? = nil,
                         complete: Bool = false, origin: UUID = UUID(), seconds: Double = 100,
                         term: String = "Mouthpiece") -> LearningMetricsSession {
        let time = base.addingTimeInterval(seconds)
        let request = LearningRequestRecord(originSessionID: origin, attemptID: UUID(), stage: "asr", provider: "synthetic",
            requestedModel: "synthetic-model", language: "zh", requestedAt: time,
            vocabulary: LearningVocabularySnapshot(terms: [term], mechanism: "synthetic-keywords"), completed: true, adopted: true)
        let context = LearningSessionContext(originSessionID: origin, startedAt: time, learningEnabled: true,
            reasoningConfiguration: "off", application: "Fixture", applicationBundleIdentifier: "com.synthetic.fixture", requests: [request])
        var sample = CorrectionSample(id: id, original: original, corrected: corrected, timestamp: time,
                                     application: "Fixture", applicationBundleIdentifier: "com.synthetic.fixture")
        if complete { sample.observation = LearningObservation(startedAt: time, endedAt: time.addingTimeInterval(5), complete: true) }
        return LearningMetricsSession(historyID: id, completion: "complete", context: context, sample: sample)
    }

    private func range(_ value: String, in text: String) -> LearningTextRange {
        let range = (text as NSString).range(of: value)
        return LearningTextRange(location: range.location, length: range.length)
    }

    private func review(_ session: LearningMetricsSession, before: String, after: String,
                        outcome: LearningTermReview.Outcome) -> LearningTermReview {
        let sample = session.sample!
        return LearningTermReview(stableTermID: identity, sampleRevision: sample.revision,
            originalRange: range(before, in: sample.original), finalRange: range(after, in: sample.corrected ?? sample.original), outcome: outcome)
    }

    private func report(_ sessions: [LearningMetricsSession], extraEvents: [LearnedTermEvent] = [],
                        training: [UUID: Set<UUID>] = [:]) throws -> LearningMetricsReport {
        try LearningMetricsAnalyzer.report(sessions: sessions,
            events: [LearnedTermEvent(stableTermID: identity, kind: .accepted, timestamp: base, spelling: "Mouthpiece")] + extraEvents,
            trainingSources: training, excludedApplications: [])
    }

    func testUnknownAndUnchangedDoNotBecomeConfirmedCorrect() throws {
        let unknown = session(1)
        let unchanged = session(2, complete: true)
        var reviewed = session(3)
        let confirmed = review(reviewed, before: "Mouthpiece", after: "Mouthpiece", outcome: .expectedCorrect)
        reviewed.sample?.termReviews = [confirmed]
        let result = try report([unknown, unchanged, reviewed])
        XCTAssertEqual(result.coverage, LearningMetricCount(numerator: 2, denominator: 3))
        XCTAssertEqual(result.unknownSessions, 1)
        let term = try XCTUnwrap(result.terms.first)
        XCTAssertEqual(term.recurrence, LearningMetricCount(numerator: 0, denominator: 1))
        XCTAssertEqual(term.suspectedMisuse, LearningMetricCount(numerator: 0, denominator: 1))
        XCTAssertEqual(term.observedSessions, 2)
        XCTAssertEqual(term.unknownSessions, 1)
    }

    func testCorrectionRequiresCurrentExplicitAlignedRange() throws {
        var corrected = session(1, original: "打开 Mouth peace", corrected: "打开 Mouthpiece")
        let confirmed = review(corrected, before: "Mouth peace", after: "Mouthpiece", outcome: .neededCorrection)
        corrected.sample?.termReviews = [confirmed]
        XCTAssertEqual(try report([corrected]).terms.first?.recurrence, LearningMetricCount(numerator: 1, denominator: 1))
        corrected.sample?.revision = UUID()
        XCTAssertEqual(try report([corrected]).terms.first?.recurrence.denominator, 0)
        var invalid = confirmed
        invalid.sampleRevision = corrected.sample!.revision
        invalid.finalRange = LearningTextRange(location: 0, length: 2)
        XCTAssertFalse(LearningReviewValidator.isValid(invalid, sample: corrected.sample!, spellings: ["Mouthpiece"]))
    }

    func testRetryAndSegmentRequestsCountTheLatestOriginOnlyOnce() throws {
        let origin = UUID()
        var old = session(1, original: "Mouth peace", corrected: "Mouthpiece", origin: origin)
        let oldReview = review(old, before: "Mouth peace", after: "Mouthpiece", outcome: .neededCorrection)
        old.sample?.termReviews = [oldReview]
        var latest = session(2, origin: origin)
        let latestReview = review(latest, before: "Mouthpiece", after: "Mouthpiece", outcome: .expectedCorrect)
        latest.sample?.termReviews = [latestReview]
        var segment = latest.context!.requests[0]
        segment.id = UUID()
        latest.context?.requests.append(segment)
        var discarded = segment
        discarded.id = UUID()
        discarded.requestedModel = "discarded-model"
        discarded.adopted = false
        latest.context?.requests.append(discarded)
        let result = try report([old, latest])
        XCTAssertEqual(result.coverage.denominator, 1)
        XCTAssertEqual(result.terms.count, 1)
        XCTAssertEqual(result.terms.first?.recurrence, LearningMetricCount(numerator: 0, denominator: 1))
    }

    func testTrainingOriginsAndApprovalBoundaryAreNotHoldout() throws {
        let trainingOrigin = UUID()
        let trainingRetry = session(1, complete: true, origin: trainingOrigin, seconds: 500)
        let beforeApproval = session(2, complete: true, seconds: -1)
        let atApproval = session(3, complete: true, seconds: 0)
        let later = session(4, complete: true)
        let result = try report([trainingRetry, beforeApproval, atApproval, later], training: [identity: [trainingOrigin]])
        XCTAssertEqual(result.coverage.denominator, 4)
        XCTAssertEqual(result.terms.first?.observedSessions, 1)
    }

    func testRenameCreatesSeparateSpellingRowsAndManualExposureSurvivesDisable() throws {
        let renamed = LearnedTermEvent(stableTermID: identity, kind: .renamed, timestamp: base.addingTimeInterval(200),
                                       spelling: "NewName", previousSpelling: "Mouthpiece")
        let disabled = LearnedTermEvent(stableTermID: identity, kind: .disabled, timestamp: base.addingTimeInterval(300), spelling: "NewName")
        let result = try report([session(1, complete: true), session(2, original: "NewName", complete: true, seconds: 250, term: "NewName"),
                                 session(3, original: "NewName", complete: true, seconds: 350, term: "NewName")], extraEvents: [renamed, disabled])
        XCTAssertEqual(result.terms.count, 2)
        XCTAssertEqual(result.terms.first(where: { $0.term == "Mouthpiece" })?.observedSessions, 1)
        XCTAssertEqual(result.terms.first(where: { $0.term == "NewName" })?.observedSessions, 2)
    }

    func testMisuseDetectsChangedOccurrenceDespiteEqualNetCount() throws {
        let value = session(1, original: "first Mouthpiece stays here; later typo stays there",
                            corrected: "first replacement stays here; later Mouthpiece stays there", complete: true)
        let result = try report([value])
        XCTAssertEqual(result.terms.first?.suspectedMisuse, LearningMetricCount(numerator: 1, denominator: 1))
        XCTAssertEqual(result.terms.first?.unknownAlignmentSessions, 0)
    }

    func testIntentionalScopeDoesNotExemptAnotherChangedOccurrence() throws {
        var value = session(1, original: "one Mouthpiece keep A; two Mouthpiece keep B",
                            corrected: "one MOUTHPIECE keep A; two other keep B", complete: true)
        let intentional = review(value, before: "Mouthpiece", after: "MOUTHPIECE", outcome: .intentionalRewrite)
        value.sample?.termReviews = [intentional]
        XCTAssertEqual(try report([value]).terms.first?.suspectedMisuse, LearningMetricCount(numerator: 1, denominator: 1))
    }

    func testIntentionalDeletionConstrainsDuplicateAlignmentAndAdjacentWhitespace() throws {
        for (original, final, location) in [("Mouthpiece Mouthpiece", "Mouthpiece", 0), ("one Mouthpiece two", "one two", 4)] {
            var value = session(1, original: original, corrected: final, complete: true)
            let sample = value.sample!
            let intentional = LearningTermReview(stableTermID: identity, sampleRevision: sample.revision,
                originalRange: range("Mouthpiece", in: original), finalRange: LearningTextRange(location: location, length: 0), outcome: .intentionalRewrite)
            XCTAssertTrue(LearningReviewValidator.isValid(intentional, sample: sample, spellings: ["Mouthpiece"]))
            value.sample?.termReviews = [intentional]
            XCTAssertEqual(try report([value]).terms.first?.suspectedMisuse, LearningMetricCount(numerator: 0, denominator: 1))
        }
        let ambiguous = session(1, original: "Mouthpiece Mouthpiece", corrected: "Mouthpiece", complete: true)
        XCTAssertEqual(try report([ambiguous]).terms.first?.unknownAlignmentSessions, 1)
        XCTAssertEqual(try report([ambiguous]).terms.first?.suspectedMisuse.denominator, 0)
    }

    func testRepeatedUnchangedWordCannotBeConfirmedAtAnotherPosition() {
        for text in ["Foo Foo", "Foo Foo Foo", "Foo\nFoo"] {
            XCTAssertFalse(LearningTextAlignment.reviewIsAligned(original: text, final: text,
                before: LearningTextRange(location: 0, length: 3), after: LearningTextRange(location: 4, length: 3), needsChange: false))
        }
        XCTAssertNil(LearningTextRange(location: 1, length: 1).text(in: "🙂"))
        XCTAssertNil(LearningTextRange(location: 1, length: 1).text(in: "e\u{301}"))
    }

    func testReportCancelsAndHandlesRetentionSizedSyntheticInput() async throws {
        let values = (1...2_000).map { session(Int64($0), complete: true) }
        let began = ContinuousClock.now
        let result = try report(values)
        XCTAssertEqual(result.coverage, LearningMetricCount(numerator: 2_000, denominator: 2_000))
        XCTAssertEqual(result.terms.first?.observedSessions, 2_000)
        print("F26 synthetic 2000-session report duration: \(began.duration(to: .now))")
        let event = LearnedTermEvent(stableTermID: identity, kind: .accepted, timestamp: base, spelling: "Mouthpiece")
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try LearningMetricsAnalyzer.report(sessions: values, events: [event], trainingSources: [:], excludedApplications: [])
        }
        do { _ = try await cancelled.value; XCTFail("Cancelled reports must stop") } catch is CancellationError {}
    }
}
