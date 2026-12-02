import ApplicationServices
import XCTest
@testable import Mouthpiece

@MainActor
final class UILearningPrivacyTests: XCTestCase {
    func testAddedExclusionCancelsCaptureThatIsWaitingForSnapshot() async throws {
        let started = expectation(description: "Capture is waiting for its input snapshot")
        let gate = LearningPrivacyGate<CorrectionTextSnapshot?>()
        let controller = CorrectionLearningController(snapshotReader: { _, _ in
            started.fulfill()
            return await gate.wait()
        })
        let history = try database(for: controller)
        controller.settings.correctionLearningEnabled = true
        try await controller.configure(history: history) { _, _, _ in XCTFail("Capture must not invoke extraction"); return [] }
        let record = try await history.save(text: "Mouth peace", rawText: nil)
        let element = AXUIElementCreateApplication(1)
        let before = CorrectionTextSnapshot(element: element, text: "", selection: NSRange(location: 0, length: 0))
        let target = TextInsertionTarget(processIdentifier: 1, bundleIdentifier: "com.fixture.editor", applicationName: "Fixture")
        controller.receive(record, target: target, before: before)
        await fulfillment(of: [started], timeout: 1)
        let stored = try await history.correctionSample(id: record.id)
        var stable = try XCTUnwrap(stored)
        stable.corrected = "Mouthpiece"
        try await history.saveCorrectionSample(stable)
        controller.settings.correctionExcludedApplications = ["com.fixture.editor"]
        let later = try await history.save(text: "New active capture", rawText: nil)
        var laterSample = CorrectionSample(id: later.id, original: later.text, timestamp: later.timestamp, application: "Another app")
        laterSample.ready = false
        try await history.saveCorrectionSample(laterSample)
        // Marked text also prevents a live AXObserver if this regression fails.
        await gate.release(CorrectionTextSnapshot(element: element, text: "Unsettled private change",
                                                  selection: NSRange(location: 0, length: 0), hasMarkedText: true))
        await controller.waitForTracking()
        let saved = try await history.correctionSample(id: record.id)
        XCTAssertEqual(saved?.applicationBundleIdentifier, "com.fixture.editor")
        XCTAssertEqual(saved?.corrected, "Mouthpiece", "Revocation must preserve only the last stored stable text")
        XCTAssertEqual(saved?.ready, true)
        XCTAssertNotEqual(saved?.captureOutcome, "finished")
        XCTAssertEqual(saved?.isEligibleForLearning(excludedApplications: ["com.fixture.editor"]), false)
        let untouched = try await history.correctionSample(id: later.id)
        XCTAssertEqual(untouched?.ready, false, "Finishing the old observer must not sweep a later capture")
        XCTAssertEqual(controller.captureStatus, "learning.capture.privacyChanged")
    }

    func testShutdownFinishesPersistedCaptureWithoutImportingLateSnapshot() async throws {
        let started = expectation(description: "Snapshot in flight")
        let gate = LearningPrivacyGate<CorrectionTextSnapshot?>()
        let controller = CorrectionLearningController(snapshotReader: { _, _ in
            started.fulfill()
            return await gate.wait()
        })
        let history = try database(for: controller)
        controller.settings.correctionLearningEnabled = true
        try await controller.configure(history: history) { _, _, _ in XCTFail("Shutdown must not extract"); return [] }
        let record = try await history.save(text: "Mouth peace", rawText: nil)
        let element = AXUIElementCreateApplication(1)
        controller.receive(record, target: TextInsertionTarget(processIdentifier: 1, bundleIdentifier: "com.fixture.editor", applicationName: "Fixture"),
                           before: CorrectionTextSnapshot(element: element, text: "", selection: NSRange(location: 0, length: 0)))
        await fulfillment(of: [started], timeout: 1)
        let stored = try await history.correctionSample(id: record.id)
        var stable = try XCTUnwrap(stored)
        stable.corrected = "Mouthpiece"
        try await history.saveCorrectionSample(stable)
        let release = Task {
            await gate.release(CorrectionTextSnapshot(element: element, text: "Late transient content",
                selection: NSRange(location: 0, length: 0), hasMarkedText: true))
        }
        await controller.shutdown()
        await release.value
        let saved = try await history.correctionSample(id: record.id)
        XCTAssertEqual(saved?.ready, true)
        XCTAssertEqual(saved?.corrected, "Mouthpiece")
        XCTAssertNil(controller.errorMessage, "Normal observer cancellation is not a user-facing failure")
    }

    func testNextReceiveFinishesOnlyPreviousPersistedCapture() async throws {
        let started = expectation(description: "Old snapshot in flight")
        let gate = LearningPrivacyGate<CorrectionTextSnapshot?>()
        let controller = CorrectionLearningController(snapshotReader: { _, _ in
            started.fulfill()
            return await gate.wait()
        })
        let history = try database(for: controller)
        controller.settings.correctionLearningEnabled = true
        controller.settings.useReasoningModel = false
        try await controller.configure(history: history) { _, _, _ in XCTFail("Capture must not extract"); return [] }
        let previous = try await history.save(text: "Mouth peace", rawText: nil)
        let element = AXUIElementCreateApplication(1)
        controller.receive(previous, target: TextInsertionTarget(processIdentifier: 1, bundleIdentifier: "com.fixture.editor", applicationName: "Fixture"),
                           before: CorrectionTextSnapshot(element: element, text: "", selection: NSRange(location: 0, length: 0)))
        await fulfillment(of: [started], timeout: 1)
        let stored = try await history.correctionSample(id: previous.id)
        var stable = try XCTUnwrap(stored)
        stable.corrected = "Mouthpiece"
        try await history.saveCorrectionSample(stable)
        let next = try await history.save(text: "New dictation", rawText: nil)
        controller.receive(next, target: nil, before: nil)
        await gate.release(CorrectionTextSnapshot(element: element, text: "Late transient content",
            selection: NSRange(location: 0, length: 0), hasMarkedText: true))
        await controller.waitForTracking()
        let saved = try await history.correctionSample(id: previous.id)
        let current = try await history.correctionSample(id: next.id)
        XCTAssertEqual(saved?.ready, true)
        XCTAssertEqual(saved?.corrected, "Mouthpiece")
        XCTAssertEqual(current?.ready, true)
        XCTAssertEqual(current?.original, next.text)
        XCTAssertNil(current?.corrected)
    }

    func testAddedExclusionRejectsLateUncooperativeBatchResult() async throws {
        let started = expectation(description: "Model request started")
        let gate = LearningPrivacyGate<[LearnedTerm]>()
        let controller = CorrectionLearningController()
        let history = try database(for: controller)
        controller.settings.correctionLearningEnabled = true
        try await controller.configure(history: history) { _, _, _ in
            started.fulfill()
            return await gate.wait() // Deliberately ignores Task cancellation.
        }
        let record = try await history.save(text: "Mouth peace", rawText: nil)
        try await history.saveCorrectionSample(CorrectionSample(id: record.id, original: record.text,
            corrected: "Mouthpiece", timestamp: record.timestamp, application: "Fixture"))
        let background = try await history.save(text: "Unchanged batch context", rawText: nil)
        try await history.saveCorrectionSample(CorrectionSample(id: background.id, original: background.text,
            timestamp: background.timestamp, application: "Fixture"))
        controller.analyze(manual: true)
        await fulfillment(of: [started], timeout: 1)
        controller.settings.correctionExcludedApplications = ["com.fixture.editor"]
        await gate.release([LearnedTerm(term: "Mouthpiece", category: "product", evidence: [
            .init(sampleID: record.id, before: "Mouth peace", after: "Mouthpiece")
        ])])
        await controller.waitForAnalysis()
        let terms = try await history.learnedTerms()
        let pending = try await history.correctionSamples()
        XCTAssertTrue(terms.isEmpty)
        XCTAssertEqual(Set(pending.map(\.id)), Set([record.id, background.id]), "Revocation must not mark the in-flight cohort processed")
        XCTAssertNil(controller.lastAnalysis)
        XCTAssertFalse(controller.isAnalyzing)
    }

    func testManualReviewAllowsUnknownSourceButCannotOverrideKnownExclusion() async throws {
        let controller = CorrectionLearningController()
        let history = try database(for: controller)
        controller.settings.correctionLearningEnabled = true
        controller.settings.useReasoningModel = false
        try await controller.configure(history: history) { _, _, _ in XCTFail("Review stores a batch without making a request"); return [] }
        let known = try await history.save(text: "Known source", rawText: nil)
        var prior = CorrectionSample(id: known.id, original: known.text, timestamp: known.timestamp, application: "Fixture")
        prior.applicationBundleIdentifier = "com.fixture.excluded"
        try await history.saveCorrectionSample(prior)
        controller.settings.correctionExcludedApplications = ["com.fixture.excluded"]
        do {
            try await controller.recordCorrection(known, corrected: "Known correction")
            XCTFail("Manual review cannot override a known excluded source")
        } catch CorrectionLearningError.excludedSource {}
        let unchanged = try await history.correctionSample(id: known.id)
        XCTAssertNil(unchanged?.corrected)

        let unknown = try await history.save(text: "Unknown source", rawText: nil)
        try await controller.recordCorrection(unknown, corrected: "Reviewed correction")
        let savedReview = try await history.correctionSample(id: unknown.id)
        let reviewed = try XCTUnwrap(savedReview)
        XCTAssertNil(reviewed.applicationBundleIdentifier)
        XCTAssertEqual(reviewed.reviewedExcludedApplications, ["com.fixture.excluded"])
        XCTAssertTrue(reviewed.isEligibleForLearning(excludedApplications: ["com.fixture.excluded"]))
        XCTAssertFalse(reviewed.isEligibleForLearning(excludedApplications: ["com.fixture.excluded", "com.fixture.new"]))
        await controller.refresh()
        XCTAssertEqual(controller.summary.readyCount, 2)
        XCTAssertEqual(controller.summary.eligibleReadyCount, 1, "The controller must not count excluded records as analyzable")
    }

    private func database(for controller: CorrectionLearningController) throws -> HistoryRepository {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LearningPrivacy-\(UUID())")
        let history = try HistoryRepository(databaseURL: directory.appendingPathComponent("history.sqlite"))
        addTeardownBlock {
            await controller.shutdown()
            try await history.close()
            try FileManager.default.removeItem(at: directory)
        }
        return history
    }
}

private actor LearningPrivacyGate<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Never>?
    private var value: Value?
    private var released = false

    func wait() async -> Value {
        if released { return value! }
        return await withCheckedContinuation { continuation = $0 }
    }

    func release(_ value: Value) {
        self.value = value
        released = true
        continuation?.resume(returning: value)
        continuation = nil
    }
}
