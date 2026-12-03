import AppKit
import Foundation
import SQLite3
import XCTest
@testable import Mouthpiece

@MainActor
final class DictionaryMutationTests: XCTestCase {
    private func fixture() async throws -> (AppEnvironment, HistoryRepository, URL) {
        let suite = "DictionaryMutations.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settingsRepository = SettingsRepository(defaults: defaults)
        var settings = AppSettings()
        settings.terminologyProfile.preferredTerms = ["Existing"]
        try settingsRepository.save(settings)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(suite).appendingPathComponent("history.db")
        let history = try HistoryRepository(databaseURL: url)
        try await history.replaceDictionary(["Existing"])
        let environment = AppEnvironment(bootstrap: false, settingsRepository: settingsRepository, historyRepository: history)
        addTeardownBlock {
            await environment.shutdown()
            try await history.close()
            await MainActor.run { settingsRepository.flush(); UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            try FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        return (environment, history, url)
    }

    private func sql(_ command: String, at url: URL) throws {
        var connection: OpaquePointer?
        guard sqlite3_open(url.path, &connection) == SQLITE_OK else { throw HistoryRepositoryError.closed }
        defer { sqlite3_close(connection) }
        guard sqlite3_exec(connection, command, nil, nil, nil) == SQLITE_OK else { throw HistoryRepositoryError.closed }
    }

    func testRapidAddsPreserveBothUserIntentsAndRefreshCaches() async throws {
        let (environment, history, _) = try await fixture()
        async let first = environment.addDictionaryWord(" Alpha ")
        async let second = environment.addDictionaryWord("Beta")
        let results = await [first, second]
        XCTAssertEqual(results, [true, true])
        let words = try await history.dictionary()
        XCTAssertEqual(Set(words), ["Existing", "Alpha", "Beta"])
        XCTAssertEqual(environment.dictionaryWords, words)
        XCTAssertEqual(environment.settings.terminologyProfile.preferredTerms, words)
        XCTAssertEqual(environment.learning.settings.terminologyProfile.preferredTerms, words)
    }

    func testStaleDisplayedListDoesNotOverwriteConcurrentApproval() async throws {
        let (environment, history, _) = try await fixture()
        let term = LearnedTerm(term: "Approved", category: "product", evidence: [])
        try await history.saveLearnedTerm(term)
        _ = try await history.updateLearnedTerms(ids: [term.id], status: "accepted")
        XCTAssertEqual(environment.dictionaryWords, ["Existing"], "Keep the displayed cache intentionally stale")
        let added = await environment.addDictionaryWord("Manual")
        XCTAssertTrue(added)
        let words = try await history.dictionary()
        let stored = try await history.learnedTerm(id: term.id)
        XCTAssertEqual(words, ["Existing", "Approved", "Manual"])
        XCTAssertEqual(stored?.status, "accepted")
        XCTAssertEqual(environment.dictionaryWords, words)
    }

    func testConflictsAndStaleTargetsLeaveOtherWordsUnchanged() async throws {
        let (environment, history, _) = try await fixture()
        let added = await environment.addDictionaryWord("Second")
        let duplicate = await environment.addDictionaryWord("EXISTING")
        let conflict = await environment.renameDictionaryWord("Second", to: "existing")
        let renamed = await environment.renameDictionaryWord("Second", to: "Renamed")
        let staleRename = await environment.renameDictionaryWord("Second", to: "Unexpected")
        let staleDelete = await environment.removeDictionaryWord("Second")
        let invalid = await environment.addDictionaryWord("  ")
        XCTAssertTrue(added)
        XCTAssertFalse(duplicate)
        XCTAssertFalse(conflict)
        XCTAssertTrue(renamed)
        XCTAssertFalse(staleRename)
        XCTAssertFalse(staleDelete)
        XCTAssertFalse(invalid)
        let words = try await history.dictionary()
        XCTAssertEqual(words, ["Existing", "Renamed"])
        XCTAssertEqual(environment.dictionaryWords, words)
        XCTAssertNotNil(environment.operationError)
    }

    func testWriteFailureReportsFailureAndRollsBackBeforeRetry() async throws {
        let (environment, history, url) = try await fixture()
        try sql("CREATE TRIGGER fail_dictionary BEFORE INSERT ON custom_dictionary BEGIN SELECT RAISE(ABORT, 'fixture'); END", at: url)
        let added = await environment.addDictionaryWord("Retained draft")
        XCTAssertFalse(added)
        let unchanged = try await history.dictionary()
        XCTAssertEqual(unchanged, ["Existing"])
        XCTAssertEqual(environment.dictionaryWords, unchanged)
        XCTAssertNotNil(environment.operationError)
        try sql("DROP TRIGGER fail_dictionary", at: url)
        let retried = await environment.addDictionaryWord("Retained draft")
        XCTAssertTrue(retried)
        let words = try await history.dictionary()
        XCTAssertEqual(words, ["Existing", "Retained draft"])
    }

    func testDeletingApprovedWordDisablesOnlyThatTerm() async throws {
        let (environment, history, _) = try await fixture()
        let term = LearnedTerm(term: "Approved", category: "product", evidence: [])
        let other = LearnedTerm(term: "Other", category: "product", evidence: [])
        try await history.saveLearnedTerm(term)
        try await history.saveLearnedTerm(other)
        _ = try await history.updateLearnedTerms(ids: [term.id, other.id], status: "accepted")
        let removed = await environment.removeDictionaryWord(term.term)
        XCTAssertTrue(removed)
        let stored = try await history.learnedTerm(id: term.id)
        let untouched = try await history.learnedTerm(id: other.id)
        let words = try await history.dictionary()
        let events = try await history.learningTermEvents(stableTermID: XCTUnwrap(term.stableID))
        XCTAssertEqual(stored?.status, "disabled")
        XCTAssertEqual(untouched?.status, "accepted")
        XCTAssertEqual(Set(words), ["Existing", "Other"])
        XCTAssertEqual(events.filter { $0.kind == .disabled }.count, 1)
    }
}
