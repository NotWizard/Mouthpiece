import Foundation
import SQLite3

/// All calls are synchronous and owned by HistoryRepository's actor/transaction.
struct LearningMetricsStore {
    let database: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(database: OpaquePointer?) throws {
        guard let database else { throw HistoryRepositoryError.closed }
        self.database = database
    }

    func migrate(backfillIdentities: Bool) throws {
        try execute("""
            CREATE TABLE IF NOT EXISTS learning_sessions (
                history_id INTEGER PRIMARY KEY REFERENCES transcriptions(id) ON DELETE CASCADE,
                origin_session_id TEXT NOT NULL, payload TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS learning_vocabulary_snapshots (version TEXT PRIMARY KEY, payload TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS learning_requests (
                request_id TEXT NOT NULL,
                history_id INTEGER NOT NULL REFERENCES transcriptions(id) ON DELETE CASCADE,
                snapshot_version TEXT NOT NULL REFERENCES learning_vocabulary_snapshots(version), payload TEXT NOT NULL,
                PRIMARY KEY(history_id,request_id));
            CREATE TABLE IF NOT EXISTS learning_term_events (
                sequence INTEGER PRIMARY KEY AUTOINCREMENT, event_id TEXT NOT NULL UNIQUE,
                term_id TEXT NOT NULL, occurred_at REAL NOT NULL, payload TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS learning_training_sources (
                term_id TEXT NOT NULL, history_id INTEGER NOT NULL REFERENCES transcriptions(id) ON DELETE CASCADE,
                origin_session_id TEXT, PRIMARY KEY(term_id, history_id));
            CREATE INDEX IF NOT EXISTS idx_learning_request_history ON learning_requests(history_id);
            CREATE INDEX IF NOT EXISTS idx_learning_event_term ON learning_term_events(term_id, occurred_at);
            CREATE INDEX IF NOT EXISTS idx_learned_identity ON learned_terms(stable_id);
            """)
        guard backfillIdentities else { return }
        let rows = try prepare("SELECT term_key, payload FROM learned_terms")
        defer { sqlite3_finalize(rows) }
        while try next(rows) {
            guard let key = text(rows, 0), let payload = text(rows, 1),
                  var term = try? JSONDecoder().decode(LearnedTerm.self, from: Data(payload.utf8)) else { continue }
            if term.stableID == nil { term.stableID = UUID() }
            let update = try prepare("UPDATE learned_terms SET stable_id=?, payload=? WHERE term_key=?")
            defer { sqlite3_finalize(update) }
            bind(term.stableID?.uuidString, to: update, at: 1)
            bind(try encode(term), to: update, at: 2)
            bind(key, to: update, at: 3)
            try done(update)
        }
    }

    func save(_ context: LearningSessionContext, historyID: Int64) throws {
        var header = context
        header.requests = []
        let session = try prepare("INSERT OR REPLACE INTO learning_sessions(history_id, origin_session_id, payload) VALUES (?,?,?)")
        defer { sqlite3_finalize(session) }
        sqlite3_bind_int64(session, 1, historyID)
        bind(context.originSessionID.uuidString, to: session, at: 2)
        bind(try encode(header), to: session, at: 3)
        try done(session)
        for request in context.requests where request.originSessionID == context.originSessionID {
            try Task.checkCancellation()
            let snapshot = try prepare("INSERT OR IGNORE INTO learning_vocabulary_snapshots(version,payload) VALUES (?,?)")
            defer { sqlite3_finalize(snapshot) }
            bind(request.vocabulary.version, to: snapshot, at: 1)
            bind(try encode(request.vocabulary), to: snapshot, at: 2)
            try done(snapshot)
            let row = try prepare("INSERT OR REPLACE INTO learning_requests(request_id,history_id,snapshot_version,payload) VALUES (?,?,?,?)")
            defer { sqlite3_finalize(row) }
            bind(request.id.uuidString, to: row, at: 1)
            sqlite3_bind_int64(row, 2, historyID)
            bind(request.vocabulary.version, to: row, at: 3)
            bind(try encode(StoredLearningRequest(request)), to: row, at: 4)
            try done(row)
        }
    }

    func contexts(historyID: Int64? = nil) throws -> [Int64: LearningSessionContext] {
        let filter = historyID.map { "WHERE history_id=\($0)" } ?? ""
        let rows = try prepare("SELECT history_id,payload FROM learning_sessions \(filter)")
        defer { sqlite3_finalize(rows) }
        var result: [Int64: LearningSessionContext] = [:]
        while try next(rows) {
            guard let payload = text(rows, 1),
                  let context = try? JSONDecoder().decode(LearningSessionContext.self, from: Data(payload.utf8)) else { continue }
            result[sqlite3_column_int64(rows, 0)] = context
        }
        let requestFilter = historyID.map { "WHERE r.history_id=\($0)" } ?? ""
        let requests = try prepare("""
            SELECT r.history_id,r.payload,v.payload FROM learning_requests r
            JOIN learning_vocabulary_snapshots v ON v.version=r.snapshot_version \(requestFilter)
            """)
        defer { sqlite3_finalize(requests) }
        while try next(requests) {
            guard let payload = text(requests, 1), let snapshot = text(requests, 2),
                  let stored = try? JSONDecoder().decode(StoredLearningRequest.self, from: Data(payload.utf8)),
                  let vocabulary = try? JSONDecoder().decode(LearningVocabularySnapshot.self, from: Data(snapshot.utf8)),
                  stored.vocabularyVersion == vocabulary.version else { continue }
            let id = sqlite3_column_int64(requests, 0)
            result[id]?.requests.append(stored.request(vocabulary: vocabulary))
        }
        return result
    }

    func add(_ event: LearnedTermEvent) throws {
        let statement = try prepare("INSERT INTO learning_term_events(event_id,term_id,occurred_at,payload) VALUES (?,?,?,?)")
        defer { sqlite3_finalize(statement) }
        bind(event.id.uuidString, to: statement, at: 1)
        bind(event.stableTermID.uuidString, to: statement, at: 2)
        sqlite3_bind_double(statement, 3, event.timestamp.timeIntervalSince1970)
        bind(try encode(event), to: statement, at: 4)
        try done(statement)
    }

    func events(stableTermID: UUID? = nil) throws -> [LearnedTermEvent] {
        let filter = stableTermID == nil ? "" : "WHERE term_id=?"
        let statement = try prepare("SELECT payload FROM learning_term_events \(filter) ORDER BY occurred_at,sequence")
        defer { sqlite3_finalize(statement) }
        if let stableTermID { bind(stableTermID.uuidString, to: statement, at: 1) }
        var events: [LearnedTermEvent] = []
        while try next(statement) {
            if let payload = text(statement, 0),
               let event = try? JSONDecoder().decode(LearnedTermEvent.self, from: Data(payload.utf8)) { events.append(event) }
        }
        return events
    }

    func addTrainingSources(termID: UUID, historyIDs: [Int64]) throws {
        let statement = try prepare("""
            INSERT OR IGNORE INTO learning_training_sources(term_id,history_id,origin_session_id)
            SELECT ?,t.id,s.origin_session_id FROM transcriptions t
            LEFT JOIN learning_sessions s ON s.history_id=t.id WHERE t.id=?
            """)
        defer { sqlite3_finalize(statement) }
        for id in historyIDs {
            sqlite3_reset(statement)
            bind(termID.uuidString, to: statement, at: 1)
            sqlite3_bind_int64(statement, 2, id)
            try done(statement)
        }
    }

    func mergeTrainingSources(from source: UUID, into destination: UUID) throws {
        let statement = try prepare("""
            INSERT OR IGNORE INTO learning_training_sources(term_id,history_id,origin_session_id)
            SELECT ?,history_id,origin_session_id FROM learning_training_sources WHERE term_id=?
            """)
        defer { sqlite3_finalize(statement) }
        bind(destination.uuidString, to: statement, at: 1)
        bind(source.uuidString, to: statement, at: 2)
        try done(statement)
    }

    func removeContext(historyID: Int64) throws {
        try execute("DELETE FROM learning_requests WHERE history_id=\(historyID)")
        try execute("DELETE FROM learning_sessions WHERE history_id=\(historyID)")
        try execute("DELETE FROM learning_vocabulary_snapshots WHERE version NOT IN (SELECT snapshot_version FROM learning_requests)")
    }

    func trainingSources() throws -> [UUID: Set<UUID>] {
        let statement = try prepare("SELECT term_id,origin_session_id FROM learning_training_sources WHERE origin_session_id IS NOT NULL")
        defer { sqlite3_finalize(statement) }
        var result: [UUID: Set<UUID>] = [:]
        while try next(statement) {
            guard let term = text(statement, 0).flatMap(UUID.init(uuidString:)),
                  let origin = text(statement, 1).flatMap(UUID.init(uuidString:)) else { continue }
            result[term, default: []].insert(origin)
        }
        return result
    }

    func pruneOrphans() throws {
        try execute("""
            DELETE FROM learning_vocabulary_snapshots WHERE version NOT IN (SELECT snapshot_version FROM learning_requests);
            DELETE FROM learning_term_events WHERE term_id NOT IN (SELECT stable_id FROM learned_terms WHERE stable_id IS NOT NULL);
            DELETE FROM learning_training_sources WHERE term_id NOT IN (SELECT stable_id FROM learned_terms WHERE stable_id IS NOT NULL);
            """)
    }

    func clear() throws {
        try execute("""
            DELETE FROM learning_requests;
            DELETE FROM learning_sessions;
            DELETE FROM learning_vocabulary_snapshots;
            DELETE FROM learning_term_events;
            DELETE FROM learning_training_sources;
            """)
    }

    private func encode(_ value: some Encodable) throws -> String {
        String(bytes: try JSONEncoder().encode(value), encoding: .utf8)!
    }

    private func text(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }

    private func bind(_ value: String?, to statement: OpaquePointer?, at index: Int32) {
        if let value { sqlite3_bind_text(statement, index, value, -1, Self.transient) }
        else { sqlite3_bind_null(statement, index) }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw error() }
        return statement
    }

    private func done(_ statement: OpaquePointer?) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else { throw error() }
    }

    private func next(_ statement: OpaquePointer?) throws -> Bool {
        try Task.checkCancellation()
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw error()
        }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }

    private func error() -> HistoryRepositoryError { .sqlite(message: String(cString: sqlite3_errmsg(database))) }
}

private struct StoredLearningRequest: Codable {
    var metadata: LearningRequestRecord
    var vocabularyVersion: String

    init(_ request: LearningRequestRecord) {
        metadata = request
        vocabularyVersion = request.vocabulary.version
        // The immutable snapshot is stored once, independently of retries.
        metadata.vocabulary = LearningVocabularySnapshot(terms: [], mechanism: "reference")
    }

    func request(vocabulary: LearningVocabularySnapshot) -> LearningRequestRecord {
        var request = metadata
        request.vocabulary = vocabulary
        return request
    }
}
