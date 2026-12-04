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

    func testTimeoutRestoresPasteFallbackAndPreventsAnotherLateWrite() {
        let attempt = TextInsertionService.AXWriteAttempt()
        XCTAssertTrue(attempt.beginWrite())
        guard case .notInserted = attempt.expire() else { return XCTFail("Restore the original paste fallback") }
        XCTAssertFalse(attempt.beginWrite())
    }
}
