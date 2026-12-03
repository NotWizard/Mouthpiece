import CryptoKit
import Foundation

enum RemoteResourceCleanupError: LocalizedError {
    case capacityExceeded
    case ledgerUnavailable

    var errorDescription: String? {
        switch self {
        case .capacityExceeded:
            "Remote deletion is still pending. No new audio was uploaded. Check the provider connection and credentials, then retry, or use local recognition."
        case .ledgerUnavailable:
            "Pending remote deletion records could not be read. The existing file was preserved and new remote resources are blocked. Restore the records and retry, or use local recognition."
        }
    }
}

/// Persists only resource IDs and a one-way account fingerprint, never keys,
/// audio, or transcripts. Failed deletion is retried when that account is used.
actor RemoteResourceCleanup {
    static let shared = RemoteResourceCleanup()
    static let capacity = 256
    private static let retryBatchSize = 16
    private struct Pending: Codable, Equatable {
        let provider: String
        let account: String
        let path: String
        var ready = false
    }
    private let file: URL
    private var pending: [Pending]
    private var needsReload = false
    private var draining = Set<String>()
    private var reservations: [UUID: Int] = [:]

    init(directory: URL = AppPaths.applicationSupportDirectory) {
        file = directory.appendingPathComponent("pending-remote-cleanup.json")
        do { pending = try Self.readPending(from: file) }
        catch { pending = []; needsReload = true }
    }

    var pendingCount: Int { pending.count }

    /// Reserve before the first upload so reaching the limit never drops an
    /// already-created resource. Legacy overflow remains available for cleanup.
    func reserve(_ count: Int) throws -> UUID {
        try reloadIfNeeded()
        guard count > 0, count <= Self.capacity,
              pending.count + reservations.values.reduce(0, +) <= Self.capacity - count else {
            throw RemoteResourceCleanupError.capacityExceeded
        }
        // Fail before uploading if the cleanup ledger cannot be persisted.
        try persist()
        let id = UUID()
        reservations[id] = count
        return id
    }

    func release(_ reservation: UUID) {
        reservations.removeValue(forKey: reservation)
    }

    func register(provider: String, path: String, apiKey: String, reservation: UUID) throws {
        guard Self.destination(provider: provider, path: path) != nil else { throw URLError(.badURL) }
        guard let remaining = reservations[reservation], remaining > 0 else {
            throw RemoteResourceCleanupError.capacityExceeded
        }
        reservations[reservation] = remaining - 1
        let item = Pending(provider: provider, account: Self.fingerprint(apiKey), path: path)
        if !pending.contains(where: { $0.provider == item.provider && $0.account == item.account && $0.path == item.path }) {
            pending.append(item)
        }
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

    @discardableResult
    func retry(provider: String, apiKey: String, session: URLSession) -> Task<Void, Never>? {
        do { try reloadIfNeeded() } catch { return nil }
        let account = Self.fingerprint(apiKey)
        guard draining.insert(provider + account).inserted else { return nil }
        return Task {
            defer { draining.remove(provider + account) }
            for attempt in 0..<3 {
                if attempt > 0 { try? await Task.sleep(for: .seconds(attempt * 2)) }
                let items = pending.filter { $0.ready && $0.provider == provider && $0.account == account }
                    .prefix(Self.retryBatchSize)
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
                    } else if let index = pending.firstIndex(of: item) {
                        // Rotate failed IDs behind untouched work; a broken
                        // resource must not permanently starve the backlog.
                        pending.append(pending.remove(at: index))
                        try? persist()
                    }
                }
                if !pending.contains(where: { $0.ready && $0.provider == provider && $0.account == account }) { return }
            }
        }
    }

    private func persist() throws {
        guard !needsReload else { throw RemoteResourceCleanupError.ledgerUnavailable }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(pending).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func reloadIfNeeded() throws {
        guard needsReload else { return }
        do {
            pending = try Self.readPending(from: file)
            needsReload = false
        } catch { throw RemoteResourceCleanupError.ledgerUnavailable }
    }

    private static func readPending(from file: URL) throws -> [Pending] {
        var records: [Pending]
        do { records = try JSONDecoder().decode([Pending].self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        // Loaded records belong to a previous process, never an active request here.
        for index in records.indices { records[index].ready = true }
        return records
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
