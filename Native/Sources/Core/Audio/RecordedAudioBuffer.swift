import Foundation

/// Owned by one capture session. Audio is retained on the conversion queue,
/// before a UI update or a network send can suspend. Notifications may coalesce;
/// the sender reads every byte through its cursor.
final class RecordedAudioBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let maximumBytes: Int
    private var pcm = Data()
    private var gate = SpeechActivityGate()
    private var closed = false
    private var exceededLimit = false
    private var interrupted = false
    private var level: Float = 0

    init(maximumBytes: Int = 16_000 * 2 * 31 * 60) {
        self.maximumBytes = maximumBytes
    }

    @discardableResult
    func append(_ frame: Data, rms: Double) -> Bool {
        lock.withLock {
            guard !closed else { return false }
            guard frame.count <= maximumBytes - pcm.count else {
                exceededLimit = true
                closed = true
                return false
            }
            pcm.append(frame)
            level = gate.consume(frame, rms: rms).visualLevel
            return true
        }
    }

    var count: Int { lock.withLock { pcm.count } }
    var visualLevel: Float { lock.withLock { level } }
    var overflowed: Bool { lock.withLock { exceededLimit } }
    var incomplete: Bool { lock.withLock { interrupted || exceededLimit } }

    func markIncomplete() { lock.withLock { interrupted = true } }

    func chunk(at offset: Int, maximumCount: Int = 640) -> Data {
        lock.withLock {
            guard offset >= 0, offset < pcm.count else { return Data() }
            return Data(pcm[offset..<min(pcm.count, offset + maximumCount)])
        }
    }

    func take() -> (pcm: Data, gate: SpeechActivityGate) {
        lock.withLock {
            closed = true
            let result = (pcm, gate)
            pcm = Data()
            return result
        }
    }

    func discard() {
        lock.withLock {
            closed = true
            pcm = Data()
        }
    }
}
