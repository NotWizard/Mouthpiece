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
