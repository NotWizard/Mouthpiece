import Foundation

struct ASRModelOption: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let supportsRealtime: Bool
    let supportsBatch: Bool
    let languageCount: Int?
}

struct ASRModelDiscoveryService {
    enum Provider: String, Sendable {
        case deepgram
        case soniox
    }

    enum DiscoveryError: LocalizedError {
        case missingAPIKey
        case invalidResponse
        case http(String)

        var errorDescription: String? {
            switch self {
            case .missingAPIKey: "Save an API key for this provider to browse models."
            case .invalidResponse: "The provider returned an invalid model list."
            case .http(let message): message
            }
        }
    }

    private let session: URLSession

    init(session: URLSession = ProviderHTTP.session) {
        self.session = session
    }

    func models(for provider: Provider, apiKey: String, preferRealtime: Bool) async throws -> [ASRModelOption] {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw DiscoveryError.missingAPIKey }
        let host = provider == .deepgram ? "api.deepgram.com" : "api.soniox.com"
        let scheme = provider == .deepgram ? "Token" : "Bearer"
        var request = URLRequest(url: URL(string: "https://\(host)/v1/models")!, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("\(scheme) \(key)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await ProviderHTTP.data(for: request, session: session)
        guard let response = response as? HTTPURLResponse else { throw DiscoveryError.invalidResponse }
        guard (200..<300).contains(response.statusCode) else {
            throw DiscoveryError.http(ProviderErrorSanitizer.message(from: data, statusCode: response.statusCode))
        }

        let options: [ASRModelOption]
        do {
            options = switch provider {
            case .deepgram: try deepgramModels(from: data)
            case .soniox: try sonioxModels(from: data)
            }
        } catch {
            throw DiscoveryError.invalidResponse
        }
        return options.sorted { lhs, rhs in
            let leftMatches = preferRealtime ? lhs.supportsRealtime : lhs.supportsBatch
            let rightMatches = preferRealtime ? rhs.supportsRealtime : rhs.supportsBatch
            if leftMatches != rightMatches { return leftMatches }
            if provider == .deepgram {
                let leftSeries = deepgramSeries(lhs.id)
                let rightSeries = deepgramSeries(rhs.id)
                if leftSeries != rightSeries { return leftSeries > rightSeries }
            }
            let comparison = lhs.displayName.localizedStandardCompare(rhs.displayName)
            if comparison != .orderedSame { return comparison == .orderedAscending }
            return lhs.id.localizedStandardCompare(rhs.id) == .orderedAscending
        }
    }

    private struct DeepgramResponse: Decodable {
        let stt: [Model]

        struct Model: Decodable {
            let name: String
            let canonicalName: String?
            let batch: Bool?
            let streaming: Bool?
            let languages: Set<String>?
        }
    }

    private func deepgramModels(from data: Data) throws -> [ASRModelOption] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let models = try decoder.decode(DeepgramResponse.self, from: data).stt
        return Dictionary(grouping: models) { model in
            let canonical = model.canonicalName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return canonical.isEmpty ? model.name : canonical
        }.compactMap { id, variants in
            guard !id.isEmpty else { return nil }
            let languageSets = variants.compactMap(\.languages)
            return ASRModelOption(
                id: id,
                displayName: variants.first?.name ?? id,
                supportsRealtime: variants.contains { $0.streaming == true },
                supportsBatch: variants.contains { $0.batch == true },
                languageCount: languageSets.isEmpty ? nil : languageSets.reduce(into: Set<String>()) { $0.formUnion($1) }.count
            )
        }
    }

    private func deepgramSeries(_ id: String) -> Int {
        if id.hasPrefix("nova-"), let generation = Int(id.dropFirst(5).prefix(while: \.isNumber)) { return generation }
        return id.hasPrefix("flux-") ? 1 : 0
    }

    private struct SonioxResponse: Decodable {
        let models: [Model]

        struct Model: Decodable {
            let id: String
            let name: String
            let transcriptionMode: String
            let languages: [Language]?
        }

        struct Language: Decodable {
            let code: String
        }
    }

    private func sonioxModels(from data: Data) throws -> [ASRModelOption] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(SonioxResponse.self, from: data).models.map { model in
            ASRModelOption(
                id: model.id,
                displayName: model.name,
                supportsRealtime: model.transcriptionMode == "real_time",
                supportsBatch: model.transcriptionMode == "async",
                languageCount: model.languages.map { Set($0.map(\.code)).count }
            )
        }
    }
}
