import Foundation
import SQLite3
import XCTest
@testable import Mouthpiece

final class LearningRetryPersistenceTests: XCTestCase {
    private func fixture() async throws -> (HistoryRepository, URL, LearningRetryState) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("history.db")
        let history = try HistoryRepository(databaseURL: url)
        addTeardownBlock {
            try await history.close()
            try FileManager.default.removeItem(at: directory)
        }
        var samples: [CorrectionSample] = []
        for _ in 0..<2 {
            let record = try await history.save(text: "synthetic correction", rawText: nil)
            let sample = CorrectionSample(id: record.id, original: record.text, corrected: "SyntheticCorrection",
                                          timestamp: .now, application: "Fixture")
            try await history.saveCorrectionSample(sample)
            samples.append(sample)
        }
        return (history, url, .nextAttempt(batch: samples, configuration: String(repeating: "a", count: 64),
                                          previous: nil, now: Date(timeIntervalSince1970: 100)))
    }

    private func sql(_ command: String, at url: URL) throws {
        var connection: OpaquePointer?
        guard sqlite3_open(url.path, &connection) == SQLITE_OK else { throw HistoryRepositoryError.closed }
        defer { sqlite3_close(connection) }
        guard sqlite3_exec(connection, command, nil, nil, nil) == SQLITE_OK else { throw HistoryRepositoryError.closed }
    }

    func testBudgetPersistsAcrossReopenAndRejectsStaleRevision() async throws {
        let (history, url, state) = try await fixture()
        let epoch = await history.correctionEpoch()
        try await history.saveLearningRetryState(state, expectedEpoch: epoch, canSave: { true })
        let reopened = try HistoryRepository(databaseURL: url)
        let stored = try await reopened.learningRetryState()
        XCTAssertEqual(stored, state)
        try await reopened.close()
        var stale = state
        stale.samples[0] = .init(id: state.samples[0].id, revision: UUID())
        do {
            try await history.saveLearningRetryState(stale, expectedEpoch: epoch, canSave: { true })
            XCTFail("A stale analysis cannot reserve another attempt")
        } catch is CancellationError { }
        let unchanged = try await history.learningRetryState()
        XCTAssertEqual(unchanged, state)
    }

    func testPermitAndEpochPreventLateBudgetWrites() async throws {
        let (history, _, state) = try await fixture()
        let epoch = await history.correctionEpoch()
        do {
            try await history.saveLearningRetryState(state, expectedEpoch: epoch, canSave: { false })
            XCTFail("Revoked permission must reject persistence")
        } catch is CancellationError { }
        try await history.clearCorrectionLearning()
        do {
            try await history.saveLearningRetryState(state, expectedEpoch: epoch, canSave: { true })
            XCTFail("Clear learning must invalidate an older attempt")
        } catch is CancellationError { }
        let empty = try await history.learningRetryState()
        XCTAssertNil(empty)
    }

    func testDeletingEvidenceClearsBudgetButUnrelatedDeletionDoesNot() async throws {
        let (history, _, state) = try await fixture()
        let epoch = await history.correctionEpoch()
        try await history.saveLearningRetryState(state, expectedEpoch: epoch, canSave: { true })
        let unrelated = try await history.save(text: "unrelated", rawText: nil)
        try await history.delete(id: unrelated.id)
        let retained = try await history.learningRetryState()
        XCTAssertEqual(retained, state)
        try await history.delete(id: state.samples[0].id)
        let cleared = try await history.learningRetryState()
        XCTAssertNil(cleared)
    }

    func testSuccessfulBatchAtomicallyClearsItsBudget() async throws {
        let (history, _, state) = try await fixture()
        let epoch = await history.correctionEpoch()
        try await history.saveLearningRetryState(state, expectedEpoch: epoch, canSave: { true })
        let batch = try await history.correctionBatch(settings: AppSettings(), manual: true)
        let completed = try await history.finishCorrectionBatch(batch, terms: [])
        XCTAssertTrue(completed)
        let cleared = try await history.learningRetryState()
        XCTAssertNil(cleared)
    }

    func testUnreadableMetadataFailsExplicitlyAndHistoryClearCanRemoveIt() async throws {
        let (history, url, _) = try await fixture()
        try sql("INSERT INTO app_metadata(key,value) VALUES ('learning_retry_state','{broken')", at: url)
        for _ in 0..<2 {
            do {
                _ = try await history.learningRetryState()
                XCTFail("Corrupt retry metadata must not become a fresh empty budget")
            } catch is HistoryRepositoryError { }
        }
        try await history.clear()
        let cleared = try await history.learningRetryState()
        XCTAssertNil(cleared)
    }

    func testHistoryDeletionRevokesEpochEvenIfRetryCleanupFails() async throws {
        let (history, url, state) = try await fixture()
        let epoch = await history.correctionEpoch()
        try await history.saveLearningRetryState(state, expectedEpoch: epoch, canSave: { true })
        try sql("CREATE TRIGGER reject_retry_cleanup BEFORE DELETE ON app_metadata WHEN OLD.key='learning_retry_state' BEGIN SELECT RAISE(ABORT, 'fixture'); END", at: url)
        do {
            try await history.clear()
            XCTFail("The fixture must report the metadata cleanup failure")
        } catch is HistoryRepositoryError { }
        let records = try await history.recent()
        let currentEpoch = await history.correctionEpoch()
        XCTAssertTrue(records.isEmpty)
        XCTAssertNotEqual(currentEpoch, epoch, "Once history is gone, no later failure may keep its old learning permission alive")
        do {
            try await history.saveLearningRetryState(state, expectedEpoch: epoch, canSave: { true })
            XCTFail("The old analysis must remain invalidated")
        } catch is CancellationError { }
        try sql("DROP TRIGGER reject_retry_cleanup", at: url)
    }
}
