import CryptoKit
import Foundation

/// Persists only resource IDs and a one-way account fingerprint, never keys,
/// audio, or transcripts. Failed deletion is retried when that account is used.
actor RemoteResourceCleanup {
    static let shared = RemoteResourceCleanup()
    private struct Pending: Codable, Equatable {
        let provider: String
        let account: String
        let path: String
        var ready = false
    }
    private let file: URL
    private var pending: [Pending]
    private var draining = Set<String>()

    init(directory: URL = AppPaths.applicationSupportDirectory) {
        file = directory.appendingPathComponent("pending-remote-cleanup.json")
        pending = (try? JSONDecoder().decode([Pending].self, from: Data(contentsOf: file))) ?? []
        // Anything left by a terminated app can no longer have an active job.
        for index in pending.indices { pending[index].ready = true }
    }

    var pendingCount: Int { pending.count }

    func register(provider: String, path: String, apiKey: String) throws {
        guard Self.destination(provider: provider, path: path) != nil else { throw URLError(.badURL) }
        let item = Pending(provider: provider, account: Self.fingerprint(apiKey), path: path)
        if !pending.contains(item) { pending.append(item) }
        // Keep the in-memory cleanup even if local persistence is unavailable.
        try? persist()
    }

    func finish(provider: String, paths: [String], apiKey: String, session: URLSession) {
        let account = Self.fingerprint(apiKey)
        for index in pending.indices where pending[index].provider == provider && pending[index].account == account && paths.contains(pending[index].path) {
            pending[index].ready = true
        }
        try? persist()
        retry(provider: provider, apiKey: apiKey, session: session)
    }

    func retry(provider: String, apiKey: String, session: URLSession) {
        let account = Self.fingerprint(apiKey)
        guard draining.insert(provider + account).inserted else { return }
        Task {
            defer { draining.remove(provider + account) }
            for attempt in 0..<3 {
                if attempt > 0 { try? await Task.sleep(for: .seconds(attempt * 2)) }
                let items = pending.filter { $0.ready && $0.provider == provider && $0.account == account }
                    .sorted { $0.path > $1.path }
                guard !items.isEmpty else { return }
                for item in items {
                    guard let destination = Self.destination(provider: provider, path: item.path) else { continue }
                    var request = URLRequest(url: destination)
                    request.httpMethod = "DELETE"
                    request.timeoutInterval = 10
                    request.setValue((provider == "soniox" ? "Bearer " : "") + apiKey, forHTTPHeaderField: "Authorization")
                    if let (_, response) = try? await ProviderHTTP.data(for: request, session: session),
                       let http = response as? HTTPURLResponse,
                       (200..<300).contains(http.statusCode) || http.statusCode == 404 {
                        pending.removeAll { $0 == item }
                        try? persist()
                    }
                }
                if !pending.contains(where: { $0.ready && $0.provider == provider && $0.account == account }) { return }
            }
        }
    }

    private func persist() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(pending).write(to: file, options: .atomic)
    }

    private static func fingerprint(_ apiKey: String) -> String {
        SHA256.hash(data: Data(apiKey.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func destination(provider: String, path: String) -> URL? {
        let parts = path.split(separator: "/")
        guard parts.count == 2, !parts[1].isEmpty,
              parts[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        switch provider {
        case "soniox" where ["files", "transcriptions"].contains(String(parts[0])):
            return URL(string: "https://api.soniox.com/v1/\(path)")
        case "assemblyai" where parts[0] == "transcript":
            return URL(string: "https://api.assemblyai.com/v2/\(path)")
        default: return nil
        }
    }
}
