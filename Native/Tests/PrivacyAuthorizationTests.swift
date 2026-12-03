import Foundation
import XCTest
@testable import Mouthpiece

@MainActor
final class PrivacyAuthorizationTests: XCTestCase {
    func testRevokedPermissionDuringCredentialReadPreventsEveryReasoningProviderRequest() async throws {
        for provider in ["openai", "anthropic", "gemini"] {
            let entered = expectation(description: "\(provider) credential read entered")
            let (service, credentials, requestID) = makeService(entered: entered)
            let permit = SessionPrivacyPermit(onRevoked: {})
            let settings = settings(provider: provider)
            let operation = Task {
                try await service.process("SYNTHETIC PRIVACY INPUT", settings: settings, target: nil,
                                          isAuthorized: { permit.isValid })
            }
            await fulfillment(of: [entered], timeout: 1)
            permit.revoke()
            await credentials.release()
            do {
                _ = try await operation.value
                XCTFail("\(provider) must reject permission revoked during credential lookup")
            } catch is CancellationError {}
            XCTAssertEqual(PrivacyAuthorizationURLProtocol.requestCount(for: requestID), 0, provider)
        }
    }

    func testCancellationDuringCredentialReadPreventsEveryReasoningProviderRequest() async throws {
        for provider in ["openai", "anthropic", "gemini"] {
            let entered = expectation(description: "\(provider) credential read entered")
            let (service, credentials, requestID) = makeService(entered: entered)
            let settings = settings(provider: provider)
            let operation = Task {
                try await service.process("SYNTHETIC PRIVACY INPUT", settings: settings, target: nil)
            }
            await fulfillment(of: [entered], timeout: 1)
            operation.cancel()
            await credentials.release()
            do {
                _ = try await operation.value
                XCTFail("\(provider) must reject cancellation after credential lookup")
            } catch is CancellationError {}
            XCTAssertEqual(PrivacyAuthorizationURLProtocol.requestCount(for: requestID), 0, provider)
        }
    }

    func testAuthorizedReasoningStillReachesEveryProvider() async throws {
        for provider in ["openai", "anthropic", "gemini"] {
            let entered = expectation(description: "\(provider) credential read entered")
            let (service, credentials, requestID) = makeService(entered: entered)
            let settings = settings(provider: provider)
            let operation = Task {
                try await service.process("SYNTHETIC PRIVACY INPUT", settings: settings, target: nil)
            }
            await fulfillment(of: [entered], timeout: 1)
            await credentials.release()
            let result = try await operation.value
            XCTAssertEqual(result, #"{"terms":[]}"#, provider)
            XCTAssertEqual(PrivacyAuthorizationURLProtocol.requestCount(for: requestID), 1, provider)
        }
    }

    func testCancelledLearningBatchDoesNotSendAfterCredentialReadReturns() async throws {
        for provider in ["openai", "anthropic", "gemini"] {
            let entered = expectation(description: "\(provider) learning credential read entered")
            let unexpectedRequest = expectation(description: "Cancelled \(provider) learning must not send HTTP")
            unexpectedRequest.isInverted = true
            let (service, credentials, requestID) = makeService(entered: entered, onRequest: { unexpectedRequest.fulfill() })
            let settings = settings(provider: provider)
            let operation = Task {
                try await service.extractCorrectionTerms(samples: [sample(), sample(2, corrected: nil)], excludedTerms: [], settings: settings)
            }
            await fulfillment(of: [entered], timeout: 1)
            operation.cancel()
            do {
                _ = try await operation.value
                XCTFail("Learning cancellation must return without waiting for credentials")
            } catch is CancellationError {}
            await credentials.release()
            await fulfillment(of: [unexpectedRequest], timeout: 0.2)
            XCTAssertEqual(PrivacyAuthorizationURLProtocol.requestCount(for: requestID), 0, provider)
        }
    }

    func testDefaultAuthorizationPreservesLearningBatchRequests() async throws {
        for provider in ["openai", "anthropic", "gemini"] {
            let entered = expectation(description: "\(provider) learning credential read entered")
            let (service, credentials, requestID) = makeService(entered: entered)
            let settings = settings(provider: provider)
            let operation = Task {
                try await service.extractCorrectionTerms(samples: [sample(), sample(2, corrected: nil)], excludedTerms: [], settings: settings)
            }
            await fulfillment(of: [entered], timeout: 1)
            await credentials.release()
            let terms = try await operation.value
            XCTAssertTrue(terms.isEmpty, provider)
            XCTAssertEqual(PrivacyAuthorizationURLProtocol.requestCount(for: requestID), 1, provider)
        }
    }

    private func settings(provider: String) -> AppSettings {
        var settings = AppSettings()
        settings.useReasoningModel = true
        settings.reasoningProvider = provider
        settings.reasoningModel = "synthetic-privacy-model"
        return settings
    }

    private func sample(_ id: Int64 = 1, corrected: String? = "SYNTHETIC corrected term") -> CorrectionSample {
        CorrectionSample(id: id, original: "SYNTHETIC wrong term", corrected: corrected,
                         timestamp: .now, application: "Privacy fixture")
    }

    private func makeService(entered: XCTestExpectation, onRequest: @escaping @Sendable () -> Void = {})
        -> (ReasoningService, PrivacyCredentialGate, String) {
        let requestID = UUID().uuidString
        PrivacyAuthorizationURLProtocol.register(requestID, onRequest: onRequest)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PrivacyAuthorizationURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Privacy-Fixture-ID": requestID]
        let session = URLSession(configuration: configuration)
        addTeardownBlock { session.invalidateAndCancel() }
        let credentials = PrivacyCredentialGate { entered.fulfill() }
        return (ReasoningService(keychain: credentials, session: session), credentials, requestID)
    }
}

private actor PrivacyCredentialGate: CredentialStore {
    private let onRead: @Sendable () -> Void
    private var continuation: CheckedContinuation<String?, Never>?
    private var released = false

    init(onRead: @escaping @Sendable () -> Void) { self.onRead = onRead }

    func read(_ account: CredentialAccount) async throws -> String? {
        onRead()
        // Deliberately ignore cancellation here to exercise the service's
        // post-credential authorization boundary, not the fixture's behavior.
        return await withCheckedContinuation { continuation in
            if released { continuation.resume(returning: "synthetic-privacy-key") } else { self.continuation = continuation }
        }
    }

    func release() {
        released = true
        continuation?.resume(returning: "synthetic-privacy-key")
        continuation = nil
    }

    func write(_ value: String, for account: CredentialAccount) {}
    func delete(_ account: CredentialAccount) {}
}

private final class PrivacyAuthorizationURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var counts: [String: Int] = [:]
    nonisolated(unsafe) private static var callbacks: [String: @Sendable () -> Void] = [:]

    static func register(_ id: String, onRequest: @escaping @Sendable () -> Void) {
        lock.withLock { counts[id] = 0; callbacks[id] = onRequest }
    }

    static func requestCount(for id: String) -> Int { lock.withLock { counts[id, default: 0] } }
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: "X-Privacy-Fixture-ID") ?? "missing-fixture-id"
        let callback = Self.lock.withLock {
            Self.counts[id, default: 0] += 1
            return Self.callbacks[id]
        }
        callback?()
        let body: Data
        switch request.url?.host {
        case "api.anthropic.com":
            body = Data(#"{"content":[{"text":"{\"terms\":[]}"}],"stop_reason":"end_turn"}"#.utf8)
        case "generativelanguage.googleapis.com":
            body = Data(#"{"candidates":[{"content":{"parts":[{"text":"{\"terms\":[]}"}]},"finishReason":"STOP"}]}"#.utf8)
        default:
            body = Data(#"data: {"choices":[{"delta":{"content":"{\"terms\":[]}"},"finish_reason":"stop"}]}"#.utf8)
                + Data("\n\ndata: [DONE]\n\n".utf8)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
final class RemoteResourceCleanupTests: XCTestCase {
    func testMalformedAndPartiallyCorruptLedgerCannotBeOverwrittenOrUpload() async throws {
        let healthy = try await seededLedger()
        var partial = try XCTUnwrap(JSONSerialization.jsonObject(with: healthy) as? [[String: Any]])
        partial.append(["provider": "soniox", "ready": true])
        for bytes in [Data("[broken cleanup ledger".utf8), try JSONSerialization.data(withJSONObject: partial)] {
            let (_, directory) = try fixture()
            let file = directory.appendingPathComponent("pending-remote-cleanup.json")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try bytes.write(to: file)
            let cleanup = RemoteResourceCleanup(directory: directory)
            let (session, id) = session { _ in (500, "{}") }
            for provider in ["soniox", "assemblyai"] {
                do {
                    _ = try await BatchTranscriptionClient(session: session, cleanup: cleanup)
                        .transcribe(wavData: Data([0, 1]), configuration: configuration(provider))
                    XCTFail("A damaged cleanup ledger must block new remote resources")
                } catch RemoteResourceCleanupError.ledgerUnavailable {}
                XCTAssertEqual(try Data(contentsOf: file), bytes)
            }
            await cleanup.finish(provider: "soniox", paths: ["files/synthetic-preserved"], apiKey: "synthetic-key", session: session)
            let retry = await cleanup.retry(provider: "soniox", apiKey: "synthetic-key", session: session)
            await retry?.value
            XCTAssertTrue(CleanupURLProtocol.requests(id).isEmpty)
            XCTAssertEqual(try Data(contentsOf: file), bytes, "Finish/retry must not bypass the failed-load protection")
        }
    }

    func testUnreadableLedgerIsPreservedAndCanRecoverAfterPermissionsRestore() async throws {
        let healthy = try await seededLedger()
        let (_, directory) = try fixture()
        let file = directory.appendingPathComponent("pending-remote-cleanup.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try healthy.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        XCTAssertThrowsError(try Data(contentsOf: file), "The real permission fixture must reject a read")
        let cleanup = RemoteResourceCleanup(directory: directory)
        do {
            _ = try await cleanup.reserve(1)
            XCTFail("Unreadable is not equivalent to missing")
        } catch RemoteResourceCleanupError.ledgerUnavailable {}
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o000, "A failed read must not replace the existing file")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(try Data(contentsOf: file), healthy)
        let reservation = try await cleanup.reserve(255)
        await cleanup.release(reservation)
        let count = await cleanup.pendingCount
        XCTAssertEqual(count, 1)
        XCTAssertEqual(try ledger(directory).first?["path"] as? String, "files/synthetic-preserved")
    }

    func testRestoredLedgerCanReserveAgainWithoutLosingRecoveredIDs() async throws {
        let healthy = try await seededLedger()
        let (_, directory) = try fixture()
        let file = directory.appendingPathComponent("pending-remote-cleanup.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: file)
        let cleanup = RemoteResourceCleanup(directory: directory)
        do { _ = try await cleanup.reserve(1); XCTFail("Expected unreadable-ledger protection") }
        catch RemoteResourceCleanupError.ledgerUnavailable {}
        try healthy.write(to: file, options: .atomic)
        let reservation = try await cleanup.reserve(255)
        let count = await cleanup.pendingCount
        XCTAssertEqual(count, 1)
        XCTAssertEqual(try ledger(directory).first?["path"] as? String, "files/synthetic-preserved")
        do { _ = try await cleanup.reserve(1); XCTFail("Recovered IDs must still consume cleanup capacity") }
        catch RemoteResourceCleanupError.capacityExceeded {}
        await cleanup.release(reservation)
    }

    func testRetryLoadsRestoredLedgerWithoutRestart() async throws {
        let healthy = try await seededLedger()
        let (_, directory) = try fixture()
        let file = directory.appendingPathComponent("pending-remote-cleanup.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let malformed = Data("broken".utf8)
        try malformed.write(to: file)
        let cleanup = RemoteResourceCleanup(directory: directory)
        let (session, id) = session { _ in (404, "{}") }
        let failedRead = await cleanup.retry(provider: "soniox", apiKey: "synthetic-key", session: session)
        await failedRead?.value
        XCTAssertTrue(CleanupURLProtocol.requests(id).isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), malformed)
        try healthy.write(to: file, options: .atomic)
        let recovered = await cleanup.retry(provider: "soniox", apiKey: "synthetic-key", session: session)
        await recovered?.value
        XCTAssertEqual(CleanupURLProtocol.requests(id).map { $0.url?.path }, ["/v1/files/synthetic-preserved"])
        XCTAssertTrue(try ledger(directory).isEmpty)
        let reservation = try await cleanup.reserve(RemoteResourceCleanup.capacity)
        await cleanup.release(reservation)
    }

    private func seededLedger() async throws -> Data {
        let (cleanup, directory) = try fixture()
        let reservation = try await cleanup.reserve(1)
        try await cleanup.register(provider: "soniox", path: "files/synthetic-preserved", apiKey: "synthetic-key", reservation: reservation)
        await cleanup.release(reservation)
        return try Data(contentsOf: directory.appendingPathComponent("pending-remote-cleanup.json"))
    }

    func testReservationsBoundConcurrentUploadsAndReleaseUnusedSlots() async throws {
        let (cleanup, _) = try fixture()
        let first = try await cleanup.reserve(255)
        let second = try await cleanup.reserve(1)
        do {
            _ = try await cleanup.reserve(1)
            XCTFail("Concurrent reservations must count toward the limit")
        } catch RemoteResourceCleanupError.capacityExceeded {}
        try await cleanup.register(provider: "soniox", path: "files/synthetic-one", apiKey: "synthetic-key", reservation: second)
        await cleanup.release(first)
        await cleanup.release(second)
        let remaining = try await cleanup.reserve(255)
        await cleanup.release(remaining)
        let count = await cleanup.pendingCount
        XCTAssertEqual(count, 1)
    }

    func testReopenedReadyResourceIsNotRegisteredTwice() async throws {
        let (cleanup, directory) = try fixture()
        let reservation = try await cleanup.reserve(1)
        try await cleanup.register(provider: "soniox", path: "files/synthetic-one", apiKey: "synthetic-key", reservation: reservation)
        await cleanup.release(reservation)
        let reopened = RemoteResourceCleanup(directory: directory)
        let duplicate = try await reopened.reserve(1)
        try await reopened.register(provider: "soniox", path: "files/synthetic-one", apiKey: "synthetic-key", reservation: duplicate)
        await reopened.release(duplicate)
        let count = await reopened.pendingCount
        XCTAssertEqual(count, 1)
        let records = try ledger(directory)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?["ready"] as? Bool, true)
    }

    func testLegacyOverflowRetainsEveryIDAndBlocksNewReservations() async throws {
        let (cleanup, directory) = try fixture()
        let reservation = try await cleanup.reserve(1)
        try await cleanup.register(provider: "soniox", path: "files/synthetic-0", apiKey: "synthetic-key", reservation: reservation)
        await cleanup.release(reservation)
        let prototype = try XCTUnwrap(ledger(directory).first)
        let legacy = (0..<257).map { index in
            var row = prototype
            row["path"] = "files/synthetic-\(index)"
            return row
        }
        try JSONSerialization.data(withJSONObject: legacy).write(to: directory.appendingPathComponent("pending-remote-cleanup.json"))
        let reopened = RemoteResourceCleanup(directory: directory)
        do {
            _ = try await reopened.reserve(1)
            XCTFail("Legacy overflow must block new uploads rather than discard IDs")
        } catch RemoteResourceCleanupError.capacityExceeded {}
        let count = await reopened.pendingCount
        XCTAssertEqual(count, 257)
        XCTAssertEqual(try ledger(directory).count, 257)
    }

    func testFullBacklogRejectsBothBatchProvidersBeforeAnyUpload() async throws {
        for provider in ["soniox", "assemblyai"] {
            let (cleanup, _) = try fixture()
            let reservation = try await cleanup.reserve(RemoteResourceCleanup.capacity)
            let (session, id) = session { _ in (500, "{}") }
            let client = BatchTranscriptionClient(session: session, cleanup: cleanup)
            do {
                _ = try await client.transcribe(wavData: Data([0, 1]), configuration: configuration(provider))
                XCTFail("\(provider) must not upload without cleanup capacity")
            } catch RemoteResourceCleanupError.capacityExceeded {}
            XCTAssertTrue(CleanupURLProtocol.requests(id).isEmpty, provider)
            await cleanup.release(reservation)
        }
    }

    func testUnavailableCleanupLedgerRejectsBeforeUpload() async throws {
        let (cleanup, directory) = try fixture()
        try Data("Synthetic blocked directory".utf8).write(to: directory)
        let (session, id) = session { _ in (500, "{}") }
        do {
            _ = try await BatchTranscriptionClient(session: session, cleanup: cleanup)
                .transcribe(wavData: Data([0, 1]), configuration: configuration("soniox"))
            XCTFail("Resources must not be created without a writable cleanup ledger")
        } catch {}
        XCTAssertTrue(CleanupURLProtocol.requests(id).isEmpty)
    }

    func testFailedCleanupHasFiniteFairWorkAndRetainsIDsUntilConfirmed() async throws {
        let (cleanup, directory) = try fixture()
        let reservation = try await cleanup.reserve(20)
        for index in 0..<20 {
            try await cleanup.register(provider: "soniox", path: "files/synthetic-\(index)", apiKey: "synthetic-key", reservation: reservation)
        }
        await cleanup.release(reservation)
        let reopened = RemoteResourceCleanup(directory: directory)
        let (failed, failedID) = session { _ in (500, "{}") }
        let failedTask = await reopened.retry(provider: "soniox", apiKey: "synthetic-key", session: failed)
        await failedTask?.value
        let requests = CleanupURLProtocol.requests(failedID)
        XCTAssertEqual(requests.count, 48, "At most 16 requests in each of three rounds")
        XCTAssertEqual(Set(requests.compactMap { $0.url?.path }).count, 20, "Failed IDs must not starve untouched IDs")
        let retained = await reopened.pendingCount
        XCTAssertEqual(retained, 20)
        XCTAssertEqual(try ledger(directory).count, 20)
        let (gone, _) = session { _ in (404, "{}") }
        let goneTask = await reopened.retry(provider: "soniox", apiKey: "synthetic-key", session: gone)
        await goneTask?.value
        let cleared = await reopened.pendingCount
        XCTAssertEqual(cleared, 0)
        XCTAssertTrue(try ledger(directory).isEmpty)
    }

    func testCleanupCannotUseAnotherAccountOrUnapprovedDestination() async throws {
        let (cleanup, directory) = try fixture()
        let reservation = try await cleanup.reserve(2)
        do {
            try await cleanup.register(provider: "soniox", path: "files/../../unapproved", apiKey: "synthetic-key", reservation: reservation)
            XCTFail("Invalid destinations must never enter the ledger")
        } catch let error as URLError { XCTAssertEqual(error.code, .badURL) }
        try await cleanup.register(provider: "soniox", path: "files/synthetic-one", apiKey: "synthetic-key", reservation: reservation)
        await cleanup.release(reservation)
        let reopened = RemoteResourceCleanup(directory: directory)
        let ledgerURL = directory.appendingPathComponent("pending-remote-cleanup.json")
        let bytes = try Data(contentsOf: ledgerURL)
        XCTAssertFalse(try XCTUnwrap(String(data: bytes, encoding: .utf8)).contains("synthetic-key"))
        let permissions = try FileManager.default.attributesOfItem(atPath: ledgerURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
        let (session, id) = session { _ in (200, "{}") }
        let wrongAccount = await reopened.retry(provider: "soniox", apiKey: "another-synthetic-key", session: session)
        await wrongAccount?.value
        XCTAssertTrue(CleanupURLProtocol.requests(id).isEmpty)
        let remaining = await reopened.pendingCount
        XCTAssertEqual(remaining, 1)
        let authorized = await reopened.retry(provider: "soniox", apiKey: "synthetic-key", session: session)
        await authorized?.value
        XCTAssertEqual(CleanupURLProtocol.requests(id).map { $0.url?.host }, ["api.soniox.com"])
        let cleared = await reopened.pendingCount
        XCTAssertEqual(cleared, 0)
    }

    func testUploadFailureAndCancellationReleaseUnusedReservations() async throws {
        for provider in ["soniox", "assemblyai"] {
            for cancelled in [false, true] {
                let (cleanup, _) = try fixture()
                let (session, _) = session { _ in cancelled ? (URLError.cancelled.rawValue, "") : (500, "{}") }
                let client = BatchTranscriptionClient(session: session, cleanup: cleanup)
                do {
                    _ = try await client.transcribe(wavData: Data([0, 1]), configuration: configuration(provider))
                    XCTFail("The synthetic upload must fail")
                } catch {}
                // The release runs independently from the cancelled caller.
                let released = try await fullCapacity(in: cleanup)
                await cleanup.release(released)
            }
        }
    }

    func testSonioxCreationFailureCleansCreatedFileAndReleasesUnusedSlot() async throws {
        let (cleanup, _) = try fixture()
        let deleted = expectation(description: "Synthetic uploaded file deleted")
        let (session, id) = session { request in
            switch (request.httpMethod, request.url?.path) {
            case ("POST", "/v1/files"): return (200, #"{"id":"synthetic-file"}"#)
            case ("POST", "/v1/transcriptions"): return (500, "{}")
            case ("DELETE", "/v1/files/synthetic-file"):
                deleted.fulfill()
                return (200, "{}")
            default: return (500, "{}")
            }
        }
        do {
            _ = try await BatchTranscriptionClient(session: session, cleanup: cleanup)
                .transcribe(wavData: Data([0, 1]), configuration: configuration("soniox"))
            XCTFail("Transcription creation must fail")
        } catch {}
        await fulfillment(of: [deleted], timeout: 2)
        let released = try await fullCapacity(in: cleanup)
        await cleanup.release(released)
        XCTAssertEqual(CleanupURLProtocol.requests(id).filter { $0.httpMethod == "POST" }.count, 2)
    }

    private func fixture() throws -> (RemoteResourceCleanup, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RemoteCleanup-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (RemoteResourceCleanup(directory: directory), directory)
    }

    private func ledger(_ directory: URL) throws -> [[String: Any]] {
        let bytes = try Data(contentsOf: directory.appendingPathComponent("pending-remote-cleanup.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [[String: Any]])
    }

    private func configuration(_ provider: String) -> BatchTranscriptionConfiguration {
        BatchTranscriptionConfiguration(provider: provider, endpoint: URL(string: "https://unused.invalid")!,
                                        apiKey: "synthetic-key", model: "synthetic-model")
    }

    private func fullCapacity(in cleanup: RemoteResourceCleanup) async throws -> UUID {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if let value = try? await cleanup.reserve(RemoteResourceCleanup.capacity) { return value }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try XCTUnwrap(nil, "Unused reservations and confirmed deletions must release capacity")
    }

    private func session(_ handler: @escaping @Sendable (URLRequest) -> (Int, String)) -> (URLSession, String) {
        let id = UUID().uuidString
        CleanupURLProtocol.register(id, handler: handler)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CleanupURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Cleanup-Fixture": id]
        let session = URLSession(configuration: configuration)
        addTeardownBlock { session.invalidateAndCancel(); CleanupURLProtocol.remove(id) }
        return (session, id)
    }
}

private final class CleanupURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: @Sendable (URLRequest) -> (Int, String)] = [:]
    nonisolated(unsafe) private static var received: [String: [URLRequest]] = [:]

    static func register(_ id: String, handler: @escaping @Sendable (URLRequest) -> (Int, String)) {
        lock.withLock { handlers[id] = handler; received[id] = [] }
    }

    static func remove(_ id: String) { lock.withLock { handlers.removeValue(forKey: id); received.removeValue(forKey: id) } }
    static func requests(_ id: String) -> [URLRequest] { lock.withLock { received[id] ?? [] } }
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: "X-Cleanup-Fixture") ?? "unregistered"
        let handler = Self.lock.withLock {
            Self.received[id, default: []].append(request)
            return Self.handlers[id]
        }
        let (status, value) = handler?(request) ?? (500, "{}")
        if status < 0 {
            client?.urlProtocol(self, didFailWithError: URLError(URLError.Code(rawValue: status)))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(value.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
