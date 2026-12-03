import AppKit
import SQLite3
import SwiftUI
import XCTest
@testable import Mouthpiece

@MainActor
final class UIVocabularyEditingTests: XCTestCase {
    func testFailedDictionaryAddKeepsTheEnteredWord() async throws {
        let fixture = try await fixture()
        try await fixture.history.close()
        let input = try await fixture.element(role: .textField)
        try fixture.enter("Keep this draft")
        let add = try await fixture.element(role: .button, label: "Add to Dictionary")
        try await fixture.wait { add.isAccessibilityEnabled?() == true }
        XCTAssertEqual(add.accessibilityPerformPress?(), true)
        try await fixture.wait { fixture.environment.operationError != nil }
        XCTAssertEqual(fixture.value(input), "Keep this draft")
        XCTAssertTrue(fixture.environment.dictionaryWords.isEmpty)
    }

    func testPendingSpellingDraftPreventsBulkAcceptance() async throws {
        let fixture = try await fixture(terms: [LearnedTerm(term: "Original", category: "technical", evidence: [])])
        let field = try await fixture.element(role: .textField, placeholder: "Correct spelling")
        try fixture.enter("Corrected", placeholder: "Correct spelling")
        try await fixture.wait { fixture.value(field) == "Corrected" }
        let bulk = try await fixture.element(role: .button, label: "Accept all")
        XCTAssertEqual(bulk.isAccessibilityEnabled?(), false, "Bulk approval must not discard the visible spelling draft")
        let stored = try await fixture.history.learnedTerms(status: "pending")
        XCTAssertEqual(stored.map(\.term), ["Original"])
        let ignored = try await fixture.element(role: .radioButton, label: "Ignored")
        XCTAssertEqual(ignored.isAccessibilityEnabled?(), false)
        let reset = try await fixture.element(role: .button, label: "Reset spelling")
        XCTAssertEqual(reset.accessibilityPerformPress?(), true)
        try await fixture.wait {
            guard let input = fixture.current(role: .textField, placeholder: "Correct spelling") else { return false }
            return fixture.value(input) == "Original"
                && fixture.current(role: .button, label: "Accept all")?.isAccessibilityEnabled?() == true
                && fixture.current(role: .radioButton, label: "Ignored")?.isAccessibilityEnabled?() == true
        }
        let restoredField = try await fixture.element(role: .textField, placeholder: "Correct spelling")
        XCTAssertEqual(fixture.value(restoredField), "Original")
        XCTAssertEqual(fixture.current(role: .radioButton, label: "Ignored")?.isAccessibilityEnabled?(), true)
    }

    func testDictionaryRenameFailureRetainsDraftAndSuccessEndsEditing() async throws {
        let fixture = try await fixture(words: ["Alpha", "Beta"])
        let edit = try await fixture.element(role: .button, label: "Edit")
        XCTAssertEqual(edit.accessibilityPerformPress?(), true)
        let field = try await fixture.element(role: .textField, placeholder: "Correct spelling")
        try fixture.enter("Beta", placeholder: "Correct spelling")
        let done = try await fixture.element(role: .button, label: "Done")
        XCTAssertEqual(done.accessibilityPerformPress?(), true)
        try await fixture.wait { fixture.environment.operationError != nil && fixture.current(role: .button, label: "Done")?.isAccessibilityEnabled?() == true }
        XCTAssertEqual(fixture.value(field), "Beta")
        XCTAssertEqual(fixture.environment.dictionaryWords, ["Alpha", "Beta"])
        fixture.environment.dismissOperationError()
        try fixture.enter("Gamma", placeholder: "Correct spelling")
        let retry = try await fixture.element(role: .button, label: "Done")
        XCTAssertEqual(retry.accessibilityPerformPress?(), true)
        try await fixture.wait {
            fixture.environment.dictionaryWords == ["Gamma", "Beta"]
                && !fixture.elements().contains { $0.accessibilityPlaceholderValue?() == "Correct spelling" }
                && fixture.elements().contains { fixture.value($0) == "Gamma" || $0.accessibilityLabel?() == "Gamma" }
        }
        XCTAssertFalse(fixture.elements().contains { $0.accessibilityPlaceholderValue?() == "Correct spelling" })
        let delete = try await fixture.element(role: .button, label: "Delete")
        XCTAssertEqual(delete.accessibilityPerformPress?(), true)
        try await fixture.wait { fixture.environment.dictionaryWords.count == 1 }
        let persisted = try await fixture.history.dictionary()
        XCTAssertEqual(persisted, fixture.environment.dictionaryWords)
    }

    func testDictionaryAddDisablesRepeatedSubmissionWhileTheDatabaseIsBusy() async throws {
        let fixture = try await fixture()
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(fixture.databaseURL.path, &database), SQLITE_OK)
        let connection = try XCTUnwrap(database)
        defer { sqlite3_exec(connection, "ROLLBACK", nil, nil, nil); sqlite3_close(connection) }
        XCTAssertEqual(sqlite3_exec(connection, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        _ = try await fixture.element(role: .textField)
        try fixture.enter("Queued word")
        let add = try await fixture.element(role: .button, label: "Add to Dictionary")
        try await fixture.wait { add.isAccessibilityEnabled?() == true }
        XCTAssertEqual(add.accessibilityPerformPress?(), true)
        try await fixture.wait { fixture.current(role: .button, label: "Add to Dictionary")?.isAccessibilityEnabled?() == false }
        let disabledAdd = try await fixture.element(role: .button, label: "Add to Dictionary")
        XCTAssertEqual(disabledAdd.accessibilityPerformPress?(), false)
        XCTAssertEqual(sqlite3_exec(connection, "COMMIT", nil, nil, nil), SQLITE_OK)
        try await fixture.wait {
            guard let input = fixture.current(role: .textField) else { return false }
            return fixture.environment.dictionaryWords == ["Queued word"]
                && fixture.value(input) == "" && input.isAccessibilityEnabled?() == true
        }
        let input = try await fixture.element(role: .textField)
        XCTAssertEqual(fixture.value(input), "")
        XCTAssertNil(fixture.environment.operationError)
    }

    func testPendingDraftSurvivesPaginationAndClearsAfterIndividualAcceptance() async throws {
        let terms = (0..<201).map { LearnedTerm(term: String(format: "Term%03d", $0), category: "technical", evidence: []) }
        let fixture = try await fixture(terms: terms)
        let field = try await fixture.element(role: .textField, placeholder: "Correct spelling")
        try fixture.enter("Reviewed spelling", placeholder: "Correct spelling")
        await fixture.environment.learning.loadMoreTerms()
        try await fixture.wait { fixture.environment.learning.terms.count == 201 }
        XCTAssertEqual(fixture.value(field), "Reviewed spelling")
        let bulk = try await fixture.element(role: .button, label: "Accept all")
        XCTAssertEqual(bulk.isAccessibilityEnabled?(), false)
        let accept = try await fixture.element(role: .button, label: "Add to dictionary")
        XCTAssertEqual(accept.accessibilityPerformPress?(), true)
        try await fixture.wait { fixture.environment.learning.summary.acceptedCount == 1 && fixture.current(role: .button, label: "Accept all")?.isAccessibilityEnabled?() == true }
        let words = try await fixture.history.dictionary()
        XCTAssertEqual(words, ["Reviewed spelling"])
        let ignored = try await fixture.element(role: .radioButton, label: "Ignored")
        XCTAssertEqual(ignored.isAccessibilityEnabled?(), true)
        _ = ignored.accessibilityPerformPress?()
        try await fixture.wait { fixture.environment.learning.terms.count == 1 && fixture.environment.learning.terms.first?.status == "ignored" }
    }

    func testFailedIndividualAcceptancePreservesTheVisibleSpellingDraft() async throws {
        let fixture = try await fixture(terms: [LearnedTerm(term: "Original", category: "technical", evidence: [])])
        let field = try await fixture.element(role: .textField, placeholder: "Correct spelling")
        try fixture.enter("Keep corrected spelling", placeholder: "Correct spelling")
        try await fixture.history.close()
        let accept = try await fixture.element(role: .button, label: "Add to dictionary")
        XCTAssertEqual(accept.accessibilityPerformPress?(), true)
        try await fixture.wait { fixture.environment.learning.errorMessage != nil && fixture.current(role: .button, label: "Add to dictionary")?.isAccessibilityEnabled?() == true }
        XCTAssertEqual(fixture.value(field), "Keep corrected spelling")
        let bulk = try await fixture.element(role: .button, label: "Accept all")
        XCTAssertEqual(bulk.isAccessibilityEnabled?(), false)
    }

    func testDictionaryAndLearningFailuresUseSafeLocalizedMessages() {
        for language in [UILanguage.english, .simplifiedChinese, .traditionalChinese] {
            let cases: [(Error, String)] = [
                (DictionaryMutationError.invalidWord, "personalization.error.invalidWord"),
                (DictionaryMutationError.duplicateWord, "personalization.error.duplicateWord"),
                (DictionaryMutationError.staleWord, "personalization.error.staleWord"),
                (RemoteResourceCleanupError.ledgerUnavailable, "error.remoteCleanupLedgerUnavailable")
            ]
            for (error, key) in cases {
                XCTAssertEqual(AppLocalization.error(error, language: language), AppLocalization.string(key, language: language))
                XCTAssertNotEqual(AppLocalization.error(error, language: language), key)
            }
            XCTAssertEqual(AppLocalization.error(ReasoningServiceError.providerStatus(401), language: language),
                           AppLocalization.format("error.providerStatus", language: language, 401))
            for key in ["learning.retryPaused", "learning.unconfirmedDrafts", "learning.resetDraft"] {
                XCTAssertNotEqual(AppLocalization.string(key, language: language), key)
            }
        }
    }

    private func fixture(terms: [LearnedTerm] = [], words: [String] = []) async throws -> VocabularyEditingFixture {
        let suite = "VocabularyEditing.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let repository = SettingsRepository(defaults: defaults)
        var settings = AppSettings()
        settings.uiLanguage = .english
        settings.historyEnabled = true
        settings.correctionLearningEnabled = !terms.isEmpty
        settings.useReasoningModel = false
        settings.terminologyProfile.preferredTerms = words
        try repository.save(settings)
        let environment = AppEnvironment(bootstrap: false, settingsRepository: repository)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let history = try HistoryRepository(databaseURL: directory.appendingPathComponent("history.sqlite"))
        try await history.replaceDictionary(words)
        for term in terms { try await history.saveLearnedTerm(term) }
        environment.useHistoryForTesting(history)
        try await environment.learning.configure(history: history) { _, _, _, _ in
            XCTFail("Editing vocabulary must not call a model")
            return []
        }
        await environment.learning.setTermFilter("pending")
        let result = VocabularyEditingFixture(environment: environment, history: history, databaseURL: directory.appendingPathComponent("history.sqlite"))
        addTeardownBlock {
            await environment.shutdown()
            try await history.close()
            await MainActor.run {
                result.window.close()
                repository.flush()
                UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            }
            try FileManager.default.removeItem(at: directory)
        }
        return result
    }
}

@MainActor
private final class VocabularyEditingFixture {
    let environment: AppEnvironment
    let history: HistoryRepository
    let databaseURL: URL
    let host: NSView
    let window: NSWindow

    init(environment: AppEnvironment, history: HistoryRepository, databaseURL: URL) {
        self.environment = environment
        self.history = history
        self.databaseURL = databaseURL
        let section = environment.settings.correctionLearningEnabled
            ? AnyView(CorrectionLearningSection(learning: environment.learning))
            : AnyView(DictionaryEntriesSection())
        host = NSHostingView(rootView: section.environmentObject(environment)
            .environment(\.locale, Locale(identifier: "en")).environment(\.accessibilityEnabled, true))
        let rect = NSRect(x: 0, y: 0, width: 860, height: 1400)
        window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = rect
    }

    func elements() -> [AnyObject] {
        host.layoutSubtreeIfNeeded()
        var result: [AnyObject] = []
        var visited = Set<ObjectIdentifier>()
        func visit(_ item: AnyObject) {
            guard visited.insert(ObjectIdentifier(item)).inserted else { return }
            result.append(item)
            for child in item.accessibilityChildren?() ?? [] { visit(child as AnyObject) }
        }
        visit(host)
        return result
    }

    func value(_ item: AnyObject) -> String? {
        let read: (() -> Any?)? = item.accessibilityValue
        return read?() as? String
    }

    func enter(_ text: String, placeholder: String? = nil) throws {
        func fields(_ view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        let field = try XCTUnwrap(fields(host).first { $0.isEditable && (placeholder == nil || $0.placeholderString == placeholder) })
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        window.makeFirstResponder(nil)
    }

    func element(role: NSAccessibility.Role, label: String? = nil, placeholder: String? = nil) async throws -> AnyObject {
        var found: AnyObject?
        try await wait {
            found = self.current(role: role, label: label, placeholder: placeholder)
            return found != nil
        }
        return try XCTUnwrap(found, "Missing AX \(role.rawValue) \(label ?? placeholder ?? "")")
    }

    func current(role: NSAccessibility.Role, label: String? = nil, placeholder: String? = nil) -> AnyObject? {
        elements().first {
            $0.accessibilityRole?() == role
                && (label == nil || $0.accessibilityLabel?() == label || $0.accessibilityTitle?() == label)
                && (placeholder == nil || $0.accessibilityPlaceholderValue?() == placeholder)
        }
    }

    func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "Expected fixture state before deadline", file: file, line: line)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
    }
}
