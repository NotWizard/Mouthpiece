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
        var record = sample(1, original: context + "Mouth peace" + context, corrected: context + "Mouthpiece" + context)
        record.applicationBundleIdentifier = "com.synthetic.local-source"
        record.reviewedExcludedApplications = ["com.synthetic.local-exclusion"]
        let background = sample(2, original: "SYNTHETIC unchanged background", corrected: nil)
        let prompt = try CorrectionBatch.prompt(samples: [record, background], excludedTerms: [])
        XCTAssertTrue(prompt.contains("Mouth peace"))
        XCTAssertTrue(prompt.contains("Mouthpiece"))
        XCTAssertFalse(prompt.contains(context))
        XCTAssertFalse(prompt.contains("Fixture"))
        XCTAssertFalse(prompt.contains("com.synthetic.local-source"))
        XCTAssertFalse(prompt.contains("com.synthetic.local-exclusion"))
        XCTAssertFalse(prompt.contains(record.revision.uuidString))
        XCTAssertLessThan(prompt.utf8.count, 5_000)
    }

    func testLegacyLearningSourcesRequireReviewForTheCurrentExclusionPolicy() throws {
        let encoded = try JSONEncoder().encode(sample(1))
        let legacy = try JSONDecoder().decode(CorrectionSample.self, from: encoded)
        XCTAssertNil(legacy.applicationBundleIdentifier)
        XCTAssertNil(legacy.reviewedExcludedApplications)
        XCTAssertTrue(legacy.isEligibleForLearning(excludedApplications: []))
        XCTAssertFalse(legacy.isEligibleForLearning(excludedApplications: ["com.synthetic.excluded"]))
        var reviewed = legacy
        reviewed.reviewedExcludedApplications = CorrectionSample.normalizedExcludedApplications([" COM.SYNTHETIC.EXCLUDED ", "com.synthetic.excluded", ""])
        XCTAssertEqual(reviewed.reviewedExcludedApplications, ["com.synthetic.excluded"])
        XCTAssertTrue(reviewed.isEligibleForLearning(excludedApplications: ["com.synthetic.excluded"]))
        XCTAssertFalse(reviewed.isEligibleForLearning(excludedApplications: ["com.synthetic.excluded", "com.synthetic.new-exclusion"]))
        reviewed.applicationBundleIdentifier = "COM.SYNTHETIC.EXCLUDED"
        XCTAssertFalse(reviewed.isEligibleForLearning(excludedApplications: ["com.synthetic.excluded"]))
        reviewed.applicationBundleIdentifier = "com.synthetic.other"
        reviewed.application = "Blocked Display Name"
        XCTAssertFalse(reviewed.isEligibleForLearning(excludedApplications: [" blocked display name "]))
    }

    func testNewExclusionsFilterReservedSamplesAndKeepApprovedWords() async throws {
        let (repository, _) = try database()
        var samples: [CorrectionSample] = []
        for index in 0..<3 {
            let record = try await repository.save(text: "SYNTHETIC policy source \(index)", rawText: nil)
            var correction = sample(record.id, original: record.text, corrected: record.text + " corrected")
            correction.applicationBundleIdentifier = "com.synthetic.source\(index)"
            correction.application = "Synthetic App \(index)"
            try await repository.saveCorrectionSample(correction)
            samples.append(correction)
        }
        let reserved = try await repository.correctionBatch(settings: AppSettings(), manual: true)
        XCTAssertEqual(reserved.map(\.id), samples.map(\.id))
        let term = LearnedTerm(term: "Approved Synthetic", category: "product", evidence: [])
        try await repository.saveLearnedTerm(term)
        let words = try await repository.updateLearnedTerms(ids: [term.id], status: "accepted")
        var settings = AppSettings()
        settings.correctionExcludedApplications = ["COM.SYNTHETIC.SOURCE0", "synthetic app 1"]
        let filtered = try await repository.correctionBatch(settings: settings, manual: true)
        XCTAssertEqual(filtered.map(\.id), [samples[2].id])
        let stored = try await repository.correctionSamples(pendingOnly: false)
        XCTAssertEqual(stored.count, 3, "Excluded evidence stays local")
        let approved = try await repository.learnedTerm(id: term.id)
        XCTAssertEqual(approved?.status, "accepted")
        let retainedWords = try await repository.dictionary()
        XCTAssertEqual(retainedWords, words)

        let record = try await repository.save(text: "SYNTHETIC additional context", rawText: nil)
        var context = sample(record.id, original: record.text, corrected: nil)
        context.applicationBundleIdentifier = "com.synthetic.allowed"
        try await repository.saveCorrectionSample(context)
        let replenished = try await repository.correctionBatch(settings: settings, manual: false)
        XCTAssertEqual(replenished.map(\.id), [samples[2].id, context.id], "A reserved singleton must acquire new eligible context")
    }

    func testManualReviewOfUnknownSourceExpiresAfterExclusionChange() async throws {
        let (repository, _) = try database()
        let record = try await repository.save(text: "SYNTHETIC legacy source", rawText: nil)
        var correction = sample(record.id, original: record.text, corrected: record.text + " corrected")
        try await repository.saveCorrectionSample(correction)
        var settings = AppSettings()
        settings.correctionExcludedApplications = ["com.synthetic.excluded"]
        let initial = try await repository.correctionBatch(settings: settings, manual: true)
        XCTAssertTrue(initial.isEmpty)
        correction.source = "manual"
        correction.reviewedExcludedApplications = CorrectionSample.normalizedExcludedApplications(settings.correctionExcludedApplications)
        try await repository.saveCorrectionSample(correction)
        let reviewed = try await repository.correctionBatch(settings: settings, manual: true)
        XCTAssertEqual(reviewed.map(\.id), [record.id])
        settings.correctionExcludedApplications.append("com.synthetic.additional")
        let tightened = try await repository.correctionBatch(settings: settings, manual: true)
        XCTAssertTrue(tightened.isEmpty, "A reserved cohort must not bypass the current exclusion policy")
        let retained = try await repository.correctionSample(id: record.id)
        XCTAssertEqual(retained?.reviewedExcludedApplications, ["com.synthetic.excluded"])
        correction.reviewedExcludedApplications = CorrectionSample.normalizedExcludedApplications(settings.correctionExcludedApplications)
        correction.revision = UUID()
        try await repository.saveCorrectionSample(correction)
        let reviewedAgain = try await repository.correctionBatch(settings: settings, manual: true)
        XCTAssertEqual(reviewedAgain.map(\.id), [record.id])
    }

    func testEligibleLearningRowsBeyondExcludedAndCorruptHeadAreSelected() async throws {
        let (repository, url) = try database()
        for id in 1...110 {
            let record = TranscriptionRecord(id: Int64(id), text: "SYNTHETIC page \(id)", rawText: nil,
                                             timestamp: .now.addingTimeInterval(-172_800))
            try await repository.restore(record)
            var correction = sample(record.id, original: record.text, corrected: record.text + " corrected")
            correction.timestamp = record.timestamp
            correction.applicationBundleIdentifier = id <= 100 ? "com.synthetic.excluded" : "com.synthetic.allowed"
            try await repository.saveCorrectionSample(correction)
        }
        try sql("UPDATE correction_samples SET payload='SYNTHETIC corrupt head' WHERE history_id=1", at: url)
        var settings = AppSettings()
        settings.correctionLearningBatchSize = 10
        settings.correctionExcludedApplications = ["com.synthetic.excluded"]
        let selected = try await repository.correctionBatch(settings: settings, manual: false)
        XCTAssertEqual(selected.map(\.id), Array(101...110).map(Int64.init))
        let summary = try await repository.correctionSummary()
        XCTAssertEqual(summary.observedCount, 110)
        XCTAssertEqual(summary.quarantinedCount, 1)
    }

    func testCancelledLearningSavesAndBatchCommitsDoNotWrite() async throws {
        let (repository, _) = try database()
        let record = try await repository.save(text: "SYNTHETIC cancelled learning", rawText: nil)
        let correction = sample(record.id, original: record.text, corrected: record.text + " corrected")
        let save = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await repository.saveCorrectionSample(correction)
        }
        do {
            try await save.value
            XCTFail("Cancelled queued samples must not be saved")
        } catch is CancellationError {}
        let absent = try await repository.correctionSample(id: record.id)
        XCTAssertNil(absent)
        try await repository.saveCorrectionSample(correction)
        let commit = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await repository.finishCorrectionBatch([correction], terms: [
                LearnedTerm(term: "SYNTHETIC candidate", category: "product", evidence: []),
            ])
        }
        do {
            _ = try await commit.value
            XCTFail("Cancelled queued batches must not commit")
        } catch is CancellationError {}
        let pending = try await repository.correctionSamples()
        XCTAssertEqual(pending.map(\.id), [record.id])
        let terms = try await repository.learnedTerms()
        XCTAssertTrue(terms.isEmpty)
    }

    func testFinishingOneCapturePreservesStoredTextAndLeavesOtherCapturesPending() async throws {
        let (repository, _) = try database()
        let first = try await repository.save(text: "SYNTHETIC first capture", rawText: nil)
        let second = try await repository.save(text: "SYNTHETIC second capture", rawText: nil)
        var stable = sample(first.id, original: first.text, corrected: "SYNTHETIC settled correction")
        stable.ready = false
        stable.captureOutcome = "tracking"
        stable.applicationBundleIdentifier = "com.synthetic.excluded"
        stable.reviewedExcludedApplications = ["com.synthetic.excluded"]
        var other = sample(second.id, original: second.text, corrected: nil)
        other.ready = false
        try await repository.saveCorrectionSample(stable)
        try await repository.saveCorrectionSample(other)
        let epoch = await repository.correctionEpoch()
        let ownedFinish = Task { try await repository.finishCorrectionCapture(id: first.id, expectedEpoch: epoch) }
        let changed = try await ownedFinish.value
        XCTAssertTrue(changed)
        let finished = try await repository.correctionSample(id: first.id)
        XCTAssertEqual(finished?.original, stable.original)
        XCTAssertEqual(finished?.corrected, stable.corrected)
        XCTAssertEqual(finished?.applicationBundleIdentifier, stable.applicationBundleIdentifier)
        XCTAssertEqual(finished?.reviewedExcludedApplications, stable.reviewedExcludedApplications)
        XCTAssertEqual(finished?.ready, true)
        XCTAssertEqual(finished?.captureOutcome, "finished")
        XCTAssertNotEqual(finished?.revision, stable.revision)
        let untouched = try await repository.correctionSample(id: second.id)
        XCTAssertEqual(untouched, other)
        let repeated = try await repository.finishCorrectionCapture(id: first.id, expectedEpoch: epoch, outcome: "interrupted")
        XCTAssertFalse(repeated)
        let afterRepeat = try await repository.correctionSample(id: first.id)
        XCTAssertEqual(afterRepeat, finished)
        let excluded = try await repository.correctionSummary(excludedApplications: ["com.synthetic.excluded"])
        XCTAssertEqual(excluded.eligibleReadyCount, 0, "Finishing must not approve an excluded source")
    }

    func testFinishingCaptureCannotCreateRowsOrReuseAnOldStorageEpoch() async throws {
        let (repository, url) = try database()
        let epoch = await repository.correctionEpoch()
        let absent = try await repository.finishCorrectionCapture(id: 99, expectedEpoch: epoch)
        XCTAssertFalse(absent)
        let record = try await repository.save(text: "SYNTHETIC epoch capture", rawText: nil)
        var pending = sample(record.id, original: record.text, corrected: record.text + " corrected")
        pending.ready = false
        try await repository.saveCorrectionSample(pending)
        let wrongEpoch = try await repository.finishCorrectionCapture(id: record.id, expectedEpoch: UUID())
        XCTAssertFalse(wrongEpoch)
        try await repository.clearCorrectionLearning()
        let currentEpoch = await repository.correctionEpoch()
        try await repository.saveCorrectionSample(pending, expectedEpoch: currentEpoch)
        let staleOwner = try await repository.finishCorrectionCapture(id: record.id, expectedEpoch: epoch)
        XCTAssertFalse(staleOwner)
        let current = try await repository.correctionSample(id: record.id)
        XCTAssertEqual(current, pending)
        try sql("UPDATE correction_samples SET quarantined=1 WHERE history_id=\(record.id)", at: url)
        let quarantined = try await repository.finishCorrectionCapture(id: record.id, expectedEpoch: currentEpoch)
        XCTAssertFalse(quarantined)
        XCTAssertEqual(try integerQuery("SELECT ready FROM correction_samples WHERE history_id=\(record.id)", at: url), 0)
        try await repository.delete(id: record.id)
        let deleted = try await repository.finishCorrectionCapture(id: record.id, expectedEpoch: currentEpoch)
        XCTAssertFalse(deleted)
        let summary = try await repository.correctionSummary()
        XCTAssertEqual(summary.observedCount, 0)
    }

    func testCancelledCaptureFinishLeavesStoredSamplePending() async throws {
        let (repository, _) = try database()
        let record = try await repository.save(text: "SYNTHETIC cancelled finish", rawText: nil)
        var pending = sample(record.id, original: record.text, corrected: record.text + " corrected")
        pending.ready = false
        try await repository.saveCorrectionSample(pending)
        let epoch = await repository.correctionEpoch()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await repository.finishCorrectionCapture(id: record.id, expectedEpoch: epoch)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Capture cleanup must run in its own non-cancelled owner task")
        } catch is CancellationError {}
        let retained = try await repository.correctionSample(id: record.id)
        XCTAssertEqual(retained, pending)
    }

    func testEligibleReadySummaryMatchesSwiftPolicyAndUpdatesWithSavedSources() async throws {
        let (repository, url) = try database()
        let sources: [(String, String?, [String]?)] = [
            ("\tE\u{301}DITOR\n", " com.synthetic.editor ", nil),
            ("Other", "COM.SYNTHETIC.BLOCKED", nil),
            ("Unknown", nil, nil),
            ("Reviewed", nil, ["\tCOM.SYNTHETIC.BLOCKED\n"]),
            ("Unicode review", " \n", [" E\u{301}DITOR "]),
        ]
        var corrections: [CorrectionSample] = []
        for (index, source) in sources.enumerated() {
            let record = try await repository.save(text: "SYNTHETIC summary source \(index)", rawText: nil)
            var correction = sample(record.id, original: record.text, corrected: record.text + " corrected")
            correction.application = source.0
            correction.applicationBundleIdentifier = source.1
            correction.reviewedExcludedApplications = source.2
            try await repository.saveCorrectionSample(correction)
            corrections.append(correction)
        }
        for exclusions in [[], ["com.synthetic.blocked"], ["éditor"], ["com.synthetic.blocked", "ÉDITOR"],
                           ["\tCOM.SYNTHETIC.BLOCKED\n", "com.synthetic.blocked"]] {
            let summary = try await repository.correctionSummary(excludedApplications: exclusions)
            XCTAssertEqual(summary.readyCount, corrections.count)
            XCTAssertEqual(summary.pendingCount, corrections.count)
            XCTAssertEqual(summary.eligibleReadyCount, corrections.filter { $0.isEligibleForLearning(excludedApplications: exclusions) }.count)
        }
        corrections[0].application = "Updated source"
        corrections[0].applicationBundleIdentifier = nil
        corrections[0].reviewedExcludedApplications = ["com.synthetic.blocked"]
        try await repository.saveCorrectionSample(corrections[0])
        corrections[3].reviewedExcludedApplications = nil
        try await repository.saveCorrectionSample(corrections[3])
        let updated = try await repository.correctionSummary(excludedApplications: ["com.synthetic.blocked"])
        XCTAssertEqual(updated.eligibleReadyCount, corrections.filter { $0.isEligibleForLearning(excludedApplications: ["com.synthetic.blocked"]) }.count)
        XCTAssertEqual(try integerQuery("SELECT COUNT(*) FROM correction_samples WHERE cohort IS NOT NULL OR processed!=0", at: url), 0,
                       "Reading eligibility must not reserve or process a cohort")
    }

    func testLearningSourceMetadataMigrationPreservesLegacyDataAndRunsOnce() async throws {
        for version in 0...2 {
            let (url, corrections) = try legacySourceDatabase(version: version)
            let repository = try HistoryRepository(databaseURL: url)
            addTeardownBlock { try await repository.close() }
            XCTAssertEqual(try integerQuery("PRAGMA user_version", at: url), 3)
            let stored = try await repository.correctionSamples(pendingOnly: false)
            XCTAssertEqual(stored, corrections)
            let summary = try await repository.correctionSummary(excludedApplications: ["com.synthetic.blocked"])
            XCTAssertEqual(summary.readyCount, 3)
            XCTAssertEqual(summary.eligibleReadyCount, 2)
            XCTAssertEqual(summary.quarantinedCount, 1)
            let words = try await repository.dictionary()
            XCTAssertEqual(words, ["Manual Synthetic", "Approved Synthetic"])
            let approved = try await repository.learnedTerm(id: "approved synthetic")
            XCTAssertEqual(approved?.status, "accepted")
            XCTAssertEqual(approved?.dictionaryOwned, false)
            XCTAssertEqual(try integerQuery("SELECT COUNT(*) FROM correction_samples WHERE cohort='synthetic-reserved'", at: url), 3)
            try sql("CREATE TRIGGER reject_repeat_source_migration BEFORE UPDATE OF source_name ON correction_samples BEGIN SELECT RAISE(ABORT, 'synthetic repeated migration'); END", at: url)
            try await repository.close()
            let reopened = try HistoryRepository(databaseURL: url)
            addTeardownBlock { try await reopened.close() }
            let afterRestart = try await reopened.correctionSummary(excludedApplications: ["com.synthetic.blocked"])
            XCTAssertEqual(afterRestart, summary)
        }
    }

    func testLearningSourceMigrationFailureRollsBackVersionAndColumns() async throws {
        let (url, corrections) = try legacySourceDatabase(version: 2)
        try sql("CREATE TRIGGER reject_source_migration BEFORE UPDATE ON correction_samples BEGIN SELECT RAISE(ABORT, 'synthetic migration failure'); END", at: url)
        do {
            let unexpected = try HistoryRepository(databaseURL: url)
            try await unexpected.close()
            XCTFail("A source backfill failure must abort migration")
        } catch is HistoryRepositoryError {}
        XCTAssertEqual(try integerQuery("PRAGMA user_version", at: url), 2)
        XCTAssertEqual(try integerQuery("SELECT COUNT(*) FROM pragma_table_info('correction_samples') WHERE name IN ('source_name','source_bundle','reviewed_exclusions')", at: url), 0)
        XCTAssertEqual(try integerQuery("SELECT COUNT(*) FROM correction_samples WHERE quarantined!=0", at: url), 0)
        try sql("DROP TRIGGER reject_source_migration", at: url)
        let repository = try HistoryRepository(databaseURL: url)
        addTeardownBlock { try await repository.close() }
        let stored = try await repository.correctionSamples(pendingOnly: false)
        XCTAssertEqual(stored, corrections)
    }

    func testHistoryDatesMatchLegacyParserAcrossSearchAndPagination() async throws {
        let (history, url) = try database()
        let values: [String?] = [
            "2024-02-29 23:59:59", "2024-02-29 23:59:59", "1970-01-01 00:00:00", "1969-12-31 23:59:59",
            "2023-02-29 12:00:00", "2023-04-31 12:00:00", "2026-01-01 24:00:00", "2026-01-01 00:00:00.100",
            "2026-03-08 02:30:00", "2026-11-01 01:30:00", "2026-01-01 00:00:00+08:00", "invalid", "", nil,
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        for (i, value) in values.enumerated() {
            let literal = value.map { "'\($0)'" } ?? "NULL"
            try sql("INSERT INTO transcriptions (text, timestamp) VALUES ('fixture \(i)', \(literal))", at: url)
        }
        let records = try await history.recent()
        XCTAssertEqual(records.count, values.count)
        for row in records {
            let value = values[Int(row.id) - 1] ?? ""
            XCTAssertEqual(row.timestamp, formatter.date(from: value) ?? .distantPast, value)
        }
        XCTAssertEqual(records.filter { $0.id <= 2 }.map(\.id), [2, 1])
        for offset in stride(from: 0, to: values.count, by: 3) {
            let page = try await history.search(query: "fixture", limit: 3, offset: offset)
            XCTAssertEqual(page, Array(records.dropFirst(offset).prefix(3)))
        }
    }

    func testVersionFourHistorySurvivesRollbackAndKeepsBatchLearning() async throws {
        let (repository, url) = try database()
        let record = try await repository.save(text: "打开 Mouth peace", rawText: nil)
        try await repository.saveCorrectionSample(sample(record.id))
        try await repository.addDictionaryWord("Mouthpiece")
        try await repository.close()
        try sql("PRAGMA user_version=4", at: url)
        let reopened = try HistoryRepository(databaseURL: url)
        let records = try await reopened.recent()
        let words = try await reopened.dictionary()
        let samples = try await reopened.correctionSamples(pendingOnly: false)
        XCTAssertEqual(records, [record])
        XCTAssertEqual(words, ["Mouthpiece"])
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.first?.corrected, "打开 Mouthpiece")
        XCTAssertEqual(try integerQuery("PRAGMA user_version", at: url), 4)
        _ = try await reopened.save(text: "still writable", rawText: nil)
        try await reopened.close()
    }

    func testNewerHistoryVersionIsRejectedWithoutChangingDatabase() async throws {
        let (repository, url) = try database()
        try await repository.close()
        try sql("PRAGMA user_version=5", at: url)
        let original = try Data(contentsOf: url)
        do {
            let unexpected = try HistoryRepository(databaseURL: url)
            try await unexpected.close()
            XCTFail("A newer database format must be rejected")
        } catch HistoryRepositoryError.sqlite(let message) {
            XCTAssertTrue(message.contains("newer Mouthpiece"))
        }
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try integerQuery("PRAGMA user_version", at: url), 5)
    }

    private func integerQuery(_ query: String, at url: URL) throws -> Int {
        var connection: OpaquePointer?
        guard sqlite3_open(url.path, &connection) == SQLITE_OK else { throw FixtureError.sqlite }
        defer { sqlite3_close(connection) }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(connection, query, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { throw FixtureError.sqlite }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func legacySourceDatabase(version: Int) throws -> (URL, [CorrectionSample]) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("synthetic-legacy.db")
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        var known = sample(1)
        known.applicationBundleIdentifier = "com.synthetic.allowed"
        let unknown = sample(2)
        var reviewed = sample(3)
        reviewed.reviewedExcludedApplications = [" COM.SYNTHETIC.BLOCKED "]
        let corrections = [known, unknown, reviewed]
        var term = LearnedTerm(term: "Approved Synthetic", category: "product", evidence: [])
        term.status = "accepted"
        term.dictionaryOwned = false
        func json(_ value: some Encodable) throws -> String {
            String(bytes: try JSONEncoder().encode(value), encoding: .utf8)!.replacingOccurrences(of: "'", with: "''")
        }
        try sql("""
            PRAGMA user_version=\(version);
            CREATE TABLE transcriptions (id INTEGER PRIMARY KEY, text TEXT NOT NULL, raw_text TEXT, timestamp TEXT, completion TEXT NOT NULL DEFAULT 'complete');
            CREATE TABLE correction_samples (history_id INTEGER PRIMARY KEY REFERENCES transcriptions(id) ON DELETE CASCADE,
                payload TEXT NOT NULL, processed INTEGER NOT NULL DEFAULT 0, ready INTEGER NOT NULL DEFAULT 1,
                revision TEXT NOT NULL DEFAULT '', has_correction INTEGER NOT NULL DEFAULT 0,
                capture_outcome TEXT, cohort TEXT, quarantined INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE learned_terms (term_key TEXT PRIMARY KEY, payload TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', quarantined INTEGER NOT NULL DEFAULT 0);
            INSERT INTO learned_terms VALUES ('approved synthetic', '\(try json(term))', 'accepted', 0);
            CREATE TABLE custom_dictionary (id INTEGER PRIMARY KEY, word TEXT NOT NULL UNIQUE);
            INSERT INTO custom_dictionary VALUES (1, 'Manual Synthetic'), (2, 'Approved Synthetic');
            """, at: url)
        for correction in corrections {
            try sql("""
                INSERT INTO transcriptions VALUES (\(correction.id), '\(correction.original)', NULL, '2026-12-03 12:00:00', 'complete');
                INSERT INTO correction_samples (history_id, payload, revision, has_correction, cohort)
                    VALUES (\(correction.id), '\(try json(correction))', '\(correction.revision.uuidString)', 1, 'synthetic-reserved');
                """, at: url)
        }
        try sql("""
            INSERT INTO transcriptions VALUES (4, 'SYNTHETIC corrupt source', NULL, '2026-12-03 12:00:00', 'complete');
            INSERT INTO correction_samples (history_id, payload) VALUES (4, 'SYNTHETIC invalid payload');
            """, at: url)
        return (url, corrections)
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
        let chunk = CorrectionBatch.prepare(selected, excludedTerms: []).samples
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
            let part = CorrectionBatch.prepare(remaining, excludedTerms: []).samples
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
        XCTAssertTrue(CorrectionBatch.prepare(initial, excludedTerms: []).samples.isEmpty)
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

    func testHistoryRemovalPurgesCorruptLearningEvidenceFromDatabase() async throws {
        for removal in ["clear", "delete", "retentionDays", "retentionCount"] {
            let (repository, url) = try database()
            let marker = "SYNTHETIC-F35-PRIVACY-\(UUID().uuidString)"
            let old = TranscriptionRecord(id: 1, text: marker, rawText: marker,
                                          timestamp: .now.addingTimeInterval(-172_800))
            try await repository.restore(old)
            try await repository.saveCorrectionSample(sample(old.id, original: marker, corrected: marker + " corrected"))
            let recent = try await repository.save(text: "Retained synthetic context", rawText: nil)
            try await repository.saveCorrectionSample(sample(recent.id, original: recent.text, corrected: recent.text + " corrected"))
            let healthy = LearnedTerm(term: "Healthy fixture", category: "product", evidence: [
                .init(sampleID: old.id, before: marker, after: marker + " corrected"),
                .init(sampleID: recent.id, before: recent.text, after: recent.text + " corrected"),
            ])
            let corrupt = LearnedTerm(term: "Previously approved fixture", category: "product", evidence: [])
            try await repository.saveLearnedTerm(healthy)
            try await repository.saveLearnedTerm(corrupt)
            let words = try await repository.updateLearnedTerms(ids: [healthy.id, corrupt.id], status: "accepted")
            try sql("""
                UPDATE learned_terms SET payload='broken \(marker)', quarantined=1 WHERE term_key='\(corrupt.id)';
                INSERT INTO learned_terms (term_key, payload) VALUES ('newly corrupt fixture', 'broken \(marker)');
                UPDATE correction_samples SET payload='broken \(marker)', quarantined=1 WHERE history_id=\(old.id);
                """, at: url)
            XCTAssertGreaterThan(try storedMarkerCount(marker, at: url), 0)

            switch removal {
            case "clear": try await repository.clear()
            case "delete": try await repository.delete(id: old.id)
            case "retentionDays":
                await repository.configureRetention(days: 1, maximumRecords: 100)
                let deleted = try await repository.prune()
                XCTAssertEqual(deleted, 1)
            default:
                for id in 3...101 {
                    try await repository.restore(TranscriptionRecord(id: Int64(id), text: "Retained fixture \(id)",
                                                                      rawText: nil, timestamp: recent.timestamp))
                }
                await repository.configureRetention(days: 90, maximumRecords: 100)
                let deleted = try await repository.prune()
                XCTAssertEqual(deleted, 1)
            }

            XCTAssertEqual(try storedMarkerCount(marker, at: url), 0, removal)
            let terms = try await repository.learnedTerms()
            XCTAssertEqual(terms.map(\.id), [healthy.id], removal)
            XCTAssertEqual(terms.first?.evidence.map(\.sampleID), removal == "clear" ? [] : [recent.id], removal)
            let summary = try await repository.correctionSummary()
            XCTAssertEqual(summary.quarantinedCount, 0, removal)
            let retainedWords = try await repository.dictionary()
            XCTAssertEqual(retainedWords, words, "Corrupt ownership metadata must not delete dictionary words")
            try await repository.replaceDictionary([])
            let editedWords = try await repository.dictionary()
            XCTAssertTrue(editedWords.isEmpty, "Preserved words must remain removable from the dictionary")
            try await repository.close()
            XCTAssertNil(try Data(contentsOf: url).range(of: Data(marker.utf8)), removal)
        }
    }

    private func storedMarkerCount(_ marker: String, at url: URL) throws -> Int {
        var connection: OpaquePointer?
        guard sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw FixtureError.sqlite }
        defer { sqlite3_close(connection) }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let query = """
            SELECT COUNT(*) FROM (
                SELECT text AS value FROM transcriptions UNION ALL SELECT raw_text FROM transcriptions
                UNION ALL SELECT payload FROM correction_samples UNION ALL SELECT payload FROM learned_terms
            ) WHERE instr(value, ?) > 0
            """
        guard sqlite3_prepare_v2(connection, query, -1, &statement, nil) == SQLITE_OK else { throw FixtureError.sqlite }
        sqlite3_bind_text(statement, 1, marker, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_ROW else { throw FixtureError.sqlite }
        return Int(sqlite3_column_int64(statement, 0))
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
        let reopened = try HistoryRepository(databaseURL: url)
        addTeardownBlock { try await reopened.close() }
        let rows = try await reopened.recent()
        XCTAssertEqual(rows.map(\.text), ["committed before close"])
    }
}
