import Foundation
import XCTest
@testable import Mouthpiece

@MainActor
final class LearningRequestTraceTests: XCTestCase {
    func testOnlyAdoptedAttemptIsCountedAndSealedLedgerRejectsLateCallbacks() {
        let ledger = makeLedger()
        let first = ledger.trace(stage: "asr")
        let fallback = ledger.trace(stage: "asr")
        submit(first, terms: ["First"])
        first.adopt()
        submit(fallback, terms: ["Fallback"])
        fallback.adopt()
        let snapshot = ledger.snapshot(seal: true)
        XCTAssertEqual(snapshot.requests.map(\.adopted), [false, true])
        XCTAssertTrue(snapshot.requests[1].completed)
        submit(first, terms: ["Late"])
        first.adopt()
        XCTAssertEqual(ledger.snapshot(), snapshot)
    }

    func testPartialAndDiscardedAttemptsCannotBecomeCompletedObservations() {
        let ledger = makeLedger()
        let trace = ledger.trace(stage: "asr")
        submit(trace, terms: ["Example"])
        trace.adopt(completed: false)
        XCTAssertTrue(ledger.snapshot().requests[0].adopted)
        XCTAssertFalse(ledger.snapshot().requests[0].completed)
        ledger.discard()
        submit(trace, terms: ["Late"])
        trace.adopt()
        XCTAssertTrue(ledger.snapshot().requests.isEmpty)
    }

    func testContextSeparatesPrivateProcessingSettingsWithoutStoringThem() {
        var settings = AppSettings()
        settings.customPrompt = "SYNTHETIC PRIVATE INSTRUCTION"
        settings.correctionLearningEnabled = true
        let id = UUID(), epoch = UUID(), start = Date()
        let before = LearningRequestLedger.makeContext(sessionID: id, startedAt: start, settings: settings, target: nil, epoch: epoch)
        settings.customPrompt += " CHANGED"
        let after = LearningRequestLedger.makeContext(sessionID: id, startedAt: start, settings: settings, target: nil, epoch: epoch)
        XCTAssertNotEqual(before.reasoningConfiguration, after.reasoningConfiguration)
        XCTAssertFalse(before.reasoningConfiguration.contains("PRIVATE"))
        XCTAssertEqual(before.originSessionID, id)
        XCTAssertEqual(before.learningEpoch, epoch)
        settings.cloudTranscriptionProvider = "custom"
        settings.cloudTranscriptionBaseURL = "https://first-fixture.invalid"
        let firstEndpoint = LearningRequestLedger.makeContext(sessionID: id, startedAt: start, settings: settings, target: nil, epoch: epoch)
        settings.cloudTranscriptionBaseURL = "https://second-fixture.invalid"
        let secondEndpoint = LearningRequestLedger.makeContext(sessionID: id, startedAt: start, settings: settings, target: nil, epoch: epoch)
        XCTAssertNotEqual(firstEndpoint.reasoningConfiguration, secondEndpoint.reasoningConfiguration)
        XCTAssertFalse(firstEndpoint.reasoningConfiguration.contains("fixture.invalid"))
        settings.useReasoningModel = false
        settings.translationEnabled = false
        let withoutCleanup = LearningRequestLedger.processingConfiguration(settings)
        settings.customPrompt = "Inactive prompt must not split recovery observations"
        settings.reasoningModel = "unused-model"
        XCTAssertEqual(LearningRequestLedger.processingConfiguration(settings), withoutCleanup)
    }

    func testDeepgramAttributionMatchesFinalURLAndReportsOmittedTerms() async throws {
        let (session, fixtureID) = makeSession()
        let ledger = makeLedger()
        var config = configuration(provider: "deepgram", ledger: ledger)
        config.preferredTerms = (0..<100).map { "SyntheticTerminology\($0)" }
        _ = try await BatchTranscriptionClient(session: session).transcribe(wavData: wav(), configuration: config)
        let request = try XCTUnwrap(TraceURLProtocol.requests(fixtureID).first)
        let actual = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems?
            .filter { $0.name == "keyterm" }.compactMap(\.value) ?? []
        let record = try XCTUnwrap(ledger.snapshot().requests.first)
        XCTAssertEqual(record.vocabulary.terms, actual)
        XCTAssertEqual(record.requestedModel, "nova-3")
        XCTAssertGreaterThan(record.vocabulary.omittedCount, 0)
        XCTAssertFalse(record.adopted, "Successful HTTP alone is not adoption by the coordinator")
    }

    func testBailianAttributionMatchesInlineVocabularyAndActualFallbackModel() async throws {
        let (session, fixtureID) = makeSession()
        let ledger = makeLedger()
        var config = configuration(provider: "bailian", ledger: ledger)
        config.model = "fun-asr-realtime"
        config.preferredTerms = ["Mouthpiece", " mouthpiece ", String(repeating: "词", count: 16), "valid"]
        _ = try await BatchTranscriptionClient(session: session).transcribe(wavData: wav(), configuration: config)
        let body = try XCTUnwrap(TraceURLProtocol.bodies(fixtureID).first)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let actual = ((payload["parameters"] as? [String: Any])?["vocabulary"] as? [String: Int])?.keys.sorted()
        let record = try XCTUnwrap(ledger.snapshot().requests.first)
        XCTAssertEqual(record.vocabulary.terms, actual)
        XCTAssertEqual(record.requestedModel, payload["model"] as? String)
        XCTAssertEqual(record.vocabulary.omittedCount, 1)
    }

    func testOpenAIAttributionIncludesPromptTermsBeyondKeywordLimit() async throws {
        let (session, fixtureID) = makeSession()
        let ledger = makeLedger()
        var config = configuration(provider: "openai", ledger: ledger)
        config.model = "gpt-transcribe"
        config.preferredTerms = (0..<110).map { "term\($0)" }
        config.prompt = config.preferredTerms.joined(separator: ", ")
        _ = try await BatchTranscriptionClient(session: session).transcribe(wavData: wav(), configuration: config)
        let body = String(decoding: try XCTUnwrap(TraceURLProtocol.bodies(fixtureID).first), as: UTF8.self)
        XCTAssertTrue(body.contains(try XCTUnwrap(config.prompt)))
        let record = try XCTUnwrap(ledger.snapshot().requests.first)
        XCTAssertEqual(record.vocabulary.terms, config.preferredTerms, "The prompt's vocabulary order is part of its snapshot")
        XCTAssertEqual(record.vocabulary.omittedCount, 0)
        XCTAssertEqual(record.vocabulary.mechanism, "prompt+keywords")
    }

    func testMistralAttributionMatchesLimitedRepeatedContextFields() async throws {
        let (session, fixtureID) = makeSession()
        let ledger = makeLedger()
        var config = configuration(provider: "mistral", ledger: ledger)
        config.model = "fixture-mistral"
        config.preferredTerms = [" first ", "first"] + (0..<115).map { "term\($0)" }
        _ = try await BatchTranscriptionClient(session: session).transcribe(wavData: wav(), configuration: config)
        let body = String(decoding: try XCTUnwrap(TraceURLProtocol.bodies(fixtureID).first), as: UTF8.self)
        let record = try XCTUnwrap(ledger.snapshot().requests.first)
        XCTAssertEqual(body.components(separatedBy: "name=\"context_bias\"").count - 1, 100)
        XCTAssertEqual(record.vocabulary.terms.count, 100)
        XCTAssertEqual(record.vocabulary.terms.first, "first")
        XCTAssertEqual(record.vocabulary.omittedCount, 16)
        XCTAssertEqual(record.vocabulary.mechanism, "context_bias")
        for term in record.vocabulary.terms { XCTAssertTrue(body.contains("\r\n\r\n" + term + "\r\n")) }
    }

    func testRevokedSubmissionCreatesNoRequestOrAttribution() async throws {
        let (session, fixtureID) = makeSession()
        let ledger = makeLedger()
        var config = configuration(provider: "deepgram", ledger: ledger)
        config.requestAuthorization = RequestAuthorization { false }
        do {
            _ = try await BatchTranscriptionClient(session: session).transcribe(wavData: wav(), configuration: config)
            XCTFail("Revoked requests must fail")
        } catch is CancellationError {}
        XCTAssertTrue(TraceURLProtocol.requests(fixtureID).isEmpty)
        XCTAssertTrue(ledger.snapshot().requests.isEmpty)
    }

    func testReasoningAttributionUsesBoundedSystemTermsForAllProtocols() async throws {
        for provider in ["openai", "anthropic", "gemini"] {
            let (session, fixtureID) = makeSession()
            let ledger = makeLedger()
            var settings = AppSettings()
            settings.useReasoningModel = true
            settings.reasoningProvider = provider
            settings.reasoningModel = "synthetic-model"
            settings.terminologyProfile.preferredTerms = (0..<205).map { "term\($0)" }
            let credentials = InMemoryCredentialStore()
            try await credentials.write("synthetic-key", for: provider == "anthropic" ? .anthropic : provider == "gemini" ? .gemini : .openAI)
            let result = try await ReasoningService(keychain: credentials, session: session).process(
                "SYNTHETIC", settings: settings, target: nil, requestTrace: ledger.trace(stage: "reasoning"))
            XCTAssertEqual(result, "synthetic result")
            let record = try XCTUnwrap(ledger.snapshot().requests.first)
            XCTAssertEqual(record.vocabulary.terms.count, 200)
            XCTAssertEqual(record.vocabulary.omittedCount, 5)
            let body = String(decoding: try XCTUnwrap(TraceURLProtocol.bodies(fixtureID).first), as: UTF8.self)
            XCTAssertTrue(body.contains("term199"))
            XCTAssertFalse(body.contains("term204"))
            XCTAssertEqual(record.requestedModel, "synthetic-model")
        }
    }

    func testRevokedWebSocketSubmissionRecordsNothing() async throws {
        let (session, _) = makeSession()
        let socket = session.webSocketTask(with: URL(string: "wss://trace.invalid/socket")!)
        defer { socket.cancel(with: .goingAway, reason: nil) }
        let ledger = makeLedger()
        let trace = ledger.trace(stage: "asr")
        do {
            try await socket.send(.string("synthetic configuration"), authorization: RequestAuthorization { false }, onSubmit: {
                trace.submitted(provider: "fixture", model: "fixture", language: nil,
                    terms: ["Example"], requestedTerms: ["Example"], mechanism: "context")
            })
            XCTFail("Revoked websocket submission must fail before recording or sending")
        } catch is CancellationError {}
        XCTAssertTrue(ledger.snapshot().requests.isEmpty)
    }

    func testRecoveryPublicationRejectsOlderClearAndOlderPhase() {
        let suite = "com.mouthpiece.recovery-sequence.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let environment = AppEnvironment(bootstrap: false, settingsRepository: SettingsRepository(defaults: defaults))
        var snapshot = RecoverySnapshot(id: UUID(), originSessionID: UUID(), createdAt: .now,
            expiresAt: Date().addingTimeInterval(300), durationSeconds: 1, isPartial: false, failureMessage: "synthetic")
        environment.applyRecoverySnapshot(snapshot, revision: 2)
        environment.applyRecoverySnapshot(nil, revision: 1)
        XCTAssertEqual(environment.recovery?.id, snapshot.id)
        snapshot.phase = .preview
        snapshot.previewText = "synthetic preview"
        environment.applyRecoverySnapshot(snapshot, revision: 4)
        snapshot.phase = .available
        snapshot.previewText = nil
        environment.applyRecoverySnapshot(snapshot, revision: 3)
        XCTAssertEqual(environment.recovery?.phase, .preview)
        environment.applyRecoverySnapshot(nil, revision: 5)
        XCTAssertNil(environment.recovery)
    }

    private func makeLedger() -> LearningRequestLedger {
        LearningRequestLedger(context: LearningSessionContext(originSessionID: UUID(), startedAt: .now,
            learningEnabled: true, reasoningConfiguration: "synthetic"))
    }

    private func submit(_ trace: LearningRequestTrace, terms: [String]) {
        trace.submitted(provider: "fixture", model: "fixture", language: "en", terms: terms,
                        requestedTerms: terms, mechanism: "fixture")
    }

    private func configuration(provider: String, ledger: LearningRequestLedger) -> BatchTranscriptionConfiguration {
        BatchTranscriptionConfiguration(provider: provider, endpoint: URL(string: "https://trace.invalid/asr")!,
            apiKey: "synthetic-key", model: "", language: "en", prompt: nil, requestTrace: ledger.trace(stage: "asr"))
    }

    private func wav() -> Data { WAVEncoder.pcm16Mono(Data(repeating: 1, count: 640)) }

    private func makeSession() -> (URLSession, String) {
        let id = UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TraceURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Trace-Fixture": id]
        let session = URLSession(configuration: config)
        addTeardownBlock { session.invalidateAndCancel(); TraceURLProtocol.remove(id) }
        return (session, id)
    }
}

private final class TraceURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var captured: [String: [(URLRequest, Data)]] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    static func requests(_ id: String) -> [URLRequest] { lock.withLock { captured[id, default: []].map(\.0) } }
    static func bodies(_ id: String) -> [Data] { lock.withLock { captured[id, default: []].map(\.1) } }
    static func remove(_ id: String) { lock.withLock { _ = captured.removeValue(forKey: id) } }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(buffer, count: count)
            }
        }
        if let id = request.value(forHTTPHeaderField: "X-Trace-Fixture") {
            Self.lock.withLock { Self.captured[id, default: []].append((request, body)) }
        }
        let url = request.url!
        let response: String
        if url.path.contains("chat/completions") {
            response = "data: {\"choices\":[{\"delta\":{\"content\":\"synthetic result\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
        } else if url.host == "api.anthropic.com" {
            response = #"{"content":[{"type":"text","text":"synthetic result"}],"stop_reason":"end_turn"}"#
        } else if url.host == "generativelanguage.googleapis.com" {
            response = #"{"candidates":[{"content":{"parts":[{"text":"synthetic result"}]},"finishReason":"STOP"}]}"#
        } else if url.host == "api.deepgram.com" {
            response = #"{"results":{"channels":[{"alternatives":[{"transcript":"synthetic result"}]}]}}"#
        } else {
            response = #"{"text":"synthetic result","output":{"text":"synthetic result"}}"#
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(response.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
