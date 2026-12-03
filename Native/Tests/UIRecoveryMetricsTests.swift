import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Mouthpiece

@MainActor
final class UIRecoveryMetricsTests: XCTestCase {
    func testRealHistoryReviewThroughEnvironmentUpdatesExplicitDenominator() async throws {
        let suite = "LearningReviewIntegration.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let repository = SettingsRepository(defaults: defaults)
        defer { repository.flush(); defaults.removePersistentDomain(forName: suite) }
        let environment = AppEnvironment(bootstrap: false, settingsRepository: repository)
        var settings = environment.settings
        settings.historyEnabled = true
        settings.correctionLearningEnabled = true
        settings.useReasoningModel = false
        environment.saveSettings(settings)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LearningReviewIntegration-\(UUID())")
        let history = try HistoryRepository(databaseURL: directory.appendingPathComponent("history.sqlite"))
        addTeardownBlock {
            await environment.shutdown()
            try await history.close()
            try FileManager.default.removeItem(at: directory)
        }
        environment.useHistoryForTesting(history)
        try await environment.learning.configure(history: history) { _, _, _ in
            XCTFail("Explicit review and metrics must not invoke a model")
            return []
        }
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let term = LearnedTerm(term: "Mouthpiece", category: "product", evidence: [])
        try await history.saveLearnedTerm(term)
        _ = try await history.updateLearnedTerms(ids: [term.id], status: "accepted", now: startedAt.addingTimeInterval(-60))
        let origin = UUID()
        let request = LearningRequestRecord(originSessionID: origin, attemptID: UUID(), stage: "asr", provider: "fixture",
            requestedModel: "fixture-model", language: "en", requestedAt: startedAt,
            vocabulary: LearningVocabularySnapshot(terms: [term.term], mechanism: "fixture-request"), completed: true, adopted: true)
        let context = LearningSessionContext(originSessionID: origin, startedAt: startedAt, learningEnabled: true,
            reasoningConfiguration: "off", application: "Fixture Editor", applicationBundleIdentifier: "com.fixture.editor",
            learningEpoch: await history.correctionEpoch(), requests: [request])
        let record = try await history.save(text: "Mouthpiece is ready.", rawText: nil, learningContext: context)
        var sample = CorrectionSample(id: record.id, original: record.text, timestamp: startedAt, application: "Fixture Editor")
        sample.applicationBundleIdentifier = "com.fixture.editor"
        try await history.saveCorrectionSample(sample)
        let before = try await history.learningMetrics()
        XCTAssertEqual(before.coverage.denominator, 1)
        XCTAssertEqual(before.coverage.numerator, 0)
        XCTAssertEqual(before.terms.first?.recurrence.denominator, 0, "An unchanged but unreviewed record is unknown")
        let draft = try await environment.loadLearningReview(recordID: record.id)
        let selection = LearningReviewSelection(termID: draft.eligibleTerms.first?.id, outcome: "expectedCorrect",
            originalRange: LearningTextRange(location: 0, length: 10), finalRange: LearningTextRange(location: 0, length: 10))
        let review = try XCTUnwrap(selection.review(in: draft))
        let refreshed = expectation(description: "Environment publishes real reviewed metrics")
        let subscription = environment.$learningMetrics.first(where: {
            $0.coverage.numerator == 1 && $0.terms.first?.recurrence.denominator == 1
        }).sink { _ in refreshed.fulfill() }
        defer { subscription.cancel() }
        try await environment.saveLearningReview(recordID: record.id, review: review)
        await fulfillment(of: [refreshed], timeout: 2)
        XCTAssertEqual(environment.learningMetrics.terms.first?.recurrence.numerator, 0)
        let stored = try await history.correctionSample(id: record.id)
        XCTAssertEqual(stored?.termReviews?.count, 1)
        XCTAssertEqual(stored?.original, record.text)
        XCTAssertNil(stored?.corrected, "Reviewing a correct word does not rewrite history or invent a correction")

        await environment.clearLearningAndRefreshMetrics()
        var recoveredContext = context
        recoveredContext.originSessionID = UUID()
        recoveredContext.learningEpoch = await history.correctionEpoch()
        var recoveredRequest = request
        recoveredRequest.id = UUID()
        recoveredRequest.originSessionID = recoveredContext.originSessionID
        recoveredRequest.attemptID = UUID()
        recoveredContext.requests = [recoveredRequest]
        let recovered = try await history.save(text: "An explicitly saved recovery preview.", rawText: nil,
                                                learningContext: recoveredContext)
        let noSample = try await history.correctionSample(id: recovered.id)
        XCTAssertNil(noSample)
        await environment.learning.refresh()
        XCTAssertTrue(environment.learning.samples.isEmpty)
        XCTAssertEqual(environment.learning.summary.pendingCount, 0)
        XCTAssertEqual(environment.learning.summary.acceptedCount, 0)
        let contextObserved = expectation(description: "A context-only recovery appears as unknown")
        let contextSubscription = environment.$learningMetrics.first(where: {
            $0.coverage.denominator == 1 && $0.unknownSessions == 1
        }).sink { _ in contextObserved.fulfill() }
        defer { contextSubscription.cancel() }
        environment.refreshLearningMetrics()
        await fulfillment(of: [contextObserved], timeout: 2)

        let cleared = expectation(description: "The actual clear action refreshes a context-only report")
        let clearSubscription = environment.$learningMetrics.first(where: {
            $0.coverage.denominator == 0 && $0.unknownSessions == 0
        }).sink { _ in cleared.fulfill() }
        defer { clearSubscription.cancel() }
        await environment.clearLearningAndRefreshMetrics()
        await fulfillment(of: [cleared], timeout: 2)
        let removedContext = try await history.learningContext(historyID: recovered.id)
        XCTAssertNil(removedContext)
    }

    func testRecoveryRequiresExplicitRouteAndAvailablePhase() {
        let snapshot = recovery()
        XCTAssertFalse(availability(snapshot, route: nil).canRetry)
        XCTAssertTrue(availability(snapshot).canRetry)
        XCTAssertFalse(availability(snapshot).canCopy)
        var transcribing = snapshot
        transcribing.phase = .transcribing
        XCTAssertFalse(availability(transcribing).canRetry)
    }

    func testRecoveryExpiryAndBusyDisableRetryCopyAndSave() {
        var snapshot = recovery()
        snapshot.phase = .preview
        snapshot.previewText = "A partial recovered sentence"
        for state in [availability(snapshot, busy: true), availability(snapshot, now: snapshot.expiresAt)] {
            XCTAssertFalse(state.canRetry)
            XCTAssertFalse(state.canCopy)
            XCTAssertFalse(state.canSave)
        }
    }

    func testPreviewCopyDoesNotRequireHistoryAndSavedPreviewCannotResave() {
        var snapshot = recovery()
        snapshot.phase = .preview
        snapshot.previewText = "Recovered text"
        let historyOff = availability(snapshot, historyEnabled: false)
        XCTAssertTrue(historyOff.canCopy)
        XCTAssertFalse(historyOff.canSave)
        XCTAssertTrue(availability(snapshot).canSave)
        snapshot.savedRecordID = 42
        XCTAssertTrue(availability(snapshot).canCopy)
        XCTAssertFalse(availability(snapshot).canSave)
        XCTAssertFalse(availability(snapshot).canRetry, "Successful recovery releases audio and keeps only the preview")
    }

    func testReviewRequiresExplicitOutcomeAndBothSelectedRanges() {
        let draft = reviewDraft()
        var selection = LearningReviewSelection()
        XCTAssertNil(selection.review(in: draft), "Unchanged text alone must not count as a correct review")
        selection.termID = draft.eligibleTerms[0].id
        selection.finalRange = LearningTextRange(location: 0, length: 10)
        selection.outcome = "expectedCorrect"
        XCTAssertNil(selection.review(in: draft), "The original occurrence must also be selected")
        selection.originalRange = LearningTextRange(location: 0, length: 10)
        let review = selection.review(in: draft)
        XCTAssertEqual(review?.stableTermID, draft.eligibleTerms[0].stableID)
        XCTAssertEqual(review?.sampleRevision, draft.sampleRevision)
        XCTAssertEqual(review?.outcome, .expectedCorrect)
        selection.termID = UUID().uuidString
        XCTAssertNil(selection.review(in: draft), "Only a word carried by this record can be reviewed")
    }

    func testReviewRejectsBrokenUnicodeRangeAndPreservesChosenOccurrence() {
        var draft = reviewDraft()
        draft.original = "🎙 Mouthpiece, Mouthpiece"
        draft.final = draft.original
        var selection = LearningReviewSelection(termID: draft.eligibleTerms[0].id, outcome: "expectedCorrect",
            originalRange: LearningTextRange(location: 0, length: 1), finalRange: LearningTextRange(location: 3, length: 10))
        XCTAssertNil(selection.review(in: draft), "A half-surrogate cannot be submitted as evidence")
        selection.originalRange = LearningTextRange(location: 15, length: 10)
        selection.finalRange = LearningTextRange(location: 15, length: 10)
        XCTAssertEqual(selection.review(in: draft)?.originalRange?.location, 15,
                       "Do not automatically replace the selected second occurrence with the first match")
    }

    func testNativeReviewSelectionRecordsOnlyExplicitNonemptyRange() {
        var selected: LearningTextRange?
        let coordinator = ReviewRangeTextView.Coordinator(selection: Binding(get: { selected }, set: { selected = $0 }))
        let field = NSTextView()
        field.string = "Mouthpiece and Mouthpiece"
        field.setSelectedRange(NSRange(location: 15, length: 10))
        coordinator.textViewDidChangeSelection(Notification(name: NSTextView.didChangeSelectionNotification, object: field))
        XCTAssertEqual(selected, LearningTextRange(location: 15, length: 10))
        field.setSelectedRange(NSRange(location: 15, length: 0))
        coordinator.textViewDidChangeSelection(Notification(name: NSTextView.didChangeSelectionNotification, object: field))
        XCTAssertNil(selected, "A caret is not a human-confirmed occurrence")
    }

    func testIntentionalDeletionRequiresUserSelectedCaretAndRejectsOtherOutcomes() {
        var selected: LearningTextRange?
        let coordinator = ReviewRangeTextView.Coordinator(
            selection: Binding(get: { selected }, set: { selected = $0 }), allowsEmptySelection: true)
        let field = ReviewSelectionTextView()
        field.string = "Open  today."
        field.setSelectedRange(NSRange(location: 0, length: 0))
        coordinator.textViewDidChangeSelection(Notification(name: NSTextView.didChangeSelectionNotification, object: field))
        XCTAssertNil(selected, "An untouched field's initial caret must not create deletion evidence")
        field.setSelectedRange(NSRange(location: 5, length: 0))
        coordinator.textViewDidChangeSelection(Notification(name: NSTextView.didChangeSelectionNotification, object: field))
        XCTAssertNil(selected, "A programmatic caret notification is not user confirmation")
        field.onSelectionInteraction = { coordinator.recordUserSelection($0) }
        field.onSelectionInteraction?(field) // The same callback used after native mouse/key selection.
        XCTAssertEqual(selected, LearningTextRange(location: 5, length: 0))
        var draft = reviewDraft()
        draft.original = "Open Mouthpiece today."
        draft.final = field.string
        var selection = LearningReviewSelection(termID: draft.eligibleTerms[0].id, outcome: "intentionalRewrite",
            originalRange: LearningTextRange(location: 5, length: 10), finalRange: selected)
        XCTAssertNotNil(selection.review(in: draft))
        selection.outcome = "expectedCorrect"
        XCTAssertNil(selection.review(in: draft))
        selection.outcome = "neededCorrection"
        XCTAssertNil(selection.review(in: draft))
    }

    func testEmptyMetricsRemainUnknownInsteadOfShowingZeroPercent() {
        let unknown = LearningMetricsContent.value(LearningMetricCount(), emptyKey: "metrics.noReviews", language: .english)
        XCTAssertEqual(unknown, AppLocalization.string("metrics.noReviews", language: .english))
        XCTAssertNotEqual(unknown, "metrics.noReviews")
        XCTAssertFalse(unknown.contains("%"))
        let explicit = LearningMetricsContent.value(LearningMetricCount(numerator: 1, denominator: 3),
                                                    emptyKey: "metrics.noReviews", language: .english)
        XCTAssertEqual(explicit, AppLocalization.format("metrics.fraction", language: .english, 1, 3))
    }

    func testRecoveryAndReviewErrorsUseSelectedLanguage() {
        let errors: [Error] = [RecoveryError.unavailable, RecoveryError.routeChanged,
                               CorrectionLearningError.invalidReview, CorrectionLearningError.staleReview]
        for error in errors {
            let english = AppLocalization.error(error, language: .english)
            let chinese = AppLocalization.error(error, language: .simplifiedChinese)
            XCTAssertNotEqual(english, chinese)
            XCTAssertFalse(english.hasPrefix("recovery.error."))
            XCTAssertFalse(english.hasPrefix("learning.error."))
        }
    }

    private func recovery() -> RecoverySnapshot {
        RecoverySnapshot(id: UUID(), originSessionID: UUID(), createdAt: .distantPast, expiresAt: .distantFuture,
                         durationSeconds: 12, isPartial: true, failureMessage: "Fixture failure")
    }

    private static let route = RecoveryRoute(kind: .cloud, provider: "fixture", model: "fixture-model",
                                             host: "speech.example.com", endpoint: "https://speech.example.com/v1/audio")

    private func availability(_ snapshot: RecoverySnapshot, busy: Bool = false, historyEnabled: Bool = true,
                              route: RecoveryRoute? = UIRecoveryMetricsTests.route, now: Date = .now) -> RecoveryActionAvailability {
        RecoveryActionAvailability(snapshot: snapshot, busy: busy, historyEnabled: historyEnabled, route: route, now: now)
    }

    private func reviewDraft() -> LearningReviewDraft {
        LearningReviewDraft(recordID: 1, sampleRevision: UUID(), original: "Mouthpiece", final: "Mouthpiece",
                            eligibleTerms: [LearningReviewTerm(stableID: UUID(), spelling: "Mouthpiece")])
    }
}
