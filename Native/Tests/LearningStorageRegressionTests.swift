import Foundation
import SQLite3
import XCTest
@testable import Mouthpiece

final class LearningStorageRegressionTests: XCTestCase {
    private func sample(_ id: Int64, original: String = "打开 Mouth peace", corrected: String? = "打开 Mouthpiece") -> CorrectionSample {
        CorrectionSample(id: id, original: original, corrected: corrected, timestamp: .now, application: "Fixture")
    }

    private func database() throws -> (HistoryRepository, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("history.db")
        let repository = try HistoryRepository(databaseURL: url)
        addTeardownBlock {
            try await repository.close()
            try FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        return (repository, url)
    }

    private func sql(_ command: String, at url: URL) throws {
        var connection: OpaquePointer?
        guard sqlite3_open(url.path, &connection) == SQLITE_OK else { throw FixtureError.sqlite }
        defer { sqlite3_close(connection) }
        guard sqlite3_exec(connection, command, nil, nil, nil) == SQLITE_OK else { throw FixtureError.sqlite }
    }

    private enum FixtureError: Error { case sqlite }

    func testReadyRowsBehindUnfinishedHeadAndDailyLimit() {
        var records = (1...51).map { sample(Int64($0)) }
        records[0].ready = false
        var settings = AppSettings()
        XCTAssertEqual(CorrectionBatch.select(records, settings: settings).map(\.id), Array(2...51).map(Int64.init))
        settings.correctionLearningSchedule = "daily"
        settings.correctionLearningBatchSize = 10
        for index in records.indices { records[index].timestamp = .now.addingTimeInterval(-172_800) }
        XCTAssertEqual(CorrectionBatch.select(records, settings: settings).count, 10)
    }

    func testEvidenceUsesAlignedChangedSpans() {
        let pairs = [
            ("Mouthpiece 与 Mouth peace", "Mouthpiece 与 Mouthpiece", "Mouth peace", "Mouthpiece"),
            ("Mouth peace 与 Mouth peace", "Mouthpiece 与 Mouth peace", "Mouth peace", "Mouthpiece"),
            ("🙂 使用 Open AI 和 GPT", "🙂 使用 OpenAI 和 GPT5", "Open AI", "OpenAI"),
            ("🙂 使用 Open AI 和 GPT", "🙂 使用 OpenAI 和 GPT5", "GPT", "GPT5"),
            ("接入千问和毛斯皮斯", "接入千问和Mouthpiece", "毛斯皮斯", "Mouthpiece"),
        ]
        for (original, corrected, before, after) in pairs {
            XCTAssertTrue(CorrectionDifference.provesReplacement(original: original, corrected: corrected,
                                                                 before: before, after: after), original)
        }
        XCTAssertFalse(CorrectionDifference.provesReplacement(original: "Alpha Beta typo", corrected: "Alpha Beta type",
                                                               before: "Alpha", after: "Beta"))
        XCTAssertFalse(CorrectionDifference.provesReplacement(original: "Alpha Beta", corrected: "AlphaBeta",
                                                               before: "Alpha", after: "Beta"), "An edit boundary cannot turn neighboring unchanged words into evidence")
        XCTAssertFalse(CorrectionDifference.provesReplacement(original: "Mouthpiece ok", corrected: "Mouthpiece done",
                                                               before: "ok", after: "Mouthpiece"))
    }

    func testPromptCropsLongContextWithoutSendingApplicationOrRevision() throws {
        let context = String(repeating: "长文", count: 3_000)
        let record = sample(1, original: context + "Mouth peace" + context, corrected: context + "Mouthpiece" + context)
        let prompt = try CorrectionBatch.prompt(samples: [record], excludedTerms: [])
        XCTAssertTrue(prompt.contains("Mouth peace"))
        XCTAssertTrue(prompt.contains("Mouthpiece"))
        XCTAssertFalse(prompt.contains(context))
        XCTAssertFalse(prompt.contains("Fixture"))
        XCTAssertFalse(prompt.contains(record.revision.uuidString))
        XCTAssertLessThan(prompt.utf8.count, 5_000)
    }

    func testSplitCohortDrainsAfterRestartBelowCountThreshold() async throws {
        let (repository, url) = try database()
        let original = String(repeating: "甲", count: 700)
        let corrected = String(repeating: "乙", count: 700)
        for _ in 0..<50 {
            let saved = try await repository.save(text: original, rawText: nil)
            try await repository.saveCorrectionSample(sample(saved.id, original: original, corrected: corrected))
        }
        let selected = try await repository.correctionBatch(settings: AppSettings(), manual: false)
        XCTAssertEqual(selected.count, 50)
        let chunk = CorrectionBatch.fittingPrefix(selected, excludedTerms: [])
        XCTAssertGreaterThan(chunk.count, 1)
        XCTAssertLessThan(chunk.count, selected.count)
        _ = try CorrectionBatch.prompt(samples: chunk, excludedTerms: [])
        let committed = try await repository.finishCorrectionBatch(chunk, terms: [])
        XCTAssertTrue(committed)
        let reopened = try HistoryRepository(databaseURL: url)
        addTeardownBlock { try await reopened.close() }
        var analyzed = chunk.count
        while true {
            let remaining = try await reopened.correctionBatch(settings: AppSettings(), manual: false)
            if remaining.isEmpty { break }
            let part = CorrectionBatch.fittingPrefix(remaining, excludedTerms: [])
            XCTAssertFalse(part.isEmpty)
            guard !part.isEmpty else { return }
            let result = try await reopened.finishCorrectionBatch(part, terms: [])
            XCTAssertTrue(result)
            analyzed += part.count
        }
        XCTAssertEqual(analyzed, 50)
        let summary = try await reopened.correctionSummary()
        XCTAssertEqual(summary.pendingCount, 0)
        XCTAssertEqual(summary.analyzedCount, 50)
    }

    func testOversizeAndCorruptRowsDoNotPoisonOtherSamples() async throws {
        let (repository, url) = try database()
        let huge = String(repeating: "甲", count: 3_000)
        let first = try await repository.save(text: huge, rawText: nil)
        let oversized = sample(first.id, original: huge, corrected: String(repeating: "乙", count: 3_000))
        try await repository.saveCorrectionSample(oversized)
        let second = try await repository.save(text: "打开 Mouth peace", rawText: nil)
        try await repository.saveCorrectionSample(sample(second.id))
        let third = try await repository.save(text: "打开 Mouth peace", rawText: nil)
        try await repository.saveCorrectionSample(sample(third.id))
        try sql("UPDATE correction_samples SET payload='not JSON' WHERE history_id=\(third.id)", at: url)
        let initial = try await repository.correctionBatch(settings: AppSettings(), manual: true)
        XCTAssertEqual(initial.map(\.id), [first.id, second.id])
        XCTAssertTrue(CorrectionBatch.fittingPrefix(initial, excludedTerms: []).isEmpty)
        try await repository.blockOversizeCorrection(oversized)
        let next = try await repository.correctionBatch(settings: AppSettings(), manual: false)
        XCTAssertEqual(next.map(\.id), [second.id])
        let summary = try await repository.correctionSummary()
        XCTAssertEqual(summary.blockedCount, 1)
        XCTAssertEqual(summary.quarantinedCount, 1)
        XCTAssertEqual(summary.readyCount, 1)
        try await repository.clearCorrectionLearning()
        let cleared = try await repository.correctionSummary()
        XCTAssertEqual(cleared, CorrectionLearningSummary())
    }

    func testDictionaryApprovalRollsBackOnWriteFailureAndCanBeDisabled() async throws {
        let (repository, url) = try database()
        let term = LearnedTerm(term: "Mouthpiece", category: "product", evidence: [])
        try await repository.saveLearnedTerm(term)
        _ = try await repository.migrateDictionaryIfNeeded(preferredTerms: ["Existing"])
        try sql("CREATE TRIGGER fail_dictionary BEFORE INSERT ON custom_dictionary BEGIN SELECT RAISE(ABORT, 'fixture failure'); END", at: url)
        do {
            _ = try await repository.updateLearnedTerms(ids: [term.id], status: "accepted")
            XCTFail("The dictionary failure must reject the entire approval")
        } catch { }
        let failedTerm = try await repository.learnedTerm(id: term.id)
        let failedDictionary = try await repository.dictionary()
        XCTAssertEqual(failedTerm?.status, "pending")
        XCTAssertEqual(failedDictionary, ["Existing"])
        try sql("DROP TRIGGER fail_dictionary", at: url)
        let accepted = try await repository.updateLearnedTerms(ids: [term.id], status: "accepted")
        XCTAssertEqual(accepted, ["Existing", "Mouthpiece"])
        let disabled = try await repository.updateLearnedTerms(ids: [term.id], status: "disabled")
        XCTAssertEqual(disabled, ["Existing"])
        let status = try await repository.learnedTerm(id: term.id)
        XCTAssertEqual(status?.status, "disabled")
        let enabled = try await repository.updateLearnedTerms(ids: [term.id], status: "accepted")
        XCTAssertEqual(enabled, accepted)
        let canonical = try await repository.migrateDictionaryIfNeeded(preferredTerms: ["Stale preferences"])
        XCTAssertEqual(canonical, accepted)
    }

    func testRecoverInterruptedCaptureAndRejectDeletedOrPartialHistory() async throws {
        let (repository, _) = try database()
        let saved = try await repository.save(text: "打开 Mouth peace", rawText: nil)
        var pending = sample(saved.id)
        pending.ready = false
        try await repository.saveCorrectionSample(pending)
        try await repository.recoverCorrectionSessions()
        let recovered = try await repository.correctionSample(id: saved.id)
        XCTAssertEqual(recovered?.ready, true)
        XCTAssertEqual(recovered?.captureOutcome, "interrupted")
        XCTAssertNotEqual(recovered?.revision, pending.revision)
        try await repository.delete(id: saved.id)
        do {
            try await repository.saveCorrectionSample(pending)
            XCTFail("Deleted history must be an explicit failed save")
        } catch CorrectionLearningError.historyMissing { }
        let partial = try await repository.save(text: "打开 Mouth peace", rawText: "raw fragment", completion: "partial")
        let recent = try await repository.recent()
        XCTAssertEqual(recent.first?.completion, "partial")
        do {
            try await repository.saveCorrectionSample(sample(partial.id))
            XCTFail("Incomplete provider output cannot become correction evidence")
        } catch CorrectionLearningError.invalidCorrection { }
        try await repository.delete(id: partial.id)
        try await repository.restore(partial)
        let searched = try await repository.search(query: "raw fragment")
        XCTAssertEqual(searched.first?.completion, "partial")
    }

    func testDisablingAnApprovalKeepsAnIndependentManualWord() async throws {
        let (repository, _) = try database()
        let term = LearnedTerm(term: "Mouthpiece", category: "product", evidence: [])
        try await repository.saveLearnedTerm(term)
        try await repository.replaceDictionary(["Mouthpiece"])
        _ = try await repository.updateLearnedTerms(ids: [term.id], status: "accepted")
        let accepted = try await repository.learnedTerm(id: term.id)
        XCTAssertEqual(accepted?.dictionaryOwned, false)
        let dictionary = try await repository.updateLearnedTerms(ids: [term.id], status: "disabled")
        XCTAssertEqual(dictionary, ["Mouthpiece"])
    }

    func testRenamingAcceptedTermMergesEvidenceAndRetainsManualOwnership() async throws {
        let (repository, _) = try database()
        let first = LearnedTerm(term: "Mouthpiece", category: "product", evidence: [.init(sampleID: 1, before: "mouth peace", after: "Mouthpiece")])
        let target = LearnedTerm(term: "MouthPiece", category: "product", evidence: [.init(sampleID: 2, before: "mouth peace", after: "MouthPiece")])
        try await repository.saveLearnedTerm(first)
        _ = try await repository.updateLearnedTerms(ids: [first.id], status: "accepted", spelling: "MOUTHPIECE")
        let casing = try await repository.learnedTerm(id: first.id)
        XCTAssertEqual(casing?.term, "MOUTHPIECE")
        let renamed = LearnedTerm(term: "MouthpieceApp", category: "product", evidence: target.evidence)
        try await repository.saveLearnedTerm(renamed)
        try await repository.replaceDictionary(["MOUTHPIECE", "MouthpieceApp"])
        _ = try await repository.updateLearnedTerms(ids: [first.id], status: "accepted", spelling: "MouthpieceApp")
        let merged = try await repository.learnedTerm(id: renamed.id)
        XCTAssertEqual(Set(merged?.evidence.map(\.sampleID) ?? []), [1, 2])
        XCTAssertEqual(merged?.dictionaryOwned, false)
        let words = try await repository.updateLearnedTerms(ids: [renamed.id], status: "disabled")
        XCTAssertEqual(words, ["MouthpieceApp"])
    }

    func testBackupIncludesCommittedWALAndRefusesOverwrite() async throws {
        let (repository, url) = try database()
        _ = try await repository.save(text: "WAL fixture", rawText: nil)
        let output = url.deletingLastPathComponent().appendingPathComponent("export.sqlite")
        try await repository.exportBackup(to: output)
        let copy = try HistoryRepository(databaseURL: output)
        addTeardownBlock { try await copy.close() }
        let records = try await copy.recent()
        XCTAssertEqual(records.map(\.text), ["WAL fixture"])
        let bytes = try Data(contentsOf: output)
        do {
            try await repository.exportBackup(to: output)
            XCTFail("Exports must never overwrite an existing path")
        } catch { }
        XCTAssertEqual(try Data(contentsOf: output), bytes)
        let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testLegacyMigrationPreservesReadinessAndIsRestartSafe() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("legacy.db")
        var unfinished = sample(1)
        unfinished.ready = false
        let encoded = String(decoding: try JSONEncoder().encode(unfinished), as: UTF8.self).replacingOccurrences(of: "'", with: "''")
        try sql("""
            CREATE TABLE transcriptions (id INTEGER PRIMARY KEY, text TEXT NOT NULL, raw_text TEXT, timestamp TEXT);
            INSERT INTO transcriptions VALUES (1, '打开 Mouth peace', NULL, '2026-12-01 12:00:00');
            CREATE TABLE correction_samples (history_id INTEGER PRIMARY KEY REFERENCES transcriptions(id) ON DELETE CASCADE, payload TEXT NOT NULL, processed INTEGER NOT NULL DEFAULT 0);
            INSERT INTO correction_samples VALUES (1, '\(encoded)', 0);
            CREATE TABLE learned_terms (term_key TEXT PRIMARY KEY, payload TEXT NOT NULL);
            INSERT INTO learned_terms VALUES ('broken', 'not json');
            """, at: url)
        let migrated = try HistoryRepository(databaseURL: url)
        addTeardownBlock {
            try await migrated.close()
            try FileManager.default.removeItem(at: directory)
        }
        let sampleAfterMigration = try await migrated.correctionSample(id: 1)
        XCTAssertEqual(sampleAfterMigration?.ready, false)
        let reopened = try HistoryRepository(databaseURL: url)
        addTeardownBlock { try await reopened.close() }
        let summary = try await reopened.correctionSummary()
        XCTAssertEqual(summary.readyCount, 0)
        XCTAssertEqual(summary.quarantinedCount, 1)
        let history = try await reopened.recent()
        XCTAssertEqual(history.first?.completion, "complete")
    }

    func testTermPaginationAndCorruptionIsolation() async throws {
        let (repository, url) = try database()
        for index in 0..<12 {
            try await repository.saveLearnedTerm(LearnedTerm(term: String(format: "Term%02d", index), category: "product", evidence: []))
        }
        try sql("UPDATE learned_terms SET payload='broken' WHERE term_key='term00'", at: url)
        let single = try await repository.learnedTerm(id: "term00")
        XCTAssertNil(single)
        let page = try await repository.learnedTerms(status: "pending", limit: 4, offset: 4)
        XCTAssertEqual(page.map(\.term), ["Term05", "Term06", "Term07", "Term08"])
        let summary = try await repository.correctionSummary()
        XCTAssertEqual(summary.quarantinedCount, 1)
    }

    func testClearRejectsLateCaptureWritesFromPreviousEpoch() async throws {
        let (repository, _) = try database()
        let record = try await repository.save(text: "打开 Mouth peace", rawText: nil)
        let epoch = await repository.correctionEpoch()
        try await repository.clearCorrectionLearning()
        do {
            try await repository.saveCorrectionSample(sample(record.id), expectedEpoch: epoch)
            XCTFail("A capture from before clear must not recreate learning data")
        } catch is CancellationError { }
        let afterLateWrite = try await repository.correctionSummary()
        XCTAssertEqual(afterLateWrite.observedCount, 0)
        let current = await repository.correctionEpoch()
        try await repository.saveCorrectionSample(sample(record.id), expectedEpoch: current)
        let afterFreshWrite = try await repository.correctionSummary()
        XCTAssertEqual(afterFreshWrite.observedCount, 1)
    }

    func testDailySelectionFiltersBeforeApplyingTheSQLLimit() async throws {
        let (repository, _) = try database()
        for _ in 0..<101 {
            let record = try await repository.save(text: "打开 Mouth peace", rawText: nil)
            try await repository.saveCorrectionSample(sample(record.id))
        }
        let old = TranscriptionRecord(id: 500, text: "打开 Mouth peace", rawText: nil, timestamp: .now.addingTimeInterval(-172_800))
        try await repository.restore(old)
        var corrected = sample(old.id)
        corrected.timestamp = old.timestamp
        try await repository.saveCorrectionSample(corrected)
        var settings = AppSettings()
        settings.correctionLearningSchedule = "daily"
        let selected = try await repository.correctionBatch(settings: settings, manual: false)
        XCTAssertEqual(selected.map(\.id), [old.id])
    }

    func testCloseIsIdempotentAndRejectsFurtherDatabaseUse() async throws {
        let (repository, url) = try database()
        _ = try await repository.save(text: "committed before close", rawText: nil)
        try await repository.close()
        try await repository.close()
        do {
            _ = try await repository.recent()
            XCTFail("A closed connection must reject reads explicitly")
        } catch HistoryRepositoryError.closed { }
        do {
            _ = try await repository.save(text: "late write", rawText: nil)
            XCTFail("A closed connection must reject writes explicitly")
        } catch HistoryRepositoryError.closed { }
        let destination = url.deletingLastPathComponent().appendingPathComponent("closed-export.sqlite")
        do {
            try await repository.exportBackup(to: destination)
            XCTFail("A closed connection must reject export before creating a file")
        } catch HistoryRepositoryError.closed { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let reopened = try HistoryRepository(databaseURL: url)
        addTeardownBlock { try await reopened.close() }
        let rows = try await reopened.recent()
        XCTAssertEqual(rows.map(\.text), ["committed before close"])
    }
}
