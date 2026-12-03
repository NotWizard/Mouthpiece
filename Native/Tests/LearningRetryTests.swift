import ApplicationServices
import SQLite3
import XCTest
@testable import Mouthpiece

@MainActor
final class LearningRetryTests: XCTestCase {
    private var latestDatabaseURL: URL?

    private func repository() throws -> HistoryRepository {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("history.db")
        latestDatabaseURL = url
        let repository = try HistoryRepository(databaseURL: url)
        addTeardownBlock {
            try await repository.close()
            try FileManager.default.removeItem(at: directory)
        }
        return repository
    }

    private func sql(_ command: String, at url: URL) throws {
        var connection: OpaquePointer?
        guard sqlite3_open(url.path, &connection) == SQLITE_OK else { throw HistoryRepositoryError.closed }
        defer { sqlite3_close(connection) }
        guard sqlite3_exec(connection, command, nil, nil, nil) == SQLITE_OK else { throw HistoryRepositoryError.closed }
    }

    private func seed(_ repository: HistoryRepository, count: Int = 50) async throws -> [CorrectionSample] {
        var samples: [CorrectionSample] = []
        for _ in 0..<count {
            let record = try await repository.save(text: "Mouth peace", rawText: nil)
            let sample = CorrectionSample(id: record.id, original: record.text, corrected: "Mouthpiece",
                                          timestamp: record.timestamp, application: "Retry fixture")
            try await repository.saveCorrectionSample(sample)
            samples.append(sample)
        }
        return samples
    }

    private func controller(_ repository: HistoryRepository, clock: RetryClock, recorder: RetryRecorder) async throws -> CorrectionLearningController {
        let controller = CorrectionLearningController(now: { clock.now() })
        controller.settings.correctionLearningEnabled = true
        try await controller.configure(history: repository) { samples, _, _, permit in
            try await recorder.extract(samples, permit: permit)
        }
        addTeardownBlock { await controller.shutdown() }
        return controller
    }

    func testTransientBudgetSurvivesRestartAndManualRetryResetsIt() async throws {
        let repository = try repository(), clock = RetryClock(), recorder = RetryRecorder()
        _ = try await seed(repository)
        let first = try await controller(repository, clock: clock, recorder: recorder)
        first.analyze()
        await first.waitForAnalysis()
        var state = try await repository.learningRetryState()
        XCTAssertEqual(state?.attempts, 1)
        XCTAssertEqual(state?.nextEligibleAt, clock.now().addingTimeInterval(300))
        await first.shutdown()

        let second = try await controller(repository, clock: clock, recorder: recorder)
        second.analyze()
        await second.waitForAnalysis()
        var calls = await recorder.calls
        XCTAssertEqual(calls, [50])
        clock.advance(300)
        second.analyze()
        await second.waitForAnalysis()
        state = try await repository.learningRetryState()
        XCTAssertEqual(state?.attempts, 2)
        XCTAssertEqual(state?.nextEligibleAt, clock.now().addingTimeInterval(900))
        clock.advance(899)
        second.analyze()
        await second.waitForAnalysis()
        calls = await recorder.calls
        XCTAssertEqual(calls, [50, 50])
        clock.advance(1)
        second.analyze()
        await second.waitForAnalysis()
        XCTAssertTrue(second.automaticRetryPaused)
        await second.shutdown()

        let third = try await controller(repository, clock: clock, recorder: recorder)
        XCTAssertTrue(third.automaticRetryPaused)
        clock.advance(86_400)
        third.analyze()
        await third.waitForAnalysis()
        calls = await recorder.calls
        XCTAssertEqual(calls, [50, 50, 50])
        third.analyze(manual: true)
        await third.waitForAnalysis()
        state = try await repository.learningRetryState()
        XCTAssertEqual(state?.attempts, 1)
        await recorder.setOutcome(.success)
        third.analyze(manual: true)
        await third.waitForAnalysis()
        let pending = try await repository.correctionSamples()
        state = try await repository.learningRetryState()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertNil(state)
        XCTAssertFalse(third.automaticRetryPaused)
    }

    func testPermanentFailurePausesUntilRelevantConfigurationOrCredentialChange() async throws {
        let repository = try repository(), clock = RetryClock(), recorder = RetryRecorder()
        _ = try await seed(repository)
        await recorder.setOutcome(.unauthorized)
        let controller = try await controller(repository, clock: clock, recorder: recorder)
        controller.analyze()
        await controller.waitForAnalysis()
        XCTAssertTrue(controller.automaticRetryPaused)
        clock.advance(86_400)
        controller.analyze()
        await controller.waitForAnalysis()
        var calls = await recorder.calls
        XCTAssertEqual(calls.count, 1)
        controller.settings.uiLanguage = .english
        controller.analyze()
        await controller.waitForAnalysis()
        calls = await recorder.calls
        XCTAssertEqual(calls.count, 1, "Unrelated presentation changes cannot reset the budget")
        controller.settings.reasoningModel = "updated-fixture-model"
        await controller.waitForAnalysis()
        controller.analyze()
        await controller.waitForAnalysis()
        calls = await recorder.calls
        XCTAssertEqual(calls.count, 2)
        controller.analysisConfigurationChanged() // Active provider credential was changed successfully.
        await controller.waitForAnalysis()
        await recorder.setOutcome(.success)
        controller.analyze()
        await controller.waitForAnalysis()
        calls = await recorder.calls
        XCTAssertEqual(calls.count, 3)
        let state = try await repository.learningRetryState()
        XCTAssertNil(state)
    }

    func testClosingModelDuringCredentialWaitSendsNothingAndPreservesCollection() async throws {
        for provider in ["openai", "anthropic", "gemini"] {
            let repository = try repository()
            _ = try await seed(repository, count: 2)
            let entered = expectation(description: "\(provider) waiting for fixture credential")
            let (service, credentials, requestID) = service(entered: entered)
            let controller = CorrectionLearningController()
            addTeardownBlock { await controller.shutdown() }
            controller.settings.correctionLearningEnabled = true
            controller.settings.reasoningProvider = provider
            try await controller.configure(history: repository) { samples, excluded, settings, permit in
                try await service.extractCorrectionTerms(samples: samples, excludedTerms: excluded, settings: settings,
                                                         isAuthorized: { permit.authorizeSubmission() })
            }
            controller.analyze(manual: true)
            await fulfillment(of: [entered], timeout: 2)
            controller.settings.useReasoningModel = false
            await controller.waitForAnalysis()
            let state = try await repository.learningRetryState()
            XCTAssertNil(state, "A credential wait that never submitted does not consume a retry")
            await credentials.release()
            let drained = try await service.process("", settings: controller.settings, target: nil)
            XCTAssertEqual(drained, "")
            XCTAssertEqual(RetryURLProtocol.count(requestID), 0)
            let record = try await repository.save(text: "New locally collected correction", rawText: nil)
            controller.receive(record, target: nil, before: nil)
            await controller.waitForTracking()
            let collected = try await repository.correctionSample(id: record.id)
            XCTAssertNotNil(collected)
            XCTAssertTrue(controller.settings.correctionLearningEnabled)
        }
    }

    func testModelChangeDoesNotCancelAnExistingCorrectionCapture() async throws {
        let entered = expectation(description: "Local capture waiting for snapshot")
        let gate = RetryGate<CorrectionTextSnapshot?>()
        let controller = CorrectionLearningController(snapshotReader: { _, _ in
            entered.fulfill()
            return await gate.wait()
        })
        let repository = try repository()
        addTeardownBlock { await controller.shutdown() }
        controller.settings.correctionLearningEnabled = true
        try await controller.configure(history: repository) { _, _, _, _ in XCTFail("Capture must not call a model"); return [] }
        let record = try await repository.save(text: "Mouth peace", rawText: nil)
        let element = AXUIElementCreateApplication(1)
        let snapshot = CorrectionTextSnapshot(element: element, text: "", selection: NSRange(location: 0, length: 0), hasMarkedText: true)
        controller.receive(record, target: TextInsertionTarget(processIdentifier: 1, bundleIdentifier: "com.fixture", applicationName: "Fixture"), before: snapshot)
        await fulfillment(of: [entered], timeout: 2)
        controller.settings.useReasoningModel = false
        await gate.release(snapshot)
        await controller.waitForTracking()
        let saved = try await repository.correctionSample(id: record.id)
        XCTAssertEqual(saved?.captureOutcome, "composing", "The original observer continues; model changes must not invalidate its generation")
        XCTAssertEqual(saved?.ready, true)
        XCTAssertEqual(controller.captureStatus, "learning.capture.composing")
    }

    func testLivePermitRejectsSubmissionWithoutCancellingTheTask() async throws {
        for provider in ["openai", "anthropic", "gemini"] {
            let repository = try repository()
            let samples = try await seed(repository, count: 2)
            let entered = expectation(description: "\(provider) credential held")
            let (service, credentials, requestID) = service(entered: entered)
            let permit = LearningAnalysisPermit()
            var settings = AppSettings()
            settings.reasoningProvider = provider
            let task = Task {
                try await service.extractCorrectionTerms(samples: samples, excludedTerms: [], settings: settings,
                                                         isAuthorized: { permit.authorizeSubmission() })
            }
            await fulfillment(of: [entered], timeout: 2)
            permit.invalidate()
            await credentials.release()
            do { _ = try await task.value; XCTFail("Revoked learning permission must reject HTTP") }
            catch is CancellationError {}
            XCTAssertFalse(permit.didSubmit)
            XCTAssertEqual(RetryURLProtocol.count(requestID), 0)
        }
    }

    func testShutdownRestoresOnlyAnUnsubmittedReservationAndLateResultCannotOverwriteReset() async throws {
        for submitted in [false, true] {
            let repository = try repository(), clock = RetryClock()
            _ = try await seed(repository)
            let entered = expectation(description: "Held analysis, submitted=\(submitted)")
            let gate = RetryGate<Void>()
            let controller = CorrectionLearningController(now: { clock.now() })
            controller.settings.correctionLearningEnabled = true
            try await controller.configure(history: repository) { _, _, _, permit in
                if submitted { _ = permit.authorizeSubmission() }
                entered.fulfill()
                await gate.wait()
                throw ReasoningServiceError.providerStatus(500)
            }
            controller.analyze()
            await fulfillment(of: [entered], timeout: 2)
            await controller.shutdown()
            var state = try await repository.learningRetryState()
            XCTAssertEqual(state?.attempts, submitted ? 1 : nil)
            let replacement = CorrectionLearningController(now: { clock.now() })
            addTeardownBlock { await replacement.shutdown() }
            replacement.settings.correctionLearningEnabled = true
            try await replacement.configure(history: repository) { _, _, _, permit in
                _ = permit.authorizeSubmission()
                throw CorrectionLearningError.invalidResponse
            }
            replacement.analyze(manual: true)
            await replacement.waitForAnalysis()
            await gate.release(())
            await controller.waitForAnalysis()
            state = try await repository.learningRetryState()
            XCTAssertEqual(state?.attempts, 1)
            XCTAssertEqual(state?.failure, .response, "The old task cannot replace the new owner's budget")
            XCTAssertTrue(replacement.automaticRetryPaused)
        }
    }

    func testHTTPStatusClassificationUsesActualResponseCodes() async throws {
        let repository = try repository()
        let samples = try await seed(repository, count: 2)
        for status in [401, 408, 429, 500, 503] {
            let entered = expectation(description: "Fixture credential \(status)")
            let (service, credentials, requestID) = service(entered: entered, status: status)
            await credentials.release()
            do {
                _ = try await service.extractCorrectionTerms(samples: samples, excludedTerms: [], settings: AppSettings())
                XCTFail("The HTTP fixture must fail")
            } catch {
                XCTAssertEqual(error as? ReasoningServiceError, .providerStatus(status))
                XCTAssertEqual(LearningRetryPolicy.classify(error), status == 401 ? .configuration : .transient)
            }
            await fulfillment(of: [entered], timeout: 1)
            XCTAssertEqual(RetryURLProtocol.count(requestID), 1)
        }
        XCTAssertEqual(LearningRetryPolicy.classify(CorrectionLearningError.invalidResponse), .response)
        XCTAssertEqual(LearningRetryPolicy.classify(ReasoningServiceError.incompleteResponse), .response)
    }

    func testUnsubmittedCancellationRestoresBudgetWithoutOwnerCancellation() async throws {
        let repository = try repository()
        _ = try await seed(repository)
        let controller = CorrectionLearningController()
        addTeardownBlock { await controller.shutdown() }
        controller.settings.correctionLearningEnabled = true
        try await controller.configure(history: repository) { _, _, _, _ in throw CancellationError() }
        controller.analyze()
        await controller.waitForAnalysis()
        let state = try await repository.learningRetryState()
        let pending = try await repository.correctionSamples()
        XCTAssertNil(state)
        XCTAssertEqual(pending.count, 50)
        XCTAssertNil(controller.errorMessage)
    }

    func testFailedBudgetResetCannotResumeNetworkRequests() async throws {
        let repository = try repository(), clock = RetryClock(), recorder = RetryRecorder()
        let url = try XCTUnwrap(latestDatabaseURL)
        _ = try await seed(repository)
        await recorder.setOutcome(.unauthorized)
        let controller = try await controller(repository, clock: clock, recorder: recorder)
        controller.analyze()
        await controller.waitForAnalysis()
        try sql("CREATE TRIGGER reject_retry_reset BEFORE DELETE ON app_metadata WHEN OLD.key='learning_retry_state' BEGIN SELECT RAISE(FAIL,'synthetic reset failure'); END", at: url)
        controller.analysisConfigurationChanged()
        await controller.waitForAnalysis()
        XCTAssertTrue(controller.automaticRetryPaused)
        XCTAssertNotNil(controller.errorMessage)
        controller.analyze()
        await controller.waitForAnalysis()
        var calls = await recorder.calls
        XCTAssertEqual(calls.count, 1)
        let state = try await repository.learningRetryState()
        XCTAssertEqual(state?.failure, .configuration)
        try sql("DROP TRIGGER reject_retry_reset", at: url)
        controller.analysisConfigurationChanged()
        await controller.waitForAnalysis()
        await recorder.setOutcome(.success)
        controller.analyze()
        await controller.waitForAnalysis()
        calls = await recorder.calls
        XCTAssertEqual(calls.count, 2)
    }

    func testDamagedBudgetPausesAnalysisButNotCaptureAndExplicitRetryRecovers() async throws {
        let repository = try repository(), clock = RetryClock(), recorder = RetryRecorder()
        let url = try XCTUnwrap(latestDatabaseURL)
        _ = try await seed(repository)
        try sql("INSERT INTO app_metadata(key,value) VALUES ('learning_retry_state','{broken')", at: url)
        await recorder.setOutcome(.success)
        let controller = try await controller(repository, clock: clock, recorder: recorder)
        XCTAssertTrue(controller.automaticRetryPaused)
        XCTAssertNotNil(controller.errorMessage)
        let record = try await repository.save(text: "Local collection survives damaged retry metadata", rawText: nil)
        controller.receive(record, target: nil, before: nil)
        await controller.waitForTracking()
        await controller.waitForAnalysis()
        let collected = try await repository.correctionSample(id: record.id)
        XCTAssertNotNil(collected)
        var calls = await recorder.calls
        XCTAssertTrue(calls.isEmpty)
        controller.analyze(manual: true)
        await controller.waitForAnalysis()
        calls = await recorder.calls
        XCTAssertEqual(calls, [50])
        XCTAssertFalse(controller.automaticRetryPaused)
        XCTAssertNil(controller.errorMessage)
    }

    func testRetryConfigurationIgnoresUnusedProviderSettingsAndUsesEffectiveModel() {
        var settings = AppSettings()
        settings.reasoningProvider = "openai"
        settings.reasoningModel = ""
        let initial = LearningRetryPolicy.configurationKey(settings)
        settings.reasoningModel = ProviderCatalog.reasoningDefaultModel(for: "openai")
        settings.bailianReasoningEnableThinking.toggle()
        settings.deepseekReasoningEnableThinking.toggle()
        settings.customReasoningEnableThinking.toggle()
        XCTAssertEqual(initial, LearningRetryPolicy.configurationKey(settings))
        settings.reasoningModel = "different-model"
        XCTAssertNotEqual(initial, LearningRetryPolicy.configurationKey(settings))
    }

    private func service(entered: XCTestExpectation, status: Int = 200) -> (ReasoningService, RetryCredentialGate, String) {
        let id = UUID().uuidString
        RetryURLProtocol.register(id, status: status)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RetryURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Learning-Retry-Fixture": id]
        let session = URLSession(configuration: configuration)
        addTeardownBlock { session.invalidateAndCancel() }
        let credentials = RetryCredentialGate { entered.fulfill() }
        return (ReasoningService(keychain: credentials, session: session), credentials, id)
    }
}

private final class RetryClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { lock.withLock { value } }
    func advance(_ interval: TimeInterval) { lock.withLock { value.addTimeInterval(interval) } }
}

private actor RetryRecorder {
    enum Outcome { case transient, unauthorized, success }
    private var outcome = Outcome.transient
    private(set) var calls: [Int] = []
    func setOutcome(_ value: Outcome) { outcome = value }
    func extract(_ samples: [CorrectionSample], permit: LearningAnalysisPermit) throws -> [LearnedTerm] {
        guard permit.authorizeSubmission() else { throw CancellationError() }
        calls.append(samples.count)
        switch outcome {
        case .transient: throw URLError(.timedOut)
        case .unauthorized: throw ReasoningServiceError.providerStatus(401)
        case .success: return []
        }
    }
}

private actor RetryGate<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Never>?
    func wait() async -> Value { await withCheckedContinuation { continuation = $0 } }
    func release(_ value: Value) { continuation?.resume(returning: value); continuation = nil }
}

private actor RetryCredentialGate: CredentialStore {
    private let onRead: @Sendable () -> Void
    private var continuation: CheckedContinuation<String?, Never>?
    private var released = false
    init(onRead: @escaping @Sendable () -> Void) { self.onRead = onRead }
    func read(_ account: CredentialAccount) async throws -> String? {
        onRead()
        return await withCheckedContinuation {
            if released { $0.resume(returning: "synthetic-retry-key") } else { continuation = $0 }
        }
    }
    func release() { released = true; continuation?.resume(returning: "synthetic-retry-key"); continuation = nil }
    func write(_ value: String, for account: CredentialAccount) {}
    func delete(_ account: CredentialAccount) {}
}

private final class RetryURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: (status: Int, count: Int)] = [:]
    static func register(_ id: String, status: Int) { lock.withLock { fixtures[id] = (status, 0) } }
    static func count(_ id: String) -> Int { lock.withLock { fixtures[id]?.count ?? 0 } }
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let id = request.value(forHTTPHeaderField: "X-Learning-Retry-Fixture") ?? ""
        let status = Self.lock.withLock { () -> Int in
            guard var fixture = Self.fixtures[id] else { return 599 }
            fixture.count += 1
            Self.fixtures[id] = fixture
            return fixture.status
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
