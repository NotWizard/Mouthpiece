import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Mouthpiece

@MainActor
final class UIVocabularySyncTests: XCTestCase {
    func testRemoteVocabularyRetryButtonExistsOnlyForIdleAndFailedAndInvokesAction() async throws {
        let phases: [BailianVocabularyService.SyncStatus.Phase] = [.idle, .syncing, .ready, .failed]
        for phase in phases {
            let expectedRetry = phase == .idle || phase == .failed
            var invoked: XCTestExpectation?
            var calls = 0
            let status = BailianVocabularyService.SyncStatus(phase: phase, revision: 1, eventRevision: 1, termCount: 12)
            let host = NSHostingView(rootView: VocabularySyncStatusRow(status: status, language: .english) {
                calls += 1
                invoked?.fulfill()
            }.environment(\.locale, Locale(identifier: "en"))
                // Build SwiftUI's virtual AX elements without changing system settings.
                .environment(\.accessibilityEnabled, true))
            let rect = NSRect(x: 0, y: 0, width: 560, height: 100)
            let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.frame = rect
            defer { window.close() }
            func accessibilityElements() -> [AnyObject] {
                var result: [AnyObject] = []
                var visited = Set<ObjectIdentifier>()
                func visit(_ element: AnyObject) {
                    guard visited.insert(ObjectIdentifier(element)).inserted else { return }
                    result.append(element)
                    // Query public AX methods; virtual elements need not be NSViews.
                    for child in element.accessibilityChildren?() ?? [] { visit(child as AnyObject) }
                }
                visit(host)
                return result
            }
            let message = VocabularySyncStatusRow.message(status, language: .english)
            func exposesMessage(_ elements: [AnyObject]) -> Bool {
                elements.contains {
                    let value: (() -> Any?)? = $0.accessibilityValue
                    return $0.accessibilityLabel?() == message || value?() as? String == message
                }
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(1))
            var elements: [AnyObject] = []
            repeat {
                host.layoutSubtreeIfNeeded()
                elements = accessibilityElements()
                if exposesMessage(elements) { break }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
            XCTAssertTrue(exposesMessage(elements), "Wait for the actual \(phase.rawValue) row, including states with no button")
            let controls = elements.filter { $0.accessibilityRole?() == .button }
            XCTAssertEqual(controls.count, expectedRetry ? 1 : 0, phase.rawValue)
            print("Vocabulary AX phase=\(phase.rawValue) status=\(message) buttons=\(controls.count)")
            if expectedRetry {
                let retry = try XCTUnwrap(controls.first)
                XCTAssertEqual(retry.accessibilityLabel?(), AppLocalization.string("vocabulary.sync.retry", language: .english))
                XCTAssertEqual(retry.isAccessibilityEnabled?(), true)
                let completion = expectation(description: "Retry \(phase.rawValue)")
                invoked = completion
                let pressed = retry.accessibilityPerformPress?()
                XCTAssertEqual(pressed, true)
                await fulfillment(of: [completion], timeout: 1)
                XCTAssertEqual(calls, 1)
                print("Vocabulary AX phase=\(phase.rawValue) role=AXButton label=\(retry.accessibilityLabel?() ?? "") enabled=\(retry.isAccessibilityEnabled?() == true) pressed=\(pressed == true) calls=\(calls)")
            } else { XCTAssertEqual(calls, 0) }
            XCTAssertFalse(window.isVisible, "Status actions are tested without opening a window")
            XCTAssertFalse(window.isKeyWindow)
            XCTAssertFalse(window.isMainWindow)
        }
    }

    func testRemoteVocabularyStatusUsesSafeLocalizedMessagesAndReadyCount() {
        let ready = BailianVocabularyService.SyncStatus(phase: .ready, revision: 8, eventRevision: 12, termCount: 17)
        let failed = BailianVocabularyService.SyncStatus(phase: .failed, revision: 8, eventRevision: 13, termCount: 17)
        for language in [UILanguage.english, .simplifiedChinese, .traditionalChinese] {
            XCTAssertEqual(VocabularySyncStatusRow.message(ready, language: language),
                           AppLocalization.format("vocabulary.sync.ready", language: language, 17))
            let message = VocabularySyncStatusRow.message(failed, language: language)
            XCTAssertEqual(message, AppLocalization.string("vocabulary.sync.failed", language: language))
            XCTAssertFalse(message.hasPrefix("vocabulary.sync."))
        }
        XCTAssertNotEqual(VocabularySyncStatusRow.message(failed, language: .english),
                          VocabularySyncStatusRow.message(failed, language: .simplifiedChinese))
    }

    func testRemoteCleanupBacklogIsLocalizedWithoutResourceDetails() {
        for language in [UILanguage.english, .simplifiedChinese, .traditionalChinese] {
            let message = AppLocalization.error(RemoteResourceCleanupError.capacityExceeded, language: language)
            XCTAssertEqual(message, AppLocalization.string("error.remoteCleanupBacklog", language: language))
            XCTAssertFalse(message.hasPrefix("error.remoteCleanupBacklog"))
        }
    }

}
