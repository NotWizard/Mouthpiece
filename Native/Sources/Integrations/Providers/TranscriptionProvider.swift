import Foundation

struct RealtimeTranscriptionConfiguration: Equatable, Sendable {
    var apiKey: String
    var model: String
    var sampleRate: Int
    var language: String?
    var silenceDurationMilliseconds: Int
    var preferredTerms: [String]
    var requestAuthorization: RequestAuthorization?
    var requestTrace: LearningRequestTrace?

    init(
        apiKey: String,
        model: String = BailianRealtimeProvider.defaultModel,
        sampleRate: Int = 16_000,
        language: String? = nil,
        silenceDurationMilliseconds: Int = 400,
        preferredTerms: [String] = [],
        requestAuthorization: RequestAuthorization? = nil,
        requestTrace: LearningRequestTrace? = nil
    ) {
        self.apiKey = apiKey
        self.model = model
        self.sampleRate = sampleRate
        self.language = language == "auto" ? nil : language
        self.silenceDurationMilliseconds = max(200, silenceDurationMilliseconds)
        self.preferredTerms = preferredTerms
        self.requestAuthorization = requestAuthorization
        self.requestTrace = requestTrace
    }
}

enum RealtimeTranscriptionEvent: Equatable, Sendable {
    case partial(stable: String, active: String)
    case final(String)
    case speechStarted
    case sessionFinished(String)
    case error(String)
}

protocol RealtimeTranscriptionProvider: Sendable {
    func connect(
        configuration: RealtimeTranscriptionConfiguration,
        onEvent: @escaping @Sendable (RealtimeTranscriptionEvent) -> Void
    ) async throws
    func send(pcm16: Data) async throws
    func finish() async throws -> String
    func cancel() async
}

enum RealtimeSocketError: LocalizedError {
    case receiveTimedOut

    var errorDescription: String? {
        "The realtime transcription server stopped responding."
    }
}

struct RealtimeIncompleteError: LocalizedError, Sendable {
    let partialText: String
    let reason: String
    var errorDescription: String? { "The realtime transcript is incomplete: \(reason)" }
}

// Non-Bailian realtime providers used to borrow BailianRealtimeError, which
// showed "Alibaba Bailian" in errors coming from Deepgram or AssemblyAI.
enum RealtimeProviderError: LocalizedError, Equatable {
    case missingAPIKey(provider: String)
    case timedOut(provider: String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey(let provider): "\(provider) API key is required."
        case .timedOut(let provider): "\(provider) realtime connection timed out."
        }
    }
}

extension URLSessionWebSocketTask {
    // A half-dead connection leaves receive() waiting forever with no error,
    // and receive() may ignore Task cancellation, so race it against a
    // deadline and abandon the loser; the abandoned receive settles once the
    // caller closes the socket.
    func receive(timeout: Duration) async throws -> Message {
        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var result: Result<Message, Error>?
            private var continuation: CheckedContinuation<Message, Error>?
            func install(_ continuation: CheckedContinuation<Message, Error>) {
                lock.lock()
                if let result { lock.unlock(); continuation.resume(with: result) }
                else { self.continuation = continuation; lock.unlock() }
            }
            @discardableResult func resolve(_ result: Result<Message, Error>) -> Bool {
                lock.lock()
                guard self.result == nil else { lock.unlock(); return false }
                self.result = result
                let continuation = self.continuation
                self.continuation = nil
                lock.unlock()
                continuation?.resume(with: result)
                return true
            }
        }
        let gate = Gate()
        return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            gate.install(continuation)
            let timer = Task {
                do { try await Task.sleep(for: timeout) } catch { return }
                if gate.resolve(.failure(RealtimeSocketError.receiveTimedOut)) {
                    self.cancel(with: .goingAway, reason: nil)
                }
            }
            Task {
                do {
                    let message = try await self.receive()
                    if gate.resolve(.success(message)) {
                        timer.cancel()
                    }
                } catch {
                    if gate.resolve(.failure(error)) {
                        timer.cancel()
                    }
                }
            }
        }
        } onCancel: {
            gate.resolve(.failure(CancellationError()))
            self.cancel(with: .goingAway, reason: nil)
        }
    }
}

struct BatchTranscriptionConfiguration: Sendable {
    var provider: String
    var endpoint: URL
    var apiKey: String
    var model: String
    var language: String?
    var prompt: String?
    var authorizationHeader = "Authorization"
    var authorizationPrefix = "Bearer "
    /// Immediate hot-word terms. Only the Bailian branch consumes these: the
    /// flash HTTP endpoint accepts the same inline vocabulary object as the
    /// realtime channel, so hot words stay alive during batch fallback. Other
    /// providers keep using `prompt`.
    var preferredTerms: [String] = []
    var requestAuthorization: RequestAuthorization?
    var requestTrace: LearningRequestTrace?
}
