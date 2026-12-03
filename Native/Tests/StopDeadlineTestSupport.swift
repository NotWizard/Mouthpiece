import Foundation
import XCTest

/// Advances only when the test has observed the phase whose deadline it exercises.
final class StopDeadlineTestClock: @unchecked Sendable {
    let armed = XCTestExpectation(description: "Stop watchdog is waiting on the test clock")
    private let lock = NSLock()
    private var timeout: Duration?
    private var result: Result<Void, Error>?
    private var continuation: CheckedContinuation<Void, Error>?
    var requestedTimeout: Duration? { lock.withLock { timeout } }

    func sleep(for timeout: Duration) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = lock.withLock { () -> Result<Void, Error>? in
                    self.timeout = timeout
                    if let result = self.result { return result }
                    self.continuation = continuation
                    return nil
                }
                armed.fulfill()
                if let result { continuation.resume(with: result) }
            }
        } onCancel: { self.cancel() }
    }

    func expire() { resolve(.success(())) }
    func cancel() { resolve(.failure(CancellationError())) }

    private func resolve(_ result: Result<Void, Error>) {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard self.result == nil else { return nil }
            self.result = result
            defer { continuation = nil }
            return continuation
        }
        waiter?.resume(with: result)
    }
}

/// A real URLProtocol entry that holds bytes without blocking a URLSession thread or lock.
final class StopDeadlineHeldResponse: @unchecked Sendable {
    let entered = XCTestExpectation(description: "Reasoning HTTP request entered the fixture")
    let cancelled = XCTestExpectation(description: "Timed-out reasoning HTTP request was cancelled")
    let delivered = XCTestExpectation(description: "Late response callback attempt finished")
    private let id = UUID().uuidString
    private let body: String
    private let lock = NSLock()
    private let deliveryQueue = DispatchQueue(label: "Mouthpiece.stop-deadline-response")
    private var held: [StopDeadlineURLProtocol] = []
    private var released = false
    private var sawCancellation = false
    private var count = 0
    private var callbackCount = 0
    var requestCount: Int { lock.withLock { count } }
    var deliveredCallbackCount: Int { lock.withLock { callbackCount } }

    init(body: String) { self.body = body }

    func makeSession() -> URLSession {
        StopDeadlineURLProtocol.register(self, id: id)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StopDeadlineURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Stop-Deadline-Fixture": id]
        return URLSession(configuration: configuration)
    }

    func unregister() { StopDeadlineURLProtocol.unregister(id) }

    fileprivate func hold(_ request: StopDeadlineURLProtocol) {
        let alreadyReleased = lock.withLock {
            count += 1
            if released { return true }
            held.append(request)
            return false
        }
        entered.fulfill()
        if alreadyReleased { deliver(request) }
    }

    fileprivate func recordCancellation() {
        let first = lock.withLock {
            guard !sawCancellation else { return false }
            sawCancellation = true
            return true
        }
        if first { cancelled.fulfill() }
    }

    func release() {
        let requests = lock.withLock {
            released = true
            defer { held.removeAll() }
            return held
        }
        requests.forEach(deliver)
    }

    private func deliver(_ request: StopDeadlineURLProtocol) {
        deliveryQueue.async {
            // Deliberately offer the late bytes even after stopLoading, like an uncooperative transport.
            if request.deliver(self.body) { self.lock.withLock { self.callbackCount += 1 } }
            self.delivered.fulfill()
        }
    }
}

private final class StopDeadlineURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responses: [String: StopDeadlineHeldResponse] = [:]
    private let clientLock = NSLock()
    private var heldClient: (any URLProtocolClient)?
    static func register(_ response: StopDeadlineHeldResponse, id: String) { lock.withLock { responses[id] = response } }
    static func unregister(_ id: String) { _ = lock.withLock { responses.removeValue(forKey: id) } }
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var response: StopDeadlineHeldResponse? {
        let id = request.value(forHTTPHeaderField: "X-Stop-Deadline-Fixture") ?? ""
        return Self.lock.withLock { Self.responses[id] }
    }

    override func startLoading() {
        guard let response else { client?.urlProtocol(self, didFailWithError: URLError(.cancelled)); return }
        clientLock.withLock { heldClient = client }
        response.hold(self)
    }

    override func stopLoading() { response?.recordCancellation() }

    fileprivate func deliver(_ body: String) -> Bool {
        // Keep the entry-time client until this one late delivery, then release it.
        guard let client = clientLock.withLock({
            defer { heldClient = nil }
            return heldClient
        }) else { return false }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "text/event-stream"])!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: Data(body.utf8))
        client.urlProtocolDidFinishLoading(self)
        return true
    }
}
