import AppKit
import ApplicationServices
import XCTest
@testable import Mouthpiece

final class TextInsertionSafetyTests: XCTestCase {
    func testTimedOutReadCannotStartALateWrite() {
        let attempt = TextInsertionService.AXWriteAttempt()
        guard case .notInserted = attempt.expire() else { return XCTFail("No write was dispatched") }
        XCTAssertFalse(attempt.beginWrite())
    }

    func testTimeoutAfterWriteDispatchIsUncertain() {
        let attempt = TextInsertionService.AXWriteAttempt()
        XCTAssertTrue(attempt.beginWrite())
        guard case .uncertain = attempt.expire() else { return XCTFail("A dispatched write cannot be retried blindly") }
    }

    @MainActor
    func testUncertainLiveWriteNeverRetriesCapturedElement() async {
        let service = TextInsertionService()
        let element = AXUIElementCreateApplication(1)
        let target = TextInsertionTarget(processIdentifier: 1, bundleIdentifier: "fixture", applicationName: "Fixture",
                                         focusedElement: element)
        var writes = 0
        do {
            _ = try await service.insertViaAccessibilityPreferringLiveFocus("fixture", into: target,
                readFocusedElement: { _ in (element, .success) }, write: { _, _ in
                    writes += 1
                    return .uncertain
                })
            XCTFail("Uncertain writes must not fall through to paste")
        } catch TextInsertionError.insertionUncertain {
            XCTAssertEqual(writes, 1)
        } catch { XCTFail("Unexpected error: \(error)") }
    }
}
