import Foundation
import SQLite3
import Darwin

struct TranscriptionRecord: Identifiable, Equatable, Sendable {
    let id: Int64
    let text: String
    let rawText: String?
    let timestamp: Date
    let completion: String

    init(id: Int64, text: String, rawText: String?, timestamp: Date, completion: String = "complete") {
        self.id = id
        self.text = text
        self.rawText = rawText
        self.timestamp = timestamp
        self.completion = completion
    }
}

enum HistoryRepositoryError: LocalizedError {
    case sqlite(message: String)
    case closed

    var errorDescription: String? {
        switch self {
        case .sqlite(let message): message
        case .closed: "The history database is closed."
        }
    }
}

enum DictionaryMutationError: Error {
    case invalidWord, duplicateWord, staleWord
}

actor HistoryRepository {
    // Defaults remain conservative; the privacy settings can shorten retention.
    static let retentionDays = 90
    static let retentionMaxRows = 2000
    // 累计删除行数达到该阈值时执行一次 VACUUM 回收空间。
    private static let vacuumThreshold = 200
    // P2-17: 攒够 N 次写入再跑一次保留清理，避免每次 save() 都做 self-anti-join——
    // 原实现每条写入都跑 DELETE ... NOT IN (SELECT ...)，行数增大后代价显著。
    // 选 32 而非 64：兼顾"超出保留窗口的最坏延迟"（<= 32 条 ≈ 用户几分钟到几十分钟
    // 的听写量）与"减少低价值 prune 次数"（100 条写入 3 次而非 100 次）。启动时另外
    // 从 init() 强制跑一次，保证冷启动就能收敛到窗口内。
    static let pruneEveryNWrites = 32

    private let connection: SQLiteConnection
    private let databaseURL: URL
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private var database: OpaquePointer? { connection.pointer }
    private var prunedRowsSinceVacuum = 0
    // P2-17: 距上次 save 触发 prune 已累积多少次写入；达到 pruneEveryNWrites 才触发一次。
    private var writesSincePrune = 0
    private var configuredRetentionDays = retentionDays
    private var configuredMaximumRecords = retentionMaxRows
    private var learningEpoch = UUID()
    // P1-8: 默认为 nil 以保留 HEAD 行为；生产可注入 { msg in Task { await logger.write(.info, msg) } }
    // 让 save() 内部隐式触发的 prune 也被记录（当前 AppEnvironment 仅记录启动期 prune）。
    // 由测试 testPruneEmitsInfoLogWhenRowsRemoved 驱动，断言 non-zero 删除时触发一次。
    private let pruneLogger: (@Sendable (String) -> Void)?
    // P2-17: 每次 prune() 被调用时触发一次（与是否有删除无关），仅供测试观察调用频次；
    // 用途上与 pruneLogger 正交——pruneLogger 描述"删了几条"，pruneObserver 描述"跑了几次"。
    private let pruneObserver: (@Sendable () -> Void)?

    init(
        databaseURL: URL = AppPaths.databaseURL,
        pruneLogger: (@Sendable (String) -> Void)? = nil,
        pruneObserver: (@Sendable () -> Void)? = nil
    ) throws {
        self.databaseURL = databaseURL
        self.pruneLogger = pruneLogger
        self.pruneObserver = pruneObserver
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var handle: OpaquePointer?
        guard sqlite3_open_v2(
            databaseURL.path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Unable to open database"
            if let handle { sqlite3_close(handle) }
            throw HistoryRepositoryError.sqlite(message: message)
        }
        connection = SQLiteConnection(pointer: handle)
        try Self.configureAndMigrate(handle)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path)
    }

    // P1-7: 关闭前兜底 checkpoint 一次——delete(id:) 依赖 secure_delete=ON 就地清零，
    // 但被清零的帧仍在 -wal 里，直到默认 4MB 阈值触发自动 checkpoint 才回写。选择
    // per-shutdown 而不是"WAL 超过 N MB 主动 checkpoint"：前者零状态、零计数器，
    // 后者需要在每次 delete/save 后额外查 PRAGMA wal_autocheckpoint 页大小，收益不
    // 明显。SQLITE_OPEN_FULLMUTEX 保证在 nonisolated deinit 中调用是线程安全的。
    deinit {
        guard let handle = connection.pointer else { return }
        sqlite3_exec(handle, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
    }

    /// Call only after stopping the owners that can enqueue history writes.
    /// Actor serialization ensures all statements from earlier operations have
    /// been finalized before the connection is closed.
    func close() throws {
        guard let handle = database else { return }
        try execute("PRAGMA wal_checkpoint(TRUNCATE)")
        guard sqlite3_close_v2(handle) == SQLITE_OK else { throw currentError() }
        connection.pointer = nil
    }

    func save(text: String, rawText: String?, completion: String = "complete",
              learningContext: LearningSessionContext? = nil,
              canSaveLearning: @Sendable () -> Bool = { true },
              canSave: @Sendable () -> Bool = { true }) throws -> TranscriptionRecord {
        try Task.checkCancellation()
        guard canSave() else { throw CancellationError() }
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty else {
            throw HistoryRepositoryError.sqlite(message: "Cannot save an empty transcription")
        }
        guard ["complete", "partial"].contains(completion) else {
            throw HistoryRepositoryError.sqlite(message: "Invalid transcription completion status")
        }
        let sql = "INSERT INTO transcriptions (text, raw_text, completion) VALUES (?, ?, ?)"
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, cleanText, -1, Self.transient)
        if let rawText {
            sqlite3_bind_text(statement, 2, rawText, -1, Self.transient)
        } else {
            sqlite3_bind_null(statement, 2)
        }
        sqlite3_bind_text(statement, 3, completion, -1, Self.transient)
        let saved: TranscriptionRecord
        try execute("BEGIN IMMEDIATE TRANSACTION")
        do {
            try Task.checkCancellation()
            guard canSave() else { throw CancellationError() }
            try stepDone(statement)
            saved = try record(id: sqlite3_last_insert_rowid(database))
            if let learningContext, learningContext.learningEpoch == learningEpoch, canSaveLearning() {
                try LearningMetricsStore(database: database).save(learningContext, historyID: saved.id)
            }
            try Task.checkCancellation()
            guard canSave() else { throw CancellationError() }
            if !canSaveLearning() { try LearningMetricsStore(database: database).removeContext(historyID: saved.id) }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        // P2-17: 攒够 pruneEveryNWrites 次写入才跑一次保留清理——避免每条 save() 都做
        // self-anti-join，同时保证长期运行的会话最终仍会收敛到保留窗口内。
        // 冷启动的一次由 init() 负责；此处失败不影响本次保存结果。
        writesSincePrune += 1
        if writesSincePrune >= Self.pruneEveryNWrites {
            writesSincePrune = 0
            _ = try? prune()
        }
        return saved
    }

    /// F1: 删除超出保留窗口（天数/行数上限）的最旧记录，返回删除行数；
    /// 累计删除较多时执行一次 VACUUM。在 actor 串行环境内运行，避免并发写冲突。
    @discardableResult
    func prune(now: Date = Date()) throws -> Int {
        // P2-17: 每次 prune() 都通知观察者，与是否有删除无关——测试用它计数调用频次。
        pruneObserver?()
        var deleted = 0
        let cutoff = now.addingTimeInterval(-TimeInterval(configuredRetentionDays) * 86_400)
        let expired = try prepare("DELETE FROM transcriptions WHERE timestamp < ?")
        defer { sqlite3_finalize(expired) }
        sqlite3_bind_text(expired, 1, SQLiteDateParser.string(from: cutoff), -1, Self.transient)
        try stepDone(expired)
        deleted += Int(sqlite3_changes(database))

        // P2-17: 用 IN + LIMIT -1 OFFSET 替代 NOT IN + LIMIT——语义等价（都是"保留最新 N 条、
        // 删除其余最旧的"），但 IN + OFFSET 让 SQLite 沿 timestamp 索引走一次即可，
        // 避免原 NOT IN 子查询的 self-anti-join。ORDER BY timestamp DESC, id DESC 保持
        // 与旧查询一致（并列 timestamp 时 id 大者留下）。
        let overflow = try prepare("""
            DELETE FROM transcriptions WHERE id IN (
              SELECT id FROM transcriptions ORDER BY timestamp DESC, id DESC LIMIT -1 OFFSET ?
            )
            """)
        defer { sqlite3_finalize(overflow) }
        sqlite3_bind_int(overflow, 1, Int32(configuredMaximumRecords))
        try stepDone(overflow)
        deleted += Int(sqlite3_changes(database))

        guard deleted > 0 else { return 0 }
        try scrubLearningEvidence()
        // P1-8: 仅在真实发生删除时发一次；VACUUM 报错不吞掉观察点。
        pruneLogger?("History prune removed \(deleted) records")
        prunedRowsSinceVacuum += deleted
        if prunedRowsSinceVacuum >= Self.vacuumThreshold {
            prunedRowsSinceVacuum = 0
            try execute("VACUUM")
        }
        return deleted
    }

    func recent(limit: Int = 50, offset: Int = 0) throws -> [TranscriptionRecord] {
        let statement = try prepare(
            "SELECT id, text, raw_text, timestamp, completion FROM transcriptions ORDER BY timestamp DESC, id DESC LIMIT ? OFFSET ?"
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(max(1, min(limit, 1_000))))
        sqlite3_bind_int(statement, 2, Int32(max(0, offset)))
        return try collectRecords(statement)
    }

    /// D7: 在 SQL 层做大小写不敏感的 LIKE 搜索（转义 %/_/\），命中整理稿或原始稿任一列。
    func search(query: String, limit: Int = 50, offset: Int = 0) throws -> [TranscriptionRecord] {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return try recent(limit: limit, offset: offset) }
        let pattern = "%\(Self.escapeLikePattern(clean))%"
        let statement = try prepare("""
            SELECT id, text, raw_text, timestamp, completion FROM transcriptions
            WHERE text LIKE ?1 ESCAPE '\\' OR raw_text LIKE ?1 ESCAPE '\\'
            ORDER BY timestamp DESC, id DESC LIMIT ?2 OFFSET ?3
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, pattern, -1, Self.transient)
        sqlite3_bind_int(statement, 2, Int32(max(1, min(limit, 1_000))))
        sqlite3_bind_int(statement, 3, Int32(max(0, offset)))
        return try collectRecords(statement)
    }

    static func escapeLikePattern(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    func delete(id: Int64) throws {
        let statement = try prepare("DELETE FROM transcriptions WHERE id = ?")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        try stepDone(statement)
        try scrubLearningEvidence()
    }

    func restore(_ record: TranscriptionRecord) throws {
        let statement = try prepare(
            "INSERT OR REPLACE INTO transcriptions (id, text, raw_text, timestamp, completion) VALUES (?, ?, ?, ?, ?)"
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, record.id)
        sqlite3_bind_text(statement, 2, record.text, -1, Self.transient)
        if let rawText = record.rawText {
            sqlite3_bind_text(statement, 3, rawText, -1, Self.transient)
        } else {
            sqlite3_bind_null(statement, 3)
        }
        sqlite3_bind_text(statement, 4, SQLiteDateParser.string(from: record.timestamp), -1, Self.transient)
        sqlite3_bind_text(statement, 5, record.completion, -1, Self.transient)
        try stepDone(statement)
    }

    func clear() throws {
        try execute("DELETE FROM transcriptions")
        learningEpoch = UUID()
        try execute("DELETE FROM app_metadata WHERE key='learning_retry_state'")
        try scrubLearningEvidence()
        // P1-7: DELETE 已按 secure_delete=ON 就地清零本次删除的页面，但 WAL 里的
        // 历史 INSERT 帧和早于本修复的 freelist 页仍是明文。checkpoint(TRUNCATE)
        // 把待写帧回写主库并把 -wal 截断为 0 字节；随后 VACUUM 重写整库覆盖历史
        // freelist。checkpoint 因 BUSY 失败时不阻断，VACUUM 自身也会重写文件。
        try? execute("PRAGMA wal_checkpoint(TRUNCATE)")
        try execute("VACUUM")
    }

    func dictionary() throws -> [String] {
        let statement = try prepare("SELECT word FROM custom_dictionary ORDER BY id ASC")
        defer { sqlite3_finalize(statement) }
        var words: [String] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                if let value = sqlite3_column_text(statement, 0) {
                    words.append(String(cString: value))
                }
            case SQLITE_DONE:
                return words
            default:
                throw currentError()
            }
        }
    }

    func replaceDictionary(_ words: [String], now: Date = .now) throws {
        try mutateDictionary(now: now) { _ in words }
    }

    func addDictionaryWord(_ word: String, now: Date = .now) throws {
        try mutateDictionary(now: now) { words in
            let clean = word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { throw DictionaryMutationError.invalidWord }
            guard !words.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) else {
                throw DictionaryMutationError.duplicateWord
            }
            return words + [clean]
        }
    }

    func renameDictionaryWord(_ old: String, to new: String, now: Date = .now) throws {
        try mutateDictionary(now: now) { words in
            guard let index = words.firstIndex(of: old) else { throw DictionaryMutationError.staleWord }
            let clean = new.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { throw DictionaryMutationError.invalidWord }
            guard !words.enumerated().contains(where: { $0.offset != index && $0.element.caseInsensitiveCompare(clean) == .orderedSame }) else {
                throw DictionaryMutationError.duplicateWord
            }
            var updated = words
            updated[index] = clean
            return updated
        }
    }

    func removeDictionaryWord(_ word: String, now: Date = .now) throws {
        try mutateDictionary(now: now) { words in
            guard words.contains(word) else { throw DictionaryMutationError.staleWord }
            return words.filter { $0 != word }
        }
    }

    /// Read and apply one user intent within the same transaction. UI snapshots
    /// cannot replace words added by another edit or a concurrent approval.
    private func mutateDictionary(now: Date, _ update: ([String]) throws -> [String]) throws {
        try Task.checkCancellation()
        try execute("BEGIN IMMEDIATE TRANSACTION")
        do {
            try writeDictionary(update(dictionary()))
            let canonical = Set(try dictionary().map { $0.lowercased() })
            for var term in try learnedTerms() where term.status == "accepted" && !canonical.contains(term.id) {
                term.status = "disabled"
                try saveLearnedTerm(term)
                if let id = term.stableID {
                    try LearningMetricsStore(database: database).add(
                        LearnedTermEvent(stableTermID: id, kind: .disabled, timestamp: now, spelling: term.term))
                }
            }
            try execute("INSERT OR REPLACE INTO app_metadata(key, value) VALUES ('dictionary_migrated', '1')")
            try Task.checkCancellation()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func writeDictionary(_ words: [String]) throws {
        try execute("DELETE FROM custom_dictionary")
        let statement = try prepare("INSERT OR IGNORE INTO custom_dictionary (word) VALUES (?)")
        defer { sqlite3_finalize(statement) }
        var seen = Set<String>()
        for word in words {
            let clean = word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seen.insert(clean.lowercased()).inserted else { continue }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            sqlite3_bind_text(statement, 1, clean, -1, Self.transient)
            try stepDone(statement)
        }
    }

    func migrateDictionaryIfNeeded(preferredTerms: [String]) throws -> [String] {
        let statement = try prepare("SELECT value FROM app_metadata WHERE key = 'dictionary_migrated'")
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { try replaceDictionary(preferredTerms) }
        else if result != SQLITE_ROW { throw currentError() }
        return try dictionary()
    }

    func configureRetention(days: Int, maximumRecords: Int) {
        configuredRetentionDays = max(1, min(365, days))
        configuredMaximumRecords = max(100, min(10_000, maximumRecords))
    }

    /// SQLite's backup API includes committed WAL pages in one consistent copy.
    /// The destination must be new, so an export cannot overwrite user files.
    func exportBackup(to destination: URL) throws {
        guard let database else { throw HistoryRepositoryError.closed }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw HistoryRepositoryError.sqlite(message: "Choose a new backup file.")
        }
        let descriptor = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else {
            throw HistoryRepositoryError.sqlite(message: "The backup file could not be created.")
        }
        Darwin.close(descriptor)
        var output: OpaquePointer?
        var completed = false
        defer {
            if let output { sqlite3_close(output) }
            if !completed { try? FileManager.default.removeItem(at: destination) }
        }
        guard sqlite3_open_v2(destination.path, &output, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let backup = sqlite3_backup_init(output, "main", database, "main") else {
            throw HistoryRepositoryError.sqlite(message: "The history backup could not be opened.")
        }
        let step = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard step == SQLITE_DONE, finish == SQLITE_OK else {
            throw HistoryRepositoryError.sqlite(message: "The history backup did not complete. Try again.")
        }
        completed = true
    }

    private func record(id: Int64) throws -> TranscriptionRecord {
        let statement = try prepare(
            "SELECT id, text, raw_text, timestamp, completion FROM transcriptions WHERE id = ?"
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW else {
            if result != SQLITE_DONE { throw currentError() }
            throw HistoryRepositoryError.sqlite(message: "Inserted transcription could not be read")
        }
        return Self.decodeRecord(statement)
    }

    private func collectRecords(_ statement: OpaquePointer?) throws -> [TranscriptionRecord] {
        var records: [TranscriptionRecord] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                records.append(Self.decodeRecord(statement))
            case SQLITE_DONE:
                return records
            default:
                throw currentError()
            }
        }
    }

    private static func decodeRecord(_ statement: OpaquePointer?) -> TranscriptionRecord {
        let id = sqlite3_column_int64(statement, 0)
        let text = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
        let rawText = sqlite3_column_text(statement, 2).map { String(cString: $0) }
        let timestampText = sqlite3_column_text(statement, 3).map { String(cString: $0) } ?? ""
        return TranscriptionRecord(
            id: id,
            text: text,
            rawText: rawText,
            timestamp: SQLiteDateParser.date(from: timestampText),
            completion: sqlite3_column_text(statement, 4).map { String(cString: $0) } ?? "complete"
        )
    }

    private static func configureAndMigrate(_ database: OpaquePointer?) throws {
        var version: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA user_version", -1, &version, nil) == SQLITE_OK else {
            throw HistoryRepositoryError.sqlite(message: "The database version could not be read.")
        }
        let versionRead = sqlite3_step(version)
        let supported = versionRead == SQLITE_ROW && sqlite3_column_int(version, 0) <= 4
        sqlite3_finalize(version)
        guard supported else {
            throw HistoryRepositoryError.sqlite(message: "This history requires a newer Mouthpiece version.")
        }
        try execute(database, "PRAGMA journal_mode=WAL")
        // F7: 写锁竞争时最多等待 3 秒，避免并发访问直接抛 SQLITE_BUSY。
        try execute(database, "PRAGMA busy_timeout=3000")
        // P1-7: 每次打开都开启 secure_delete，让后续 DELETE 就地用零覆写被释放的
        // 页面，避免明文听写记录残留在 freelist；历史 freelist 需 VACUUM 才能回收
        // （见 clear()/prune()）。选 ON 而非 FAST：FAST 会跳过增大 I/O 的覆写，
        // 留下取证痕迹，不符合隐私目标（sqlite.org/pragma.html#pragma_secure_delete）。
        try execute(database, "PRAGMA secure_delete=ON")
        try execute(database, "PRAGMA foreign_keys=ON")
        try execute(database, """
            CREATE TABLE IF NOT EXISTS transcriptions (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              text TEXT NOT NULL,
              raw_text TEXT,
              timestamp DATETIME DEFAULT CURRENT_TIMESTAMP,
              created_at DATETIME DEFAULT CURRENT_TIMESTAMP
            )
            """)
        let transcriptionColumns = try columnNames(database, table: "transcriptions")
        if !transcriptionColumns.contains("raw_text") {
            try execute(database, "ALTER TABLE transcriptions ADD COLUMN raw_text TEXT")
        }
        try execute(
            database,
            "CREATE INDEX IF NOT EXISTS idx_transcriptions_timestamp ON transcriptions(timestamp DESC)"
        )
        try execute(database, """
            CREATE TABLE IF NOT EXISTS custom_dictionary (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              word TEXT NOT NULL UNIQUE,
              created_at DATETIME DEFAULT CURRENT_TIMESTAMP
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS correction_samples (
              history_id INTEGER PRIMARY KEY REFERENCES transcriptions(id) ON DELETE CASCADE,
              payload TEXT NOT NULL,
              processed INTEGER NOT NULL DEFAULT 0
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS learned_terms (
              term_key TEXT PRIMARY KEY,
              payload TEXT NOT NULL
            )
            """)
        try execute(database, "CREATE TABLE IF NOT EXISTS app_metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        try execute(database, "BEGIN IMMEDIATE TRANSACTION")
        do {
            if !transcriptionColumns.contains("completion") {
                try execute(database, "ALTER TABLE transcriptions ADD COLUMN completion TEXT NOT NULL DEFAULT 'complete'")
            }
            let sampleColumns = try columnNames(database, table: "correction_samples")
            for (name, type) in [
                ("ready", "INTEGER NOT NULL DEFAULT 1"), ("revision", "TEXT NOT NULL DEFAULT ''"),
                ("has_correction", "INTEGER NOT NULL DEFAULT 0"), ("capture_outcome", "TEXT"),
                ("cohort", "TEXT"), ("quarantined", "INTEGER NOT NULL DEFAULT 0"),
                ("source_name", "TEXT NOT NULL DEFAULT ''"), ("source_bundle", "TEXT"), ("reviewed_exclusions", "TEXT"),
            ] where !sampleColumns.contains(name) {
                try execute(database, "ALTER TABLE correction_samples ADD COLUMN \(name) \(type)")
            }
            let termColumns = try columnNames(database, table: "learned_terms")
            for (name, type) in [("status", "TEXT NOT NULL DEFAULT 'pending'"), ("quarantined", "INTEGER NOT NULL DEFAULT 0"), ("stable_id", "TEXT")]
                where !termColumns.contains(name) {
                try execute(database, "ALTER TABLE learned_terms ADD COLUMN \(name) \(type)")
            }
            if !sampleColumns.contains("revision") {
                try backfillLearningColumns(database)
            }
            if !Set(["source_name", "source_bundle", "reviewed_exclusions"]).isSubset(of: sampleColumns) {
                try backfillLearningSources(database)
            }
            try LearningMetricsStore(database: database).migrate(backfillIdentities: !termColumns.contains("stable_id"))
            try execute(database, "CREATE INDEX IF NOT EXISTS idx_correction_queue ON correction_samples(processed, quarantined, ready, history_id)")
            try execute(database, "CREATE INDEX IF NOT EXISTS idx_learned_status ON learned_terms(quarantined, status, term_key)")
            try execute(database, "PRAGMA user_version=4")
            try execute(database, "COMMIT")
        } catch {
            try? execute(database, "ROLLBACK")
            throw error
        }
    }

    private static func backfillLearningColumns(_ database: OpaquePointer?) throws {
        for table in ["correction_samples", "learned_terms"] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, "SELECT rowid, payload FROM \(table)", -1, &statement, nil) == SQLITE_OK else {
                throw HistoryRepositoryError.sqlite(message: "Could not migrate learning records.")
            }
            defer { sqlite3_finalize(statement) }
            while true {
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW, let value = sqlite3_column_text(statement, 1) else {
                    throw HistoryRepositoryError.sqlite(message: "Could not read learning records during migration.")
                }
                let id = sqlite3_column_int64(statement, 0)
                let bytes = Data(String(cString: value).utf8)
                let assignments: String
                if table == "correction_samples", let sample = try? JSONDecoder().decode(CorrectionSample.self, from: bytes) {
                    assignments = "ready=\(sample.ready ? 1 : 0), has_correction=\(sample.hasCorrection ? 1 : 0), revision='\(sample.revision.uuidString)'"
                } else if table == "learned_terms", let term = try? JSONDecoder().decode(LearnedTerm.self, from: bytes),
                          ["pending", "accepted", "ignored", "disabled"].contains(term.status) {
                    assignments = "status='\(term.status)'"
                } else { assignments = "quarantined=1" }
                try execute(database, "UPDATE \(table) SET \(assignments) WHERE rowid=\(id)")
            }
        }
    }

    private static func backfillLearningSources(_ database: OpaquePointer?) throws {
        var rows: OpaquePointer?
        var update: OpaquePointer?
        defer { sqlite3_finalize(rows); sqlite3_finalize(update) }
        guard sqlite3_prepare_v2(database, "SELECT history_id, payload FROM correction_samples", -1, &rows, nil) == SQLITE_OK,
              sqlite3_prepare_v2(database, "UPDATE correction_samples SET source_name=?, source_bundle=?, reviewed_exclusions=? WHERE history_id=?",
                                 -1, &update, nil) == SQLITE_OK else {
            throw HistoryRepositoryError.sqlite(message: "Could not migrate learning source metadata.")
        }
        while true {
            let status = sqlite3_step(rows)
            if status == SQLITE_DONE { return }
            guard status == SQLITE_ROW, let payload = sqlite3_column_text(rows, 1) else {
                throw HistoryRepositoryError.sqlite(message: "Could not read learning source metadata.")
            }
            let id = sqlite3_column_int64(rows, 0)
            guard let sample = try? JSONDecoder().decode(CorrectionSample.self, from: Data(String(cString: payload).utf8)) else {
                try execute(database, "UPDATE correction_samples SET quarantined=1 WHERE history_id=\(id)")
                continue
            }
            sqlite3_reset(update)
            try bindLearningSource(sample, to: update, startingAt: 1)
            sqlite3_bind_int64(update, 4, id)
            guard sqlite3_step(update) == SQLITE_DONE else {
                throw HistoryRepositoryError.sqlite(message: "Could not save learning source metadata.")
            }
        }
    }

    private static func normalizedSource(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().precomposedStringWithCanonicalMapping
    }

    private static func exclusionPolicyKey(_ applications: [String]) throws -> String {
        let normalized = CorrectionSample.normalizedExcludedApplications(applications).map { $0.precomposedStringWithCanonicalMapping }
        return try JSONEncoder().encode(normalized).base64EncodedString()
    }

    private static func bindLearningSource(_ sample: CorrectionSample, to statement: OpaquePointer?, startingAt index: Int32) throws {
        sqlite3_bind_text(statement, index, normalizedSource(sample.application), -1, transient)
        let bundle = sample.applicationBundleIdentifier.map(normalizedSource) ?? ""
        if bundle.isEmpty { sqlite3_bind_null(statement, index + 1) } else { sqlite3_bind_text(statement, index + 1, bundle, -1, transient) }
        if let reviewed = sample.reviewedExcludedApplications {
            sqlite3_bind_text(statement, index + 2, try exclusionPolicyKey(reviewed), -1, transient)
        } else { sqlite3_bind_null(statement, index + 2) }
    }

    private static func columnNames(_ database: OpaquePointer?, table: String) throws -> Set<String> {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA table_info(\(table))", -1, &statement, nil) == SQLITE_OK else {
            throw HistoryRepositoryError.sqlite(
                message: database.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite error"
            )
        }
        defer { sqlite3_finalize(statement) }
        var names = Set<String>()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                if let name = sqlite3_column_text(statement, 1) {
                    names.insert(String(cString: name))
                }
            case SQLITE_DONE:
                return names
            default:
                throw HistoryRepositoryError.sqlite(
                    message: database.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite error"
                )
            }
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        guard let database else { throw HistoryRepositoryError.closed }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw currentError()
        }
        return statement
    }

    private func stepDone(_ statement: OpaquePointer?) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else { throw currentError() }
    }

    private func execute(_ sql: String) throws {
        guard let database else { throw HistoryRepositoryError.closed }
        try Self.execute(database, sql)
    }

    private static func execute(_ database: OpaquePointer?, _ sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? "SQLite error"
            sqlite3_free(errorMessage)
            throw HistoryRepositoryError.sqlite(message: message)
        }
    }

    private func currentError() -> HistoryRepositoryError {
        .sqlite(message: database.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite error")
    }
}

extension HistoryRepository {
    func correctionEpoch() -> UUID { learningEpoch }

    func learningRetryState() throws -> LearningRetryState? {
        let statement = try prepare("SELECT value FROM app_metadata WHERE key='learning_retry_state'")
        defer { sqlite3_finalize(statement) }
        switch sqlite3_step(statement) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            guard let text = sqlite3_column_text(statement, 0),
                  let state = try? JSONDecoder().decode(LearningRetryState.self, from: Data(String(cString: text).utf8)),
                  state.isValid else {
                throw HistoryRepositoryError.sqlite(message: "The learning retry state could not be read.")
            }
            return state
        default: throw currentError()
        }
    }

    func saveLearningRetryState(_ state: LearningRetryState?, expectedEpoch: UUID,
                                canSave: @Sendable () -> Bool) throws {
        try Task.checkCancellation()
        guard expectedEpoch == learningEpoch, canSave() else { throw CancellationError() }
        try execute("BEGIN IMMEDIATE TRANSACTION")
        do {
            if let state {
                guard state.isValid else { throw CorrectionLearningError.invalidResponse }
                let check = try prepare("SELECT revision FROM correction_samples WHERE history_id=? AND ready=1 AND processed=0 AND quarantined=0")
                defer { sqlite3_finalize(check) }
                for sample in state.samples {
                    sqlite3_reset(check)
                    sqlite3_bind_int64(check, 1, sample.id)
                    let result = sqlite3_step(check)
                    guard result == SQLITE_ROW || result == SQLITE_DONE else { throw currentError() }
                    guard result == SQLITE_ROW, let revision = sqlite3_column_text(check, 0),
                          String(cString: revision) == sample.revision.uuidString else { throw CancellationError() }
                }
                let statement = try prepare("INSERT OR REPLACE INTO app_metadata(key, value) VALUES ('learning_retry_state', ?)")
                defer { sqlite3_finalize(statement) }
                let payload = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
                sqlite3_bind_text(statement, 1, payload, -1, Self.transient)
                try stepDone(statement)
            } else {
                try execute("DELETE FROM app_metadata WHERE key='learning_retry_state'")
            }
            try Task.checkCancellation()
            guard expectedEpoch == learningEpoch, canSave() else { throw CancellationError() }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func correctionSamples(pendingOnly: Bool = true, limit: Int = 10_000) throws -> [CorrectionSample] {
        let count = limit == .max ? -1 : max(1, min(10_000, limit))
        return try learningPayloads("SELECT rowid, payload FROM correction_samples WHERE quarantined=0 \(pendingOnly ? "AND processed=0" : "") ORDER BY history_id LIMIT \(count)",
                             table: "correction_samples", as: CorrectionSample.self)
    }

    func correctionSample(id: Int64) throws -> CorrectionSample? {
        try learningPayloads("SELECT rowid, payload FROM correction_samples WHERE quarantined=0 AND history_id=\(id)",
                             table: "correction_samples", as: CorrectionSample.self).first
    }

    /// A reserved cohort survives a split or retry, so its last <50 records do
    /// not wait forever for another count threshold after the first chunk commits.
    func correctionBatch(settings: AppSettings, manual: Bool) throws -> [CorrectionSample] {
        try Task.checkCancellation()
        let reserved = try eligibleCorrectionSamples(condition: "AND c.cohort IS NOT NULL",
                                                    exclusions: settings.correctionExcludedApplications, limit: 100)
        if reserved.count > 1 { return reserved }
        let daily = !manual && settings.correctionLearningSchedule == "daily"
        let beforeToday = daily ? "AND t.timestamp < '\(SQLiteDateParser.string(from: Calendar.current.startOfDay(for: .now)))'" : ""
        let pending = try eligibleCorrectionSamples(condition: "AND c.cohort IS NULL \(beforeToday)",
                                                   exclusions: settings.correctionExcludedApplications,
                                                   limit: max(1, min(100, settings.correctionLearningBatchSize) - reserved.count))
        if pending.isEmpty, !reserved.isEmpty { return reserved }
        let selected = reserved.isEmpty ? CorrectionBatch.select(pending, settings: settings, manual: manual)
            : (reserved + pending).sorted { $0.id < $1.id }
        guard !selected.isEmpty else { return [] }
        let ids = selected.map { String($0.id) }.joined(separator: ",")
        try Task.checkCancellation()
        try execute("UPDATE correction_samples SET cohort='\(UUID().uuidString)' WHERE history_id IN (\(ids))")
        return selected
    }

    private func eligibleCorrectionSamples(condition: String, exclusions: [String], limit: Int) throws -> [CorrectionSample] {
        let statement = try prepare("""
            SELECT c.history_id, c.payload FROM correction_samples c JOIN transcriptions t ON t.id=c.history_id
            WHERE c.quarantined=0 AND c.processed=0 AND c.ready=1 AND c.history_id > ? \(condition)
            ORDER BY c.history_id LIMIT 100
            """)
        defer { sqlite3_finalize(statement) }
        var cursor = Int64.min
        var selected: [CorrectionSample] = []
        while selected.count < limit {
            try Task.checkCancellation()
            sqlite3_bind_int64(statement, 1, cursor)
            var scanned = 0
            var corruptIDs: [Int64] = []
            while selected.count < limit {
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW, let text = sqlite3_column_text(statement, 1) else { throw currentError() }
                cursor = sqlite3_column_int64(statement, 0)
                scanned += 1
                if let sample = try? JSONDecoder().decode(CorrectionSample.self, from: Data(String(cString: text).utf8)) {
                    if sample.isEligibleForLearning(excludedApplications: exclusions) { selected.append(sample) }
                } else { corruptIDs.append(cursor) }
            }
            sqlite3_reset(statement)
            if !corruptIDs.isEmpty {
                try execute("UPDATE correction_samples SET quarantined=1 WHERE history_id IN (\(corruptIDs.map(String.init).joined(separator: ",")))")
            }
            if scanned < 100 { break }
        }
        return selected
    }

    func blockOversizeCorrection(_ sample: CorrectionSample) throws {
        let statement = try prepare("UPDATE correction_samples SET processed=2, capture_outcome='oversize', cohort=NULL WHERE history_id=? AND revision=?")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, sample.id)
        sqlite3_bind_text(statement, 2, sample.revision.uuidString, -1, Self.transient)
        try stepDone(statement)
    }

    func saveCorrectionSample(_ sample: CorrectionSample, expectedEpoch: UUID? = nil) throws {
        try Task.checkCancellation()
        if let expectedEpoch, expectedEpoch != learningEpoch { throw CancellationError() }
        // Deleted history must not be resurrected by a late capture callback.
        let lookup = try prepare("SELECT text, completion FROM transcriptions WHERE id=?")
        defer { sqlite3_finalize(lookup) }
        sqlite3_bind_int64(lookup, 1, sample.id)
        let result = sqlite3_step(lookup)
        guard result == SQLITE_ROW else {
            if result == SQLITE_DONE { throw CorrectionLearningError.historyMissing }
            throw currentError()
        }
        guard sqlite3_column_text(lookup, 0).map({ String(cString: $0) }) == sample.original else {
            throw CorrectionLearningError.historyMissing
        }
        guard sqlite3_column_text(lookup, 1).map({ String(cString: $0) }) == "complete" else {
            throw CorrectionLearningError.invalidCorrection
        }
        guard sample.original.utf16.count <= 16_000,
              (sample.corrected?.utf16.count ?? 0) <= 16_000 else {
            throw CorrectionLearningError.invalidCorrection
        }
        let statement = try prepare("""
            INSERT INTO correction_samples (history_id, payload, processed, ready, revision, has_correction, capture_outcome,
                                            source_name, source_bundle, reviewed_exclusions)
            VALUES (?, ?, 0, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(history_id) DO UPDATE SET payload=excluded.payload, processed=0, ready=excluded.ready,
            revision=excluded.revision, has_correction=excluded.has_correction, capture_outcome=excluded.capture_outcome, quarantined=0,
            source_name=excluded.source_name, source_bundle=excluded.source_bundle, reviewed_exclusions=excluded.reviewed_exclusions
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, sample.id)
        let json = String(decoding: try JSONEncoder().encode(sample), as: UTF8.self)
        sqlite3_bind_text(statement, 2, json, -1, Self.transient)
        sqlite3_bind_int(statement, 3, sample.ready ? 1 : 0)
        sqlite3_bind_text(statement, 4, sample.revision.uuidString, -1, Self.transient)
        sqlite3_bind_int(statement, 5, sample.hasCorrection ? 1 : 0)
        if let outcome = sample.captureOutcome { sqlite3_bind_text(statement, 6, outcome, -1, Self.transient) }
        else { sqlite3_bind_null(statement, 6) }
        try Self.bindLearningSource(sample, to: statement, startingAt: 7)
        try Task.checkCancellation()
        try stepDone(statement)
    }

    /// Finish only this observer's persisted capture, without importing text
    /// from its cancelled task or recreating a row removed by privacy cleanup.
    @discardableResult
    func finishCorrectionCapture(id: Int64, expectedEpoch: UUID, outcome: String = "finished",
                                 finalObservation: LearningObservation? = nil, expectedRevision: UUID? = nil) throws -> Bool {
        try Task.checkCancellation()
        guard expectedEpoch == learningEpoch else { return false }
        let stored: [CorrectionSample] = try learningPayloads(
            "SELECT rowid, payload FROM correction_samples WHERE history_id=\(id) AND processed=0 AND quarantined=0 AND ready=0",
            table: "correction_samples", as: CorrectionSample.self)
        guard var sample = stored.first, !sample.ready else { return false }
        let priorRevision = sample.revision
        sample.ready = true
        sample.revision = UUID()
        sample.captureOutcome = outcome
        if let finalObservation, expectedRevision == priorRevision { sample.observation = finalObservation }
        let statement = try prepare("""
            UPDATE correction_samples SET payload=?, ready=1, revision=?, capture_outcome=?
            WHERE history_id=? AND revision=? AND processed=0 AND quarantined=0 AND ready=0
            """)
        defer { sqlite3_finalize(statement) }
        let payload = String(bytes: try JSONEncoder().encode(sample), encoding: .utf8)!
        sqlite3_bind_text(statement, 1, payload, -1, Self.transient)
        sqlite3_bind_text(statement, 2, sample.revision.uuidString, -1, Self.transient)
        sqlite3_bind_text(statement, 3, outcome, -1, Self.transient)
        sqlite3_bind_int64(statement, 4, id)
        sqlite3_bind_text(statement, 5, priorRevision.uuidString, -1, Self.transient)
        try Task.checkCancellation()
        try stepDone(statement)
        return sqlite3_changes(database) == 1
    }

    func learnedTerms(status: String? = nil, limit: Int = .max, offset: Int = 0) throws -> [LearnedTerm] {
        if let status, !["pending", "accepted", "ignored", "disabled"].contains(status) { return [] }
        let condition = status.map { "AND status='\($0)'" } ?? ""
        return try learningPayloads("SELECT rowid, payload FROM learned_terms WHERE quarantined=0 \(condition) ORDER BY term_key LIMIT \(limit == .max ? -1 : max(1, limit)) OFFSET \(max(0, offset))",
                             table: "learned_terms", as: LearnedTerm.self)
    }

    func learnedTerm(id: String) throws -> LearnedTerm? {
        let statement = try prepare("SELECT payload FROM learned_terms WHERE term_key=? AND quarantined=0")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, id, -1, Self.transient)
        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW, let data = sqlite3_column_text(statement, 0) else { throw currentError() }
        if let term = try? JSONDecoder().decode(LearnedTerm.self, from: Data(String(cString: data).utf8)) { return term }
        let quarantine = try prepare("UPDATE learned_terms SET quarantined=1 WHERE term_key=?")
        defer { sqlite3_finalize(quarantine) }
        sqlite3_bind_text(quarantine, 1, id, -1, Self.transient)
        try stepDone(quarantine)
        return nil
    }

    func excludedLearningTerms() throws -> [String] {
        let statement = try prepare("SELECT term_key FROM learned_terms WHERE quarantined=0 AND status!='pending' ORDER BY term_key")
        defer { sqlite3_finalize(statement) }
        var keys: [String] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                if let value = sqlite3_column_text(statement, 0) { keys.append(String(cString: value)) }
            case SQLITE_DONE: return keys
            default: throw currentError()
            }
        }
    }

    func saveLearnedTerm(_ term: LearnedTerm) throws {
        guard ["pending", "accepted", "ignored", "disabled"].contains(term.status) else { throw CorrectionLearningError.invalidResponse }
        var term = term
        if let existingID = try learnedTerm(id: term.id)?.stableID { term.stableID = existingID }
        if term.stableID == nil { term.stableID = UUID() }
        let statement = try prepare("INSERT OR REPLACE INTO learned_terms (term_key, payload, status, stable_id) VALUES (?, ?, ?, ?)")
        defer { sqlite3_finalize(statement) }
        let json = String(decoding: try JSONEncoder().encode(term), as: UTF8.self)
        sqlite3_bind_text(statement, 1, term.id, -1, Self.transient)
        sqlite3_bind_text(statement, 2, json, -1, Self.transient)
        sqlite3_bind_text(statement, 3, term.status, -1, Self.transient)
        sqlite3_bind_text(statement, 4, term.stableID?.uuidString, -1, Self.transient)
        try stepDone(statement)
    }

    func updateLearnedTerms(ids: [String], status: String, spelling: String? = nil, now: Date = .now) throws -> [String] {
        guard ["pending", "accepted", "ignored", "disabled"].contains(status) else { throw CorrectionLearningError.invalidResponse }
        try execute("BEGIN IMMEDIATE TRANSACTION")
        do {
            var words = try dictionary()
            for id in ids {
                guard var term = try learnedTerm(id: id) else { throw CorrectionLearningError.historyMissing }
                if term.stableID == nil { term.stableID = UUID() }
                let original = term
                var statusBeforeTransition = term.status
                if status == "accepted" {
                    let clean = (spelling ?? term.term).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty, clean.count <= 60, !clean.contains(where: \.isNewline) else {
                        throw CorrectionLearningError.invalidCorrection
                    }
                    if clean.lowercased() != term.id {
                        var old = term
                        old.status = "ignored"
                        try saveLearnedTerm(old)
                        if term.status == "accepted", term.dictionaryOwned != false {
                            words.removeAll { $0.lowercased() == id }
                        }
                        if let existing = try learnedTerm(id: clean.lowercased()) {
                            let evidenceIDs = Set(term.evidence.map(\.sampleID))
                            term.evidence = Array((term.evidence + existing.evidence.filter { !evidenceIDs.contains($0.sampleID) }).prefix(5))
                            term.dictionaryOwned = existing.status == "accepted" ? existing.dictionaryOwned : nil
                            term.status = existing.status
                            term.stableID = existing.stableID ?? UUID()
                            statusBeforeTransition = existing.status
                        } else {
                            term.status = "pending"
                            term.dictionaryOwned = nil
                        }
                    }
                    term.term = clean
                    let present = words.contains { $0.caseInsensitiveCompare(clean) == .orderedSame }
                    if term.status != "accepted" { term.dictionaryOwned = !present }
                    if !present { words.append(clean) }
                    else if term.dictionaryOwned != false {
                        words = words.map { $0.caseInsensitiveCompare(clean) == .orderedSame ? clean : $0 }
                    }
                } else if term.status == "accepted", term.dictionaryOwned != false {
                    words.removeAll { $0.lowercased() == id }
                }
                term.status = status
                try saveLearnedTerm(term)
                let metrics = try LearningMetricsStore(database: database)
                if original.term != term.term, let identity = original.stableID {
                    if let destination = term.stableID, destination != identity {
                        try metrics.mergeTrainingSources(from: identity, into: destination)
                    }
                    try metrics.add(LearnedTermEvent(stableTermID: identity, kind: .renamed, timestamp: now,
                        spelling: term.term, previousSpelling: original.term,
                        relatedStableTermID: identity == term.stableID ? nil : term.stableID))
                }
                if statusBeforeTransition != status, let identity = term.stableID {
                    let previouslyAccepted = try metrics.events(stableTermID: identity).contains { $0.kind == .accepted || $0.kind == .reenabled }
                    let kind: LearnedTermEvent.Kind = status == "accepted"
                        ? (statusBeforeTransition == "disabled" || previouslyAccepted ? .reenabled : .accepted)
                        : (status == "disabled" ? .disabled : .ignored)
                    try metrics.add(LearnedTermEvent(stableTermID: identity, kind: kind, timestamp: now, spelling: term.term))
                }
            }
            try writeDictionary(words)
            try execute("INSERT OR REPLACE INTO app_metadata(key, value) VALUES ('dictionary_migrated', '1')")
            try execute("COMMIT")
            return words
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Commit the batch cursor and candidates together; newer edits invalidate old results.
    func finishCorrectionBatch(_ samples: [CorrectionSample], terms: [LearnedTerm]) throws -> Bool {
        try Task.checkCancellation()
        try execute("BEGIN IMMEDIATE TRANSACTION")
        do {
            let check = try prepare("SELECT revision FROM correction_samples WHERE history_id=? AND processed=0 AND quarantined=0 AND ready=1")
            defer { sqlite3_finalize(check) }
            for sample in samples {
                sqlite3_reset(check)
                sqlite3_bind_int64(check, 1, sample.id)
                let status = sqlite3_step(check)
                guard status == SQLITE_ROW,
                      sqlite3_column_text(check, 0).map({ String(cString: $0) }) == sample.revision.uuidString else {
                    if status != SQLITE_DONE && status != SQLITE_ROW { throw currentError() }
                    try execute("ROLLBACK")
                    return false
                }
            }
            for var term in terms {
                if let prior = try learnedTerm(id: term.id) {
                    guard prior.status == "pending" else { continue }
                    let ids = Set(prior.evidence.map(\.sampleID))
                    term.evidence = Array((prior.evidence + term.evidence.filter { !ids.contains($0.sampleID) }).prefix(5))
                    term.stableID = prior.stableID ?? term.stableID
                }
                if term.stableID == nil { term.stableID = UUID() }
                try saveLearnedTerm(term)
                if let identity = term.stableID {
                    try LearningMetricsStore(database: database).addTrainingSources(termID: identity, historyIDs: samples.map(\.id))
                }
            }
            let statement = try prepare("UPDATE correction_samples SET processed=1, cohort=NULL WHERE history_id=?")
            defer { sqlite3_finalize(statement) }
            for sample in samples {
                sqlite3_reset(statement)
                sqlite3_bind_int64(statement, 1, sample.id)
                try stepDone(statement)
            }
            if let state = try learningRetryState(), state.samples == LearningRetryState.samples(for: samples) {
                try execute("DELETE FROM app_metadata WHERE key='learning_retry_state'")
            }
            try Task.checkCancellation()
            try execute("COMMIT")
            return true
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func recoverCorrectionSessions() throws {
        let unfinished: [CorrectionSample] = try learningPayloads(
            "SELECT rowid, payload FROM correction_samples WHERE quarantined=0 AND processed=0 AND ready=0",
            table: "correction_samples", as: CorrectionSample.self)
        for var sample in unfinished {
            sample.ready = true
            sample.captureOutcome = "interrupted"
            sample.revision = UUID()
            try saveCorrectionSample(sample)
        }
    }

    func clearCorrectionLearning() throws {
        try execute("BEGIN IMMEDIATE TRANSACTION")
        do {
            try LearningMetricsStore(database: database).clear()
            try execute("DELETE FROM correction_samples")
            try execute("DELETE FROM learned_terms")
            try execute("DELETE FROM app_metadata WHERE key='learning_retry_state'")
            try execute("COMMIT")
            learningEpoch = UUID()
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        try? execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    private func scrubLearningEvidence() throws {
        let statement = try prepare("SELECT history_id FROM correction_samples")
        defer { sqlite3_finalize(statement) }
        var surviving = Set<Int64>()
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw currentError() }
            surviving.insert(sqlite3_column_int64(statement, 0))
        }
        for var term in try learnedTerms() {
            term.evidence.removeAll { !surviving.contains($0.sampleID) }
            if term.evidence.isEmpty && term.status == "pending" { term.status = "ignored" }
            try saveLearnedTerm(term)
        }
        // Corrupt payloads cannot be filtered by source history. Purge both
        // previously quarantined terms and corruption found by learnedTerms().
        try execute("DELETE FROM learned_terms WHERE quarantined!=0")
        // A retry budget cannot retain references to deleted learning samples.
        // Unreadable metadata is also removed by an explicit history cleanup.
        if let state = try? learningRetryState(), state.samples.allSatisfy({ surviving.contains($0.id) }) {
            // Every referenced sample remains; preserve its retry budget.
        } else {
            try execute("DELETE FROM app_metadata WHERE key='learning_retry_state'")
        }
        try LearningMetricsStore(database: database).pruneOrphans()
    }

    func correctionSummary(excludedApplications: [String] = []) throws -> CorrectionLearningSummary {
        var result = CorrectionLearningSummary()
        let exclusions = CorrectionSample.normalizedExcludedApplications(excludedApplications).map { $0.precomposedStringWithCanonicalMapping }
        let bindings = exclusions.indices.map { "?\($0 + 1)" }.joined(separator: ",")
        let eligible = exclusions.isEmpty ? "1" : """
            source_name NOT IN (\(bindings)) AND COALESCE(source_bundle, '') NOT IN (\(bindings))
            AND (source_bundle IS NOT NULL OR reviewed_exclusions=?\(exclusions.count + 1))
            """
        let samples = try prepare("""
            SELECT COUNT(*), COALESCE(SUM(processed=0 AND quarantined=0),0),
            COALESCE(SUM(processed=0 AND quarantined=0 AND ready=1),0),
            COALESCE(SUM(processed=0 AND quarantined=0 AND has_correction=1),0),
            COALESCE(SUM(processed=2),0), COALESCE(SUM(processed=1),0), COALESCE(SUM(quarantined),0),
            COALESCE(SUM(processed=0 AND quarantined=0 AND ready=1 AND (\(eligible))),0)
            FROM correction_samples
            """)
        defer { sqlite3_finalize(samples) }
        for (index, exclusion) in exclusions.enumerated() {
            sqlite3_bind_text(samples, Int32(index + 1), exclusion, -1, Self.transient)
        }
        if !exclusions.isEmpty {
            sqlite3_bind_text(samples, Int32(exclusions.count + 1), try Self.exclusionPolicyKey(exclusions), -1, Self.transient)
        }
        guard sqlite3_step(samples) == SQLITE_ROW else { throw currentError() }
        result.observedCount = Int(sqlite3_column_int64(samples, 0))
        result.pendingCount = Int(sqlite3_column_int64(samples, 1))
        result.readyCount = Int(sqlite3_column_int64(samples, 2))
        result.correctedCount = Int(sqlite3_column_int64(samples, 3))
        result.blockedCount = Int(sqlite3_column_int64(samples, 4))
        result.analyzedCount = Int(sqlite3_column_int64(samples, 5))
        result.quarantinedCount = Int(sqlite3_column_int64(samples, 6))
        result.eligibleReadyCount = Int(sqlite3_column_int64(samples, 7))
        let terms = try prepare("SELECT status, quarantined, COUNT(*) FROM learned_terms GROUP BY status, quarantined")
        defer { sqlite3_finalize(terms) }
        while true {
            let status = sqlite3_step(terms)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw currentError() }
            let count = Int(sqlite3_column_int64(terms, 2))
            if sqlite3_column_int(terms, 1) != 0 { result.quarantinedCount += count; continue }
            switch sqlite3_column_text(terms, 0).map({ String(cString: $0) }) {
            case "accepted": result.acceptedCount += count
            case "ignored": result.ignoredCount += count
            case "disabled": result.disabledCount += count
            default: break
            }
        }
        return result
    }

    func learningContext(historyID: Int64) throws -> LearningSessionContext? {
        try LearningMetricsStore(database: database).contexts(historyID: historyID)[historyID]
    }

    func learningTermEvents(stableTermID: UUID) throws -> [LearnedTermEvent] {
        try LearningMetricsStore(database: database).events(stableTermID: stableTermID)
    }

    func learningMetrics(excludedApplications: [String] = []) async throws -> LearningMetricsReport {
        try Task.checkCancellation()
        let epoch = learningEpoch
        let metrics = try LearningMetricsStore(database: database)
        let contexts = try metrics.contexts()
        let terms = try learnedTerms()
        let samples = Dictionary(uniqueKeysWithValues: try correctionSamples(pendingOnly: false, limit: .max).map { ($0.id, $0) })
        let training = try learningTrainingSources(contexts: contexts, terms: terms)
        var sessions: [LearningMetricsSession] = []
        do {
            let rows = try prepare("SELECT id,completion FROM transcriptions ORDER BY id")
            defer { sqlite3_finalize(rows) }
            while true {
                try Task.checkCancellation()
                let status = sqlite3_step(rows)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else { throw currentError() }
                let id = sqlite3_column_int64(rows, 0)
                let completion = sqlite3_column_text(rows, 1).map { String(cString: $0) } ?? "partial"
                sessions.append(LearningMetricsSession(historyID: id, completion: completion, context: contexts[id], sample: samples[id]))
            }
        }
        let events = try metrics.events()
        let changes = sqlite3_total_changes64(database)
        let input = sessions
        let worker = Task.detached(priority: .utility) {
            try LearningMetricsAnalyzer.report(sessions: input, events: events,
                                               trainingSources: training, excludedApplications: excludedApplications)
        }
        let report = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        guard let database else { throw HistoryRepositoryError.closed }
        guard epoch == learningEpoch, changes == sqlite3_total_changes64(database) else { throw CancellationError() }
        return report
    }

    func loadLearningReview(recordID: Int64, excludedApplications: [String] = []) throws -> LearningReviewDraft {
        guard let sample = try correctionSample(id: recordID) else { throw CorrectionLearningError.historyMissing }
        let metrics = try LearningMetricsStore(database: database)
        let contexts = try metrics.contexts()
        let context = contexts[recordID]
        let allowed = context.map { LearningMetricsAnalyzer.sourceAllowed(sample: sample, context: $0, excludedApplications: excludedApplications) }
            ?? sample.isEligibleForLearning(excludedApplications: excludedApplications)
        guard allowed else { throw CorrectionLearningError.excludedSource }
        let terms = try learnedTerms()
        var eligible: [LearningReviewTerm] = []
        if let context, try record(id: recordID).completion == "complete",
           contexts.filter({ $0.value.originSessionID == context.originSessionID }).keys.max() == recordID {
            let training = try learningTrainingSources(contexts: contexts, terms: terms)
            eligible = LearningMetricsAnalyzer.exposures(context: context, events: try metrics.events(), trainingSources: training).map(\.term)
        }
        return LearningReviewDraft(recordID: recordID, sampleRevision: sample.revision, original: sample.original,
            final: sample.corrected ?? sample.original,
            eligibleTerms: eligible.sorted { $0.spelling < $1.spelling })
    }

    private func learningTrainingSources(contexts: [Int64: LearningSessionContext], terms: [LearnedTerm]) throws -> [UUID: Set<UUID>] {
        var training = try LearningMetricsStore(database: database).trainingSources()
        for term in terms {
            try Task.checkCancellation()
            guard let identity = term.stableID else { continue }
            for evidence in term.evidence {
                if let origin = contexts[evidence.sampleID]?.originSessionID { training[identity, default: []].insert(origin) }
            }
        }
        return training
    }

    func saveLearningReview(recordID: Int64, review: LearningTermReview, excludedApplications: [String] = [],
                            canSave: @Sendable () -> Bool = { true }) throws {
        try Task.checkCancellation()
        guard canSave() else { throw CancellationError() }
        let draft = try loadLearningReview(recordID: recordID, excludedApplications: excludedApplications)
        guard draft.sampleRevision == review.sampleRevision else { throw CorrectionLearningError.staleReview }
        guard var sample = try correctionSample(id: recordID) else { throw CorrectionLearningError.historyMissing }
        let spellings = draft.eligibleTerms.filter { $0.stableID == review.stableTermID }.map(\.spelling)
        guard LearningReviewValidator.isValid(review, sample: sample, spellings: spellings) else { throw CorrectionLearningError.invalidReview }
        var reviews = sample.termReviews ?? []
        reviews.removeAll { $0.sampleRevision != sample.revision || ($0.stableTermID == review.stableTermID && $0.originalRange == review.originalRange) }
        reviews.append(review)
        sample.termReviews = reviews
        let statement = try prepare("UPDATE correction_samples SET payload=? WHERE history_id=? AND revision=? AND quarantined=0")
        defer { sqlite3_finalize(statement) }
        let payload = String(bytes: try JSONEncoder().encode(sample), encoding: .utf8)!
        sqlite3_bind_text(statement, 1, payload, -1, Self.transient)
        sqlite3_bind_int64(statement, 2, recordID)
        sqlite3_bind_text(statement, 3, review.sampleRevision.uuidString, -1, Self.transient)
        try Task.checkCancellation()
        guard canSave() else { throw CancellationError() }
        try stepDone(statement)
        guard sqlite3_changes(database) == 1 else { throw CorrectionLearningError.staleReview }
    }

    private func learningPayloads<T: Decodable>(_ sql: String, table: String, as: T.Type) throws -> [T] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        var values: [T] = []
        var corruptIDs: [Int64] = []
        while true {
            try Task.checkCancellation()
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let text = sqlite3_column_text(statement, 1) else { throw currentError() }
                if let value = try? JSONDecoder().decode(T.self, from: Data(String(cString: text).utf8)) { values.append(value) }
                else { corruptIDs.append(sqlite3_column_int64(statement, 0)) }
            case SQLITE_DONE:
                if !corruptIDs.isEmpty {
                    try execute("UPDATE \(table) SET quarantined=1 WHERE rowid IN (\(corruptIDs.map(String.init).joined(separator: ",")))")
                }
                return values
            default: throw currentError()
            }
        }
    }
}

private final class SQLiteConnection: @unchecked Sendable {
    var pointer: OpaquePointer?

    init(pointer: OpaquePointer?) {
        self.pointer = pointer
    }

    deinit {
        if let pointer { sqlite3_close(pointer) }
    }
}

private enum SQLiteDateParser {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    static func date(from value: String) -> Date {
        formatter.date(from: value) ?? .distantPast
    }

    static func string(from value: Date) -> String {
        formatter.string(from: value)
    }
}
