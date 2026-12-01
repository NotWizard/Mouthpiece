import Foundation
import XCTest
@testable import Mouthpiece

final class RecordedAudioBufferTests: XCTestCase {
    func testSlowReaderRetainsEveryByteWithoutDuplicatingStartupPrefix() {
        let buffer = RecordedAudioBuffer()
        let prefix = Data(repeating: 17, count: 640)
        let tail = Data(repeating: 91, count: 32_000)
        buffer.append(prefix, rms: 0.1)
        let first = buffer.chunk(at: 0)
        buffer.append(tail, rms: 0.1)
        var streamed = first
        while streamed.count < buffer.count { streamed.append(buffer.chunk(at: streamed.count)) }
        let recorded = buffer.take()
        XCTAssertEqual(streamed, prefix + tail)
        XCTAssertEqual(recorded.pcm, streamed)
        XCTAssertTrue(recorded.gate.speechDetectedEver)
        XCTAssertFalse(buffer.append(prefix, rms: 0.1), "Late callbacks cannot reopen a finished capture")
    }

    func testCaptureLimitRetainsPrefixAndMarksIncomplete() {
        let buffer = RecordedAudioBuffer(maximumBytes: 640)
        XCTAssertTrue(buffer.append(Data(repeating: 3, count: 640), rms: 0.1))
        XCTAssertFalse(buffer.append(Data(repeating: 4, count: 640), rms: 0.1))
        XCTAssertTrue(buffer.incomplete)
        XCTAssertEqual(buffer.take().pcm, Data(repeating: 3, count: 640))
    }

    func testExplicitDiscardRejectsDelayedProducer() {
        let buffer = RecordedAudioBuffer()
        buffer.append(Data(repeating: 4, count: 640), rms: 0.1)
        buffer.discard()
        XCTAssertFalse(buffer.append(Data(repeating: 5, count: 640), rms: 0.1))
        XCTAssertTrue(buffer.take().pcm.isEmpty)
    }
}
