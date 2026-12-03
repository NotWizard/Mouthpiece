import Foundation

enum ProviderCatalog {
    static func reasoningDefaultModel(for provider: String) -> String {
        switch provider {
        case "anthropic": "claude-haiku-4-5-20251001"
        case "gemini": "gemini-3.6-flash"
        case "bailian": "qwen-flash"
        case "deepseek": "deepseek-flash"
        case "groq": "llama-3.3-70b-versatile"
        default: "gpt-4o-mini"
        }
    }

    static func reasoningBaseURL(for provider: String) -> String? {
        switch provider {
        case "anthropic": "https://api.anthropic.com/v1"
        case "gemini": "https://generativelanguage.googleapis.com/v1beta"
        case "bailian": "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case "deepseek": "https://api.deepseek.com"
        case "groq": "https://api.groq.com/openai/v1"
        case "openai": "https://api.openai.com/v1"
        default: nil
        }
    }

    // UTF-8 bytes conservatively bound token usage even for mixed-language lists.
    static func terms(_ values: [String], maximumCount: Int = 100, maximumBytes: Int = 2_000) -> [String] {
        var seen = Set<String>()
        var bytes = 0
        var result: [String] = []
        for value in values {
            let term = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, term.count <= 100,
                  !term.contains(where: { $0.isNewline || $0 == "<" || $0 == ">" }),
                  seen.insert(term.lowercased()).inserted else { continue }
            guard result.count < maximumCount, bytes + term.utf8.count <= maximumBytes else { continue }
            bytes += term.utf8.count
            result.append(term)
        }
        return result
    }
}

enum ProviderHTTP {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 300
        return URLSession(configuration: configuration, delegate: SameOriginRedirectDelegate(), delegateQueue: nil)
    }()

    static func validEndpoint(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil else { return false }
        return parts.scheme?.lowercased() == "https"
            || (parts.scheme?.lowercased() == "http" && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host))
    }

    static func data(for request: URLRequest, session: URLSession, maximumBytes: Int = 1_048_576,
                     isAuthorized: @Sendable () -> Bool = { true },
                     onSubmit: @Sendable () -> Void = {}) async throws -> (Data, URLResponse) {
        guard let url = request.url, validEndpoint(url) else { throw URLError(.badURL) }
        try Task.checkCancellation()
        guard isAuthorized() else { throw CancellationError() }
        onSubmit()
        let (bytes, response) = try await session.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let limit = (200..<300).contains(status) ? maximumBytes : 16_384
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            if data.count >= limit {
                if !(200..<300).contains(status) { break }
                throw URLError(.dataLengthExceedsMaximum)
            }
            data.append(byte)
        }
        return (data, response)
    }
}

private final class SameOriginRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let original = task.originalRequest?.url
        let next = request.url
        let permitted = original?.scheme == next?.scheme && original?.host == next?.host && original?.port == next?.port
        completionHandler(permitted ? request : nil)
    }
}
