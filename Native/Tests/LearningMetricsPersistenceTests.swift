import Foundation
import SQLite3
import XCTest
@testable import Mouthpiece

final class LearningMetricsPersistenceTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func database() throws -> (HistoryRepository, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("synthetic-metrics.db")
        let repository = try HistoryRepository(databaseURL: url)
        addTeardownBlock { try await repository.close(); try FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        return (repository, url)
    }

    private func sql(_ sql: String, at url: URL) throws {
        var connection: OpaquePointer?
        guard sqlite3_open(url.path, &connection) == SQLITE_OK else { throw FixtureError.sqlite }
        defer { sqlite3_close(connection) }
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else { throw FixtureError.sqlite }
    }

    private func count(_ table: String, at url: URL) throws -> Int {
        var connection: OpaquePointer?, statement: OpaquePointer?
        guard sqlite3_open(url.path, &connection) == SQLITE_OK else { throw FixtureError.sqlite }
        defer { sqlite3_finalize(statement); sqlite3_close(connection) }
        guard sqlite3_prepare_v2(connection, "SELECT COUNT(*) FROM \(table)", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { throw FixtureError.sqlite }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func context(_ repository: HistoryRepository, seconds: Double = 100, origin: UUID = UUID(), term: String = "Mouthpiece") async -> LearningSessionContext {
        let time = base.addingTimeInterval(seconds)
        let request = LearningRequestRecord(originSessionID: origin, attemptID: UUID(), stage: "asr", provider: "synthetic",
            requestedModel: "synthetic-model", language: "zh", requestedAt: time,
            vocabulary: LearningVocabularySnapshot(terms: [term], mechanism: "keywords", omittedCount: 2), completed: true, adopted: true)
        return LearningSessionContext(originSessionID: origin, startedAt: time, learningEnabled: true, reasoningConfiguration: "off",
            application: "Fixture", applicationBundleIdentifier: "com.synthetic.fixture", learningEpoch: await repository.correctionEpoch(), requests: [request])
    }

    private func sample(_ repository: HistoryRepository, context: LearningSessionContext?, original: String = "Mouth peace",
                        corrected: String? = "Mouthpiece") async throws -> CorrectionSample {
        let record = try await repository.save(text: original, rawText: original, learningContext: context)
        let value = CorrectionSample(id: record.id, original: original, corrected: corrected, timestamp: context?.startedAt ?? base,
                                     application: "Fixture", applicationBundleIdentifier: "com.synthetic.fixture")
        try await repository.saveCorrectionSample(value)
        return value
    }

    private func approve(_ repository: HistoryRepository, at time: Date? = nil) async throws -> LearnedTerm {
        let term = LearnedTerm(term: "Mouthpiece", category: "product", evidence: [])
        try await repository.saveLearnedTerm(term)
        _ = try await repository.updateLearnedTerms(ids: [term.id], status: "accepted", now: time ?? base)
        let result = try await repository.learnedTerm(id: term.id)
        return try XCTUnwrap(result)
    }

    private enum FixtureError: Error { case sqlite }

    func testRequestSnapshotRoundTripDeduplicationAndAtomicRollback() async throws {
        let (repository, url) = try database()
        var value = await context(repository)
        var second = value.requests[0]
        second.id = UUID()
        value.requests.append(second)
        let record = try await repository.save(text: "SYNTHETIC first", rawText: nil, learningContext: value)
        let loaded = try await repository.learningContext(historyID: record.id)
        XCTAssertEqual(Set(loaded?.requests.map(\.id) ?? []), Set(value.requests.map(\.id)))
        XCTAssertEqual(loaded?.requests.first?.vocabulary, value.requests.first?.vocabulary)
        XCTAssertEqual(try count("learning_requests", at: url), 2)
        XCTAssertEqual(try count("learning_vocabulary_snapshots", at: url), 1)
        try sql("CREATE TRIGGER reject_metric_request BEFORE INSERT ON learning_requests BEGIN SELECT RAISE(ABORT, 'synthetic request failure'); END", at: url)
        let failed = await context(repository, term: "SYNTHETIC uncommitted snapshot")
        do {
            _ = try await repository.save(text: "SYNTHETIC must roll back", rawText: nil, learningContext: failed)
            XCTFail("Metadata and history must commit together")
        } catch is HistoryRepositoryError {}
        XCTAssertEqual(try count("transcriptions", at: url), 1)
        XCTAssertEqual(try count("learning_sessions", at: url), 1)
        XCTAssertEqual(try count("learning_vocabulary_snapshots", at: url), 1)
    }

    func testClearsAndLateLearningRevocationDoNotRecreateMetadata() async throws {
        let (repository, url) = try database()
        let old = await context(repository)
        try await repository.clear()
        let currentEpoch = await repository.correctionEpoch()
        XCTAssertNotEqual(currentEpoch, old.learningEpoch)
        let late = try await repository.save(text: "SYNTHETIC allowed late text", rawText: nil, learningContext: old)
        let lateContext = try await repository.learningContext(historyID: late.id)
        XCTAssertNil(lateContext)
        let fresh = await context(repository)
        let accepted = try await repository.save(text: "SYNTHETIC fresh text", rawText: nil, learningContext: fresh)
        let acceptedContext = try await repository.learningContext(historyID: accepted.id)
        XCTAssertNotNil(acceptedContext)
        try await repository.clearCorrectionLearning()
        _ = try await repository.save(text: "SYNTHETIC stale learning text", rawText: nil, learningContext: fresh)
        XCTAssertEqual(try count("learning_sessions", at: url), 0)
        let current = await context(repository)
        let permission = LearningPermissionProbe()
        _ = try await repository.save(text: "SYNTHETIC text without learning", rawText: nil, learningContext: current,
                                      canSaveLearning: { permission.allowFirstCallOnly() })
        XCTAssertEqual(try count("learning_requests", at: url), 0)
        XCTAssertEqual(try count("learning_vocabulary_snapshots", at: url), 0)
        XCTAssertEqual(try count("transcriptions", at: url), 4)
    }

    func testTermTimelineKeepsIdentityAcrossRenameAndDoesNotUseAddedAt() async throws {
        let (repository, _) = try database()
        var term = LearnedTerm(term: "Mouthpiece", category: "product", evidence: [])
        term.addedAt = base.addingTimeInterval(-1_000)
        try await repository.saveLearnedTerm(term)
        _ = try await repository.updateLearnedTerms(ids: [term.id], status: "accepted", now: base)
        _ = try await repository.updateLearnedTerms(ids: [term.id], status: "disabled", now: base.addingTimeInterval(10))
        _ = try await repository.updateLearnedTerms(ids: [term.id], status: "accepted", now: base.addingTimeInterval(20))
        _ = try await repository.updateLearnedTerms(ids: [term.id], status: "accepted", spelling: "Mouthpiece Pro", now: base.addingTimeInterval(30))
        let renamed = try await repository.learnedTerm(id: "mouthpiece pro")
        XCTAssertEqual(renamed?.stableID, term.stableID)
        let events = try await repository.learningTermEvents(stableTermID: try XCTUnwrap(term.stableID))
        XCTAssertEqual(events.map(\.kind), [.accepted, .disabled, .reenabled, .renamed])
        XCTAssertEqual(events.first?.timestamp, base)
        XCTAssertNotEqual(events.first?.timestamp, term.addedAt)
        try await repository.replaceDictionary([], now: base.addingTimeInterval(40))
        let afterRemoval = try await repository.learningTermEvents(stableTermID: term.stableID!)
        XCTAssertEqual(afterRemoval.last?.kind, .disabled)
    }

    func testEventFailureRollsBackApprovalAndDictionary() async throws {
        let (repository, url) = try database()
        let term = LearnedTerm(term: "Mouthpiece", category: "product", evidence: [])
        try await repository.saveLearnedTerm(term)
        try sql("CREATE TRIGGER reject_term_event BEFORE INSERT ON learning_term_events BEGIN SELECT RAISE(ABORT, 'synthetic event failure'); END", at: url)
        do {
            _ = try await repository.updateLearnedTerms(ids: [term.id], status: "accepted", now: base)
            XCTFail("Approval events and dictionary changes must be atomic")
        } catch is HistoryRepositoryError {}
        let saved = try await repository.learnedTerm(id: term.id)
        let words = try await repository.dictionary()
        XCTAssertEqual(saved?.status, "pending")
        XCTAssertTrue(words.isEmpty)
        XCTAssertEqual(try count("learning_term_events", at: url), 0)
    }

    func testReviewEligibilityRejectsLegacyFailedTrainingPreapprovalAndExcludedSources() async throws {
        let (repository, _) = try database()
        let trainingContext = await context(repository, seconds: -100)
        let training = try await sample(repository, context: trainingContext)
        let backgroundContext = await context(repository, seconds: -90)
        let background = try await sample(repository, context: backgroundContext, original: "SYNTHETIC background", corrected: nil)
        let candidate = LearnedTerm(term: "Mouthpiece", category: "product", evidence: [
            .init(sampleID: training.id, before: "Mouth peace", after: "Mouthpiece"),
        ])
        let committed = try await repository.finishCorrectionBatch([training, background], terms: [candidate])
        XCTAssertTrue(committed)
        _ = try await repository.updateLearnedTerms(ids: [candidate.id], status: "accepted", now: base)
        let legacy = try await sample(repository, context: nil)
        var failedContext = await context(repository)
        failedContext.requests[0].completed = false
        let failed = try await sample(repository, context: failedContext)
        var noTrace = await context(repository)
        noTrace.requests = []
        let untraced = try await sample(repository, context: noTrace)
        let early = try await sample(repository, context: await context(repository, seconds: -1))
        let reusedBackground = try await sample(repository, context: await context(repository, seconds: 500, origin: backgroundContext.originSessionID))
        for value in [training, legacy, failed, untraced, early, reusedBackground] {
            let draft = try await repository.loadLearningReview(recordID: value.id)
            XCTAssertTrue(draft.eligibleTerms.isEmpty, "Only independent completed adopted requests qualify")
        }
        let eligible = try await sample(repository, context: await context(repository, seconds: 600))
        let draft = try await repository.loadLearningReview(recordID: eligible.id)
        XCTAssertEqual(draft.eligibleTerms.map(\.stableID), [candidate.stableID!])
        do {
            _ = try await repository.loadLearningReview(recordID: eligible.id, excludedApplications: ["com.synthetic.fixture"])
            XCTFail("Current exclusions must apply to review")
        } catch CorrectionLearningError.excludedSource {}
    }

    func testExplicitReviewIsRevisionBoundAndDoesNotReopenProcessedLearning() async throws {
        let (repository, url) = try database()
        let term = try await approve(repository)
        var value = try await sample(repository, context: await context(repository))
        _ = try await repository.finishCorrectionBatch([value], terms: [])
        let review = LearningTermReview(stableTermID: term.stableID!, sampleRevision: value.revision,
            originalRange: LearningTextRange(location: 0, length: value.original.utf16.count),
            finalRange: LearningTextRange(location: 0, length: value.corrected!.utf16.count), outcome: .neededCorrection)
        try await repository.saveLearningReview(recordID: value.id, review: review)
        XCTAssertEqual(try count("correction_samples WHERE processed=1", at: url), 1)
        let report = try await repository.learningMetrics()
        XCTAssertEqual(report.terms.first?.recurrence, LearningMetricCount(numerator: 1, denominator: 1))
        do {
            try await repository.saveLearningReview(recordID: value.id, review: review, canSave: { false })
            XCTFail("Queued privacy revocation must prevent review writes")
        } catch is CancellationError {}
        value.revision = UUID()
        try await repository.saveCorrectionSample(value)
        do {
            try await repository.saveLearningReview(recordID: value.id, review: review)
            XCTFail("A review cannot be applied to changed text")
        } catch CorrectionLearningError.staleReview {}
    }

    func testPrivacyDeletionRetentionAndExportRemoveRequestSnapshots() async throws {
        for operation in ["delete", "clear", "learning", "retention"] {
            let (repository, url) = try database()
            let marker = "SYNTHETIC-F26-PRIVATE-\(UUID().uuidString)"
            try await repository.replaceDictionary(["Manual Synthetic"])
            let record = try await repository.save(text: "Safe synthetic text", rawText: nil,
                                                   learningContext: await context(repository, term: marker))
            XCTAssertEqual(try count("learning_vocabulary_snapshots", at: url), 1)
            switch operation {
            case "delete": try await repository.delete(id: record.id)
            case "clear": try await repository.clear()
            case "learning": try await repository.clearCorrectionLearning()
            default:
                try sql("UPDATE transcriptions SET timestamp='2000-01-01 00:00:00'", at: url)
                _ = try await repository.prune()
            }
            XCTAssertEqual(try count("learning_sessions", at: url), 0)
            XCTAssertEqual(try count("learning_requests", at: url), 0)
            XCTAssertEqual(try count("learning_vocabulary_snapshots", at: url), 0)
            let words = try await repository.dictionary()
            XCTAssertEqual(words, ["Manual Synthetic"])
            let export = url.deletingLastPathComponent().appendingPathComponent("clean-export.db")
            try await repository.exportBackup(to: export)
            XCTAssertNil(try Data(contentsOf: export).range(of: Data(marker.utf8)), operation)
        }
    }

    func testSchemaThreeMigrationKeepsApprovalTimeUnknownAndRollsBackFailure() async throws {
        let (repository, url) = try database()
        try await repository.close()
        try sql("""
            DROP TABLE learning_requests; DROP TABLE learning_sessions; DROP TABLE learning_vocabulary_snapshots;
            DROP TABLE learning_term_events; DROP TABLE learning_training_sources; DROP INDEX idx_learned_identity;
            ALTER TABLE learned_terms DROP COLUMN stable_id;
            PRAGMA user_version=3;
            """, at: url)
        var term = LearnedTerm(term: "Legacy Synthetic", category: "product", evidence: [], status: "accepted")
        term.stableID = nil
        let json = String(bytes: try JSONEncoder().encode(term), encoding: .utf8)!.replacingOccurrences(of: "'", with: "''")
        try sql("INSERT INTO learned_terms(term_key,payload,status) VALUES ('legacy synthetic','\(json)','accepted')", at: url)
        try sql("CREATE TRIGGER fail_identity_migration BEFORE UPDATE ON learned_terms BEGIN SELECT RAISE(ABORT, 'synthetic identity failure'); END", at: url)
        do {
            let failed = try HistoryRepository(databaseURL: url)
            try await failed.close()
            XCTFail("Identity migration failure must roll back")
        } catch is HistoryRepositoryError {}
        XCTAssertEqual(try count("pragma_table_info('learned_terms') WHERE name='stable_id'", at: url), 0)
        XCTAssertEqual(try count("sqlite_master WHERE type='table' AND name='learning_sessions'", at: url), 0)
        try sql("DROP TRIGGER fail_identity_migration", at: url)
        let migrated = try HistoryRepository(databaseURL: url)
        addTeardownBlock { try await migrated.close() }
        let restored = try await migrated.learnedTerm(id: term.id)
        XCTAssertNotNil(restored?.stableID)
        XCTAssertEqual(restored?.status, "accepted")
        XCTAssertEqual(restored?.addedAt, term.addedAt)
        let events = try await migrated.learningTermEvents(stableTermID: try XCTUnwrap(restored?.stableID))
        XCTAssertTrue(events.isEmpty, "Candidate creation dates cannot become fabricated approval dates")
    }

    func testMetricsReadEveryRetainedSampleBetweenPruneIntervals() async throws {
        let (repository, url) = try database()
        await repository.configureRetention(days: 365, maximumRecords: 10_000)
        let old = CorrectionSample(id: 0, original: "SYNTHETIC retained context", timestamp: base, application: "Fixture")
        let payload = String(bytes: try JSONEncoder().encode(old), encoding: .utf8)!.replacingOccurrences(of: "'", with: "''")
        try sql("""
            BEGIN;
            WITH RECURSIVE ids(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM ids WHERE n<10030)
            INSERT INTO transcriptions(id,text,timestamp,completion)
                SELECT n,'SYNTHETIC retained context',CURRENT_TIMESTAMP,'complete' FROM ids;
            INSERT INTO correction_samples(history_id,payload,revision)
                SELECT id,replace('\(payload)','"id":0','"id":' || id),'\(old.revision.uuidString)' FROM transcriptions;
            COMMIT;
            """, at: url)
        var newest = try await sample(repository, context: await context(repository), original: "SYNTHETIC latest", corrected: nil)
        newest.observation = LearningObservation(startedAt: base, endedAt: base.addingTimeInterval(1), complete: true)
        try await repository.saveCorrectionSample(newest)
        XCTAssertEqual(newest.id, 10_031)
        let limited = try await repository.correctionSamples(pendingOnly: false)
        let all = try await repository.correctionSamples(pendingOnly: false, limit: .max)
        XCTAssertEqual(limited.count, 10_000)
        XCTAssertEqual(all.count, 10_031)
        let report = try await repository.learningMetrics()
        XCTAssertEqual(report.coverage, LearningMetricCount(numerator: 1, denominator: 1))
        XCTAssertEqual(report.unknownSessions, 0)
    }
}

private final class LearningPermissionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    func allowFirstCallOnly() -> Bool {
        lock.withLock { calls += 1; return calls == 1 }
    }
}
