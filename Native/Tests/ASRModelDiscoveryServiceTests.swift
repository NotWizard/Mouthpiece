import XCTest
@testable import Mouthpiece

@MainActor
final class ASRModelDiscoveryServiceTests: XCTestCase {
    func testDeepgramMergesVariantsAndSortsByModeThenSeriesAndName() async throws {
        let service = makeService(provider: .deepgram, body: """
        {"stt":[
          {"name":"Enhanced 10","canonical_name":"enhanced-10","batch":true,"streaming":false},
          {"name":"Enhanced 2","canonical_name":"enhanced-2","batch":true,"streaming":false},
          {"name":"Nova 3","canonical_name":"nova-3","batch":false,"streaming":true,"languages":["en","fr"]},
          {"name":"Nova 3","canonical_name":"nova-3","batch":true,"streaming":false,"languages":["en","de"]},
          {"name":"Nova 2","canonical_name":"nova-2","batch":true,"streaming":true},
          {"name":"Flux","canonical_name":"flux-general-en","batch":false,"streaming":true},
          {"name":"base","canonical_name":"","batch":false,"streaming":true,"languages":[]}
        ]}
        """)
        let realtime = try await service.models(for: .deepgram, apiKey: " fixture-key\n", preferRealtime: true)
        let batch = try await service.models(for: .deepgram, apiKey: "fixture-key", preferRealtime: false)
        XCTAssertEqual(realtime.map(\.id), ["nova-3", "nova-2", "flux-general-en", "base", "enhanced-2", "enhanced-10"])
        XCTAssertEqual(batch.map(\.id), ["nova-3", "nova-2", "enhanced-2", "enhanced-10", "flux-general-en", "base"])
        XCTAssertEqual(realtime.first, ASRModelOption(id: "nova-3", displayName: "Nova 3", supportsRealtime: true,
                                                     supportsBatch: true, languageCount: 3))
        XCTAssertEqual(realtime.first { $0.id == "base" }?.languageCount, 0)
        XCTAssertNil(realtime.first { $0.id == "nova-2" }?.languageCount)
    }

    func testSonioxUsesOfficialModeAndLanguageFields() async throws {
        let service = makeService(provider: .soniox, body: """
        {"models":[
          {"id":"stt-async-v6","name":"Speech-to-Text Async v6","transcription_mode":"async","languages":[{"code":"en","name":"English"}]},
          {"id":"stt-rt-v6","name":"Speech-to-Text Realtime v6","transcription_mode":"real_time",
           "languages":[{"code":"en","name":"English"},{"code":"it","name":"Italian"}]}
        ]}
        """)
        let realtime = try await service.models(for: .soniox, apiKey: "fixture-key", preferRealtime: true)
        let batch = try await service.models(for: .soniox, apiKey: "fixture-key", preferRealtime: false)
        XCTAssertEqual(realtime.map(\.id), ["stt-rt-v6", "stt-async-v6"])
        XCTAssertEqual(batch.map(\.id), ["stt-async-v6", "stt-rt-v6"])
        XCTAssertEqual(realtime.first, ASRModelOption(id: "stt-rt-v6", displayName: "Speech-to-Text Realtime v6",
                                                     supportsRealtime: true, supportsBatch: false, languageCount: 2))
        XCTAssertEqual(batch.first, ASRModelOption(id: "stt-async-v6", displayName: "Speech-to-Text Async v6",
                                                  supportsRealtime: false, supportsBatch: true, languageCount: 1))
    }

    func testMissingKeyNeverRequestsModels() async throws {
        let service = makeService(provider: .soniox, body: "", shouldRequest: false)
        do {
            _ = try await service.models(for: .soniox, apiKey: " \n", preferRealtime: true)
            XCTFail("Expected a missing key error")
        } catch ASRModelDiscoveryService.DiscoveryError.missingAPIKey {}
    }

    func testHTTPErrorExposesOnlySanitizedCategory() async throws {
        let service = makeService(provider: .deepgram, status: 401, body: """
        {"error":{"code":"invalid_api_key","message":"echoed fixture-key and private words"}}
        """)
        do {
            _ = try await service.models(for: .deepgram, apiKey: "fixture-key", preferRealtime: false)
            XCTFail("Expected a sanitized HTTP error")
        } catch ASRModelDiscoveryService.DiscoveryError.http(let message) {
            XCTAssertEqual(message, "HTTP 401: Authentication failed. Check the API key.")
        }
    }

    func testRealtimeModelPassesThroughDeepgramAndKeepsSonioxGuard() {
        for model in ["flux-general-en", "enhanced", "base", "nova-3"] {
            XCTAssertEqual(DictationCoordinator.realtimeModel(provider: "deepgram", configured: " \(model)\n", fallback: "fallback"), model)
        }
        XCTAssertEqual(DictationCoordinator.realtimeModel(provider: "deepgram", configured: " \n", fallback: "nova-3"), "nova-3")
        XCTAssertEqual(DictationCoordinator.realtimeModel(provider: "soniox", configured: "stt-rt-v6", fallback: "stt-rt-v5"), "stt-rt-v6")
        XCTAssertEqual(DictationCoordinator.realtimeModel(provider: "soniox", configured: "stt-async-v6", fallback: "stt-rt-v5"), "stt-rt-v5")
    }

    private func makeService(provider: ASRModelDiscoveryService.Provider, status: Int = 200, body: String,
                             shouldRequest: Bool = true) -> ASRModelDiscoveryService {
        let id = UUID().uuidString
        ModelDiscoveryURLProtocol.register(id) { request in
            XCTAssertTrue(shouldRequest, "An empty API key must not reach the transport")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertEqual(request.url?.absoluteString, "https://api.\(provider.rawValue).com/v1/models")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), provider == .deepgram ? "Token fixture-key" : "Bearer fixture-key")
            return (status, Data(body.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModelDiscoveryURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Model-Discovery-Fixture": id]
        let session = URLSession(configuration: configuration)
        addTeardownBlock {
            session.invalidateAndCancel()
            ModelDiscoveryURLProtocol.unregister(id)
        }
        return ASRModelDiscoveryService(session: session)
    }
}

private final class ModelDiscoveryURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Response = @Sendable (URLRequest) -> (Int, Data)
    private static let lock = NSLock()
    private nonisolated(unsafe) static var fixtures: [String: Response] = [:]

    static func register(_ id: String, response: @escaping Response) { lock.withLock { fixtures[id] = response } }
    static func unregister(_ id: String) { lock.withLock { _ = fixtures.removeValue(forKey: id) } }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let id = request.value(forHTTPHeaderField: "X-Model-Discovery-Fixture") ?? ""
        guard let handler = Self.lock.withLock({ Self.fixtures[id] }), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let (status, body) = handler(request)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
