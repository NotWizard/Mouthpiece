import AppKit
import XCTest
@testable import Mouthpiece

@MainActor
final class TextInsertionClipboardTests: XCTestCase {
    func testSlowReadTimeoutDoesNotBlockMainActorOrWriteLate() async {
        let board = makeBoard()
        let snapshot = originalSnapshot(board)
        let started = expectation(description: "Background reader started")
        let returned = expectation(description: "Timed-out read eventually returned")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let reader = ClipboardSnapshotReader(timeout: .milliseconds(40)) { _ in
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            _ = release.wait(timeout: .now() + 3)
            returned.fulfill()
            return snapshot
        }
        let service = makeService(reader)
        let operation = Task { try await service.prepareClipboardForPaste("dictation", pasteboard: board) }
        await fulfillment(of: [started], timeout: 1)
        XCTAssertEqual(board.string(forType: .string), "original")
        do {
            _ = try await operation.value
            XCTFail("Timed-out reads must not authorize a write")
        } catch TextInsertionError.clipboardUnavailable {} catch { XCTFail("Unexpected error: \(error)") }
        release.signal()
        await fulfillment(of: [returned], timeout: 1)
        XCTAssertEqual(board.changeCount, snapshot.changeCount)
        XCTAssertEqual(board.string(forType: .string), "original")
    }

    func testCancellationReturnsBeforeReadAndPreservesPreviousRestore() async throws {
        let board = makeBoard()
        let counter = ClipboardReadCounter()
        let started = expectation(description: "Second read is blocked")
        let returned = expectation(description: "Cancelled read returned")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let reader = ClipboardSnapshotReader(timeout: .seconds(5)) { name in
            if counter.increment() == 1 { return ClipboardSnapshotReader.systemRead(name) }
            started.fulfill()
            _ = release.wait(timeout: .now() + 3)
            let snapshot = ClipboardSnapshotReader.systemRead(name)
            returned.fulfill()
            return snapshot
        }
        let service = makeService(reader)
        let target = TextInsertionTarget(processIdentifier: 1, bundleIdentifier: "fixture.terminal", applicationName: "Fixture")
        try await service.paste("first", into: target, pasteboard: board, validate: {}, postEvents: {})
        let operation = Task { try await service.prepareClipboardForPaste("second", pasteboard: board) }
        await fulfillment(of: [started], timeout: 1)
        let began = ContinuousClock.now
        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("Cancellation must finish without waiting for the provider")
        } catch is CancellationError {}
        XCTAssertLessThan(began.duration(to: .now), .seconds(1))
        service.flushPendingRestore()
        XCTAssertEqual(board.string(forType: .string), "original", "Cancelling the new read must preserve the previous restore")
        let restoredCount = board.changeCount
        release.signal()
        await fulfillment(of: [returned], timeout: 1)
        XCTAssertEqual(board.changeCount, restoredCount)
        XCTAssertEqual(board.string(forType: .string), "original")
    }

    func testTimedOutReadsKeepActualConcurrencySlotsUntilReturned() async {
        let started = expectation(description: "Only two reads enter the provider")
        started.expectedFulfillmentCount = 2
        started.assertForOverFulfill = true
        let returned = expectation(description: "Both reads return")
        returned.expectedFulfillmentCount = 2
        let count = ClipboardReadCounter()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); release.signal() }
        let reader = ClipboardSnapshotReader(maxConcurrent: 2, timeout: .milliseconds(40)) { _ in
            _ = count.increment()
            started.fulfill()
            _ = release.wait(timeout: .now() + 3)
            returned.fulfill()
            return ClipboardSnapshot(items: [], changeCount: 0)
        }
        let first = Task { try? await reader.snapshot(named: "fake-first") }
        let second = Task { try? await reader.snapshot(named: "fake-second") }
        await fulfillment(of: [started], timeout: 1)
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertNil(firstResult)
        XCTAssertNil(secondResult)
        do {
            _ = try await reader.snapshot(named: "fake-third")
            XCTFail("A timeout must not free a still-blocked provider slot")
        } catch TextInsertionError.clipboardUnavailable {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(count.value, 2)
        release.signal()
        release.signal()
        await fulfillment(of: [returned], timeout: 1)
    }

    func testUserCopyDuringReadIsNeverOverwritten() async {
        let board = makeBoard()
        let snapshot = originalSnapshot(board)
        let started = expectation(description: "Read is pending")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let reader = ClipboardSnapshotReader(timeout: .seconds(5)) { _ in
            started.fulfill()
            _ = release.wait(timeout: .now() + 3)
            return snapshot
        }
        let service = makeService(reader)
        let operation = Task { try await service.prepareClipboardForPaste("dictation", pasteboard: board) }
        await fulfillment(of: [started], timeout: 1)
        board.clearContents()
        board.setString("new user copy", forType: .string)
        let count = board.changeCount
        release.signal()
        do {
            _ = try await operation.value
            XCTFail("A changed pasteboard must invalidate the snapshot")
        } catch TextInsertionError.clipboardUnavailable {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(board.changeCount, count)
        XCTAssertEqual(board.string(forType: .string), "new user copy")
    }

    func testSupersededPreparationCannotWriteAfterNewerRequest() async throws {
        let board = makeBoard()
        let snapshot = originalSnapshot(board)
        let started = expectation(description: "First read is pending")
        let release = DispatchSemaphore(value: 0)
        let counter = ClipboardReadCounter()
        defer { release.signal() }
        let reader = ClipboardSnapshotReader(timeout: .seconds(5)) { _ in
            if counter.increment() == 1 {
                started.fulfill()
                _ = release.wait(timeout: .now() + 3)
            }
            return snapshot
        }
        let service = makeService(reader)
        let first = Task { try await service.prepareClipboardForPaste("old", pasteboard: board) }
        await fulfillment(of: [started], timeout: 1)
        _ = try await service.prepareClipboardForPaste("new", pasteboard: board)
        let count = board.changeCount
        release.signal()
        do {
            _ = try await first.value
            XCTFail("The superseded request must lose its write permission")
        } catch is CancellationError {}
        XCTAssertEqual(board.changeCount, count)
        XCTAssertEqual(board.string(forType: .string), "new")
    }

    func testCancellationAtCommitRevokesClipboardWrite() async {
        let board = makeBoard()
        let service = makeService(ClipboardSnapshotReader())
        let count = board.changeCount
        let operation = Task {
            try await service.prepareClipboardForPaste("dictation", pasteboard: board) {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await operation.value
            XCTFail("Cancelled preparation cannot commit a clipboard write")
        } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(board.changeCount, count)
        XCTAssertEqual(board.string(forType: .string), "original")
    }

    private func makeBoard() -> NSPasteboard {
        let board = NSPasteboard.withUniqueName()
        board.clearContents()
        board.setString("original", forType: .string)
        return board
    }

    private func originalSnapshot(_ board: NSPasteboard) -> ClipboardSnapshot {
        ClipboardSnapshot(items: [[.string: Data("original".utf8)]], changeCount: board.changeCount)
    }

    private func makeService(_ reader: ClipboardSnapshotReader) -> TextInsertionService {
        let service = TextInsertionService(clipboardReader: reader)
        service.secureInputActive = { false }
        return service
    }
}

private final class ClipboardReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
}
