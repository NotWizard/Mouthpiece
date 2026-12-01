import Foundation

/// A bounded response channel over inherited pipes. There is no listening port,
/// filesystem socket, or credential exposed to another local process.
final class LocalProcessChannel: @unchecked Sendable {
    let input = Pipe()
    let output = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    private var failure: Error?
    private var pending: (UUID, CheckedContinuation<Data, Error>)?

    init() {
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                self?.fail(LocalModelRuntimeError.invalidResponse("Local process closed its response channel."))
                return
            }
            self?.receive(data)
        }
    }

    deinit { output.fileHandleForReading.readabilityHandler = nil }

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async { [input] in
                do {
                    try input.fileHandleForWriting.write(contentsOf: data)
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func nextLine(timeout: TimeInterval) async throws -> Data {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let failure {
                    lock.unlock()
                    continuation.resume(throwing: failure)
                } else if let newline = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    lock.unlock()
                    continuation.resume(returning: line)
                } else {
                    precondition(pending == nil, "Only one local inference may read at a time")
                    pending = (id, continuation)
                    lock.unlock()
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                        self?.timeOut(id)
                    }
                }
            }
        } onCancel: {
            self.fail(CancellationError())
        }
    }

    func fail(_ error: Error) {
        lock.lock()
        failure = error
        let waiter = pending?.1
        pending = nil
        buffer.removeAll()
        lock.unlock()
        waiter?.resume(throwing: error)
    }

    private func timeOut(_ id: UUID) {
        lock.lock()
        guard pending?.0 == id else { lock.unlock(); return }
        let error = LocalModelRuntimeError.invalidResponse("Local process response timed out.")
        failure = error
        let waiter = pending?.1
        pending = nil
        lock.unlock()
        waiter?.resume(throwing: error)
    }

    private func receive(_ data: Data) {
        lock.lock()
        guard failure == nil else { lock.unlock(); return }
        guard buffer.count + data.count <= 1_048_576 else {
            lock.unlock()
            fail(LocalModelRuntimeError.invalidResponse("Local response exceeded its size limit."))
            return
        }
        buffer.append(data)
        if let waiter = pending?.1, let newline = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            pending = nil
            lock.unlock()
            waiter.resume(returning: line)
        } else { lock.unlock() }
    }
}

final class LocalProcessLog: @unchecked Sendable {
    let pipe = Pipe()
    private let lock = NSLock()
    private var bytes = Data()
    init() {
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            self?.append(data)
        }
    }
    deinit { pipe.fileHandleForReading.readabilityHandler = nil }
    private func append(_ data: Data) {
        lock.lock()
        bytes.append(data)
        if bytes.count > 16_384 { bytes = Data(bytes.suffix(16_384)) }
        lock.unlock()
    }
    var tail: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: bytes.suffix(600), as: UTF8.self)
    }
}
