import CryptoKit
import Foundation

enum ModelInstallationState: Equatable, Sendable {
    case idle
    case installing(model: String, detail: String)
    case installed(model: String)
    case failed(model: String, message: String)
}

enum ModelInstallationError: LocalizedError {
    case unknownModel
    case invalidDownload
    case checksumMismatch(expected: String, actual: String)
    case runtimeMissing
    case commandFailed(String)
    case unsupported
    case operationInProgress

    var errorDescription: String? {
        switch self {
        case .unknownModel: "The selected local model is not supported."
        case .invalidDownload: "The downloaded model failed validation."
        case .checksumMismatch(let expected, let actual):
            "Downloaded model checksum did not match (expected \(expected), got \(actual))."
        case .runtimeMissing: "The bundled Qwen runtime is missing. Reinstall Mouthpiece to restore it."
        case .commandFailed(let message): message
        case .unsupported: "Qwen ASR MLX requires an Apple Silicon Mac."
        case .operationInProgress: "Another local model operation is already in progress."
        }
    }
}

actor LocalModelInstallationService {
    private let fileManager: FileManager
    private let download: @Sendable (URL, @escaping @Sendable (Double?) -> Void) async throws -> (URL, URLResponse)
    private let availableCapacity: @Sendable (URL) -> Int64?
    private var operationInProgress = false

    init(fileManager: FileManager = .default, session: URLSession? = nil,
         availableCapacity: @escaping @Sendable (URL) -> Int64? = { LocalModelInstallationService.availableCapacity(at: $0) }) {
        self.fileManager = fileManager
        self.availableCapacity = availableCapacity
        let session = session ?? {
            let configuration = URLSessionConfiguration.default
            // URLSession.shared allows 7 days per resource; a stalled 3 GB
            // model download should fail and become retryable the same day.
            configuration.timeoutIntervalForResource = 2 * 60 * 60
            return URLSession(configuration: configuration)
        }()
        download = { url, progress in
            try await ResumableModelDownload.download(url, session: session, progress: progress)
        }
    }

    init(
        fileManager: FileManager = .default,
        availableCapacity: @escaping @Sendable (URL) -> Int64? = { LocalModelInstallationService.availableCapacity(at: $0) },
        download: @escaping @Sendable (URL) async throws -> (URL, URLResponse)
    ) {
        self.fileManager = fileManager
        self.availableCapacity = availableCapacity
        self.download = { url, progress in
            progress(nil)
            let result = try await download(url)
            progress(1)
            return result
        }
    }

    nonisolated static func availableCapacity(
        at url: URL,
        importantUsage: (URL) throws -> Int64? = {
            try $0.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        },
        fileSystemFree: (URL) throws -> Int64? = {
            let attributes = try FileManager.default.attributesOfFileSystem(forPath: $0.path)
            return (attributes[.systemFreeSize] as? NSNumber)?.int64Value
        }
    ) -> Int64? {
        let important = try? importantUsage(url)
        if let important, important > 0 { return important }
        // ImportantUsage can fail to resolve a volume. Consult statfs-backed
        // free space before treating an unavailable or zero result as full.
        if let free = try? fileSystemFree(url), free >= 0 { return free }
        return important == 0 ? 0 : nil
    }

    func runtimeAvailable(provider: LocalTranscriptionProvider) -> Bool {
        LocalModelCatalog.isSupported(provider: provider) && LocalModelRuntime.binaryCandidateURLs(for: provider)
            .contains { fileManager.isExecutableFile(atPath: $0.path) && (try? LocalModelRuntime.validateRuntimeExecutable($0)) != nil }
    }

    func isInstalled(provider: LocalTranscriptionProvider, model: String) -> Bool {
        guard let descriptor = LocalModelCatalog.descriptor(provider: provider, id: model) else { return false }
        switch provider {
        case .whisper:
            return whisperURLs(descriptor).contains {
                Self.whisperModelIsComplete(
                    $0,
                    expectedSizeBytes: descriptor.expectedSizeBytes,
                    fileManager: fileManager
                )
            }
        case .parakeet:
            return [AppPaths.parakeetModelsDirectory, AppPaths.legacyParakeetModelsDirectory].contains { root in
                let directory = root.appendingPathComponent(model)
                return Self.parakeetModelIsComplete(directory, fileManager: fileManager)
            }
        case .qwen:
            return [AppPaths.qwenASRModelsDirectory, AppPaths.legacyQwenASRModelsDirectory].contains { root in
                let cache = qwenCacheURL(descriptor, root: root)
                return Self.qwenCacheIsComplete(cache, expectedRevision: descriptor.remoteRevision, fileManager: fileManager)
            }
        }
    }

    nonisolated static func whisperModelIsComplete(
        _ url: URL,
        expectedSizeBytes: Int64,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber,
              size.int64Value >= expectedSizeBytes * 95 / 100 else { return false }
        // ggml magic 0x67676d6c (little-endian "lmgg" on disk): a truncated
        // download or an HTML error page saved by the CDN passes a size-only
        // check and then crashes whisper.cpp at model load.
        guard let handle = FileHandle(forReadingAtPath: url.path) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4), header.count == 4 else { return false }
        return header == Data([0x6C, 0x6D, 0x67, 0x67])
    }

    nonisolated static func parakeetModelIsComplete(
        _ directory: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        requiredParakeetFiles.allSatisfy { filename in
            let url = directory.appendingPathComponent(filename)
            guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? NSNumber else { return false }
            return size.int64Value > 0
        }
    }

    nonisolated static func qwenCacheIsComplete(
        _ cache: URL,
        expectedRevision: String? = nil,
        fileManager: FileManager = .default
    ) -> Bool {
        let reference = cache.appendingPathComponent("refs/main")
        guard let revision = try? String(contentsOf: reference, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              revision.count == 40, revision.allSatisfy({ $0.isHexDigit }) else { return false }
        if let expectedRevision, revision != expectedRevision { return false }
        let snapshot = cache.appendingPathComponent("snapshots/\(revision)", isDirectory: true)
        let root = cache.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        func validFile(_ name: String) -> Bool {
            let url = snapshot.appendingPathComponent(name).resolvingSymlinksInPath().standardizedFileURL
            guard url.path.hasPrefix(root),
                  let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
            return size > 0
        }
        guard ["config.json", "tokenizer_config.json", "vocab.json", "merges.txt"].allSatisfy(validFile) else { return false }
        let indexURL = snapshot.appendingPathComponent("model.safetensors.index.json")
        if fileManager.fileExists(atPath: indexURL.path) {
            guard let data = try? Data(contentsOf: indexURL),
                  let index = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let weights = index["weight_map"] as? [String: String], !weights.isEmpty else { return false }
            return Set(weights.values).allSatisfy(validFile)
        }
        return validFile("model.safetensors")
    }

    /// Verifies `temp` against the pinned SHA-256 (when provided) then
    /// atomically replaces `destination` with it via
    /// `FileManager.replaceItemAt`. The pre-existing file at `destination`
    /// stays intact until the rename succeeds, so a truncated download
    /// cannot delete a good local model. On mismatch or any thrown error
    /// the temp file is removed so `NSTemporaryDirectory()` does not
    /// accumulate half-downloads (audit P2-12).
    nonisolated static func atomicallyReplaceItem(
        at destination: URL,
        withItemAt temp: URL,
        expectedSHA256: String?,
        fileManager: FileManager = .default
    ) throws {
        var tempConsumed = false
        defer {
            if !tempConsumed {
                try? fileManager.removeItem(at: temp)
            }
        }

        if let expected = expectedSHA256 {
            let actual = try streamingSHA256(of: temp)
            guard actual.caseInsensitiveCompare(expected) == .orderedSame else {
                throw ModelInstallationError.checksumMismatch(expected: expected, actual: actual)
            }
        }

        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: temp)
        } else {
            try fileManager.moveItem(at: temp, to: destination)
        }
        tempConsumed = true
    }

    /// Streams SHA-256 over `url` in 1 MiB chunks so a multi-GB model is
    /// never materialised in memory. Returns the lowercase hex digest.
    nonisolated static func streamingSHA256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 1_048_576
        while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func install(
        provider: LocalTranscriptionProvider,
        model: String,
        onState: @escaping @Sendable (ModelInstallationState) -> Void,
        onProgress: @escaping @Sendable (Double?) -> Void = { _ in }
    ) async throws {
        try beginOperation()
        defer { operationInProgress = false; onProgress(nil) }
        guard let descriptor = LocalModelCatalog.descriptor(provider: provider, id: model) else {
            throw ModelInstallationError.unknownModel
        }
        try fileManager.createDirectory(at: AppPaths.cacheDirectory, withIntermediateDirectories: true)
        if let available = availableCapacity(AppPaths.cacheDirectory),
           available < descriptor.expectedSizeBytes * 2 {
            throw ModelInstallationError.commandFailed("Not enough disk space to download and validate this model.")
        }
        do {
            switch provider {
            case .whisper:
                onState(.installing(model: model, detail: "Downloading model"))
                try await installWhisper(descriptor, onProgress: onProgress)
            case .parakeet:
                onState(.installing(model: model, detail: "Downloading model"))
                try await installParakeet(descriptor, onState: onState, onProgress: onProgress)
            case .qwen:
                try await installQwen(descriptor, onState: onState)
            }
            onState(.installed(model: model))
        } catch {
            onState(.failed(model: model, message: error.localizedDescription))
            throw error
        }
    }

    func remove(provider: LocalTranscriptionProvider, model: String) throws {
        try beginOperation()
        defer { operationInProgress = false }
        guard let descriptor = LocalModelCatalog.descriptor(provider: provider, id: model) else {
            throw ModelInstallationError.unknownModel
        }
        let targets: [URL]
        switch provider {
        case .whisper: targets = whisperURLs(descriptor)
        case .parakeet:
            targets = [AppPaths.parakeetModelsDirectory, AppPaths.legacyParakeetModelsDirectory]
                .map { $0.appendingPathComponent(model) }
        case .qwen:
            targets = [AppPaths.qwenASRModelsDirectory, AppPaths.legacyQwenASRModelsDirectory]
                .map { qwenCacheURL(descriptor, root: $0) }
        }
        for target in targets where fileManager.fileExists(atPath: target.path) {
            try fileManager.removeItem(at: target)
        }
    }

    private func beginOperation() throws {
        guard !operationInProgress else { throw ModelInstallationError.operationInProgress }
        operationInProgress = true
    }

    private func installWhisper(_ descriptor: LocalModelDescriptor, onProgress: @escaping @Sendable (Double?) -> Void) async throws {
        guard let remote = descriptor.downloadURL else { throw ModelInstallationError.unknownModel }
        try fileManager.createDirectory(at: AppPaths.whisperModelsDirectory, withIntermediateDirectories: true)
        let (temporary, response) = try await download(remote, onProgress)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              Self.whisperModelIsComplete(
                  temporary,
                  expectedSizeBytes: descriptor.expectedSizeBytes,
                  fileManager: fileManager
              ) else {
            try? fileManager.removeItem(at: temporary)
            throw ModelInstallationError.invalidDownload
        }
        let destination = whisperURL(descriptor)
        // Verify the pinned upstream blob before atomically replacing a model.
        try Self.atomicallyReplaceItem(
            at: destination,
            withItemAt: temporary,
            expectedSHA256: descriptor.expectedSHA256,
            fileManager: fileManager
        )
    }

    private func installParakeet(
        _ descriptor: LocalModelDescriptor,
        onState: @escaping @Sendable (ModelInstallationState) -> Void,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws {
        guard let remote = descriptor.downloadURL else { throw ModelInstallationError.unknownModel }
        try fileManager.createDirectory(at: AppPaths.parakeetModelsDirectory, withIntermediateDirectories: true)
        let (archive, response) = try await download(remote, onProgress)
        defer { try? fileManager.removeItem(at: archive) }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ModelInstallationError.invalidDownload
        }
        let staging = AppPaths.parakeetModelsDirectory
            .appendingPathComponent("Mouthpiece-Parakeet-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: staging) }
        let localArchive = staging.appendingPathComponent("model.tar.bz2")
        try fileManager.moveItem(at: archive, to: localArchive)
        let actual = try Self.streamingSHA256(of: localArchive)
        guard actual == descriptor.expectedSHA256 else {
            throw ModelInstallationError.checksumMismatch(expected: descriptor.expectedSHA256 ?? "", actual: actual)
        }
        onProgress(nil)
        onState(.installing(model: descriptor.id, detail: "Extracting model"))
        let entries = try await ProcessCommand.output(executable: URL(fileURLWithPath: "/usr/bin/tar"), arguments: ["-tjf", localArchive.path], timeout: .seconds(60))
        guard entries.split(separator: "\n").allSatisfy({ name in
            !name.hasPrefix("/") && !name.split(separator: "/").contains("..")
        }) else { throw ModelInstallationError.invalidDownload }
        let details = try await ProcessCommand.output(executable: URL(fileURLWithPath: "/usr/bin/tar"), arguments: ["-tvjf", localArchive.path], timeout: .seconds(60))
        guard details.split(separator: "\n").allSatisfy({ $0.first == "-" || $0.first == "d" }) else {
            throw ModelInstallationError.invalidDownload
        }
        try await ProcessCommand.run(
            executable: URL(fileURLWithPath: "/usr/bin/tar"),
            arguments: ["-xjf", localArchive.path, "-C", staging.path]
        )
        let extracted = try findDirectory(containing: Self.requiredParakeetFiles, under: staging)
        let destination = AppPaths.parakeetModelsDirectory.appendingPathComponent(descriptor.id)
        guard Self.parakeetModelIsComplete(extracted, fileManager: fileManager) else {
            throw ModelInstallationError.invalidDownload
        }
        guard let runtime = LocalModelRuntime.binaryCandidateURLs(for: .parakeet).first(where: { fileManager.isExecutableFile(atPath: $0.path) }) else {
            throw LocalModelRuntimeError.binaryMissing("Parakeet")
        }
        try LocalModelRuntime.validateRuntimeExecutable(runtime)
        try await ProcessCommand.run(executable: runtime,
            arguments: Self.requiredParakeetFiles.map { extracted.appendingPathComponent($0).path } + ["2", "--validate"],
            timeout: .seconds(120))
        try Self.atomicallyReplaceItem(at: destination, withItemAt: extracted, expectedSHA256: nil, fileManager: fileManager)
    }

    private func installQwen(
        _ descriptor: LocalModelDescriptor,
        onState: @escaping @Sendable (ModelInstallationState) -> Void
    ) async throws {
#if arch(arm64)
        guard let runtime = LocalModelRuntime.binaryCandidateURLs(for: .qwen).first(where: {
            fileManager.isExecutableFile(atPath: $0.path)
        }) else { throw ModelInstallationError.runtimeMissing }
        try LocalModelRuntime.validateRuntimeExecutable(runtime)
        try fileManager.createDirectory(at: AppPaths.qwenASRModelsDirectory, withIntermediateDirectories: true)
        guard let remoteModelID = descriptor.remoteModelID, let revision = descriptor.remoteRevision else {
            throw ModelInstallationError.unknownModel
        }
        onState(.installing(model: descriptor.id, detail: "Downloading model"))
        try await ProcessCommand.run(
            executable: runtime,
            arguments: ["download", remoteModelID, revision, AppPaths.qwenASRModelsDirectory.appendingPathComponent("hub").path],
            environment: qwenEnvironment(),
            timeout: .seconds(1_800)
        )
        guard isInstalled(provider: .qwen, model: descriptor.id) else {
            throw ModelInstallationError.invalidDownload
        }
#else
        throw ModelInstallationError.unsupported
#endif
    }

    private func qwenEnvironment() -> [String: String] {
        var environment = LocalModelRuntime.subprocessEnvironment(allowNetworkConfiguration: true)
        environment["HF_HOME"] = AppPaths.qwenASRModelsDirectory.path
        environment["HF_HUB_CACHE"] = AppPaths.qwenASRModelsDirectory.appendingPathComponent("hub").path
        environment["HUGGINGFACE_HUB_CACHE"] = environment["HF_HUB_CACHE"]
        environment["TOKENIZERS_PARALLELISM"] = "false"
        environment["HF_HUB_DISABLE_IMPLICIT_TOKEN"] = "1"
        return environment
    }

    private func whisperURL(_ descriptor: LocalModelDescriptor) -> URL {
        whisperURLs(descriptor)[0]
    }

    private func whisperURLs(_ descriptor: LocalModelDescriptor) -> [URL] {
        return [AppPaths.whisperModelsDirectory, AppPaths.legacyWhisperModelsDirectory]
            .map { $0.appendingPathComponent(descriptor.localFileName) }
    }

    private func qwenCacheURL(
        _ descriptor: LocalModelDescriptor,
        root: URL = AppPaths.qwenASRModelsDirectory
    ) -> URL {
        root
            .appendingPathComponent("hub", isDirectory: true)
            .appendingPathComponent("models--\((descriptor.remoteModelID ?? "").replacingOccurrences(of: "/", with: "--"))", isDirectory: true)
    }

    private nonisolated static let requiredParakeetFiles: [String] =
        ["tokens.txt", "encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx"]

    private func findDirectory(containing files: [String], under root: URL) throws -> URL {
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { throw ModelInstallationError.invalidDownload }
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            if files.allSatisfy({ fileManager.fileExists(atPath: url.appendingPathComponent($0).path) }) {
                return url
            }
        }
        throw ModelInstallationError.invalidDownload
    }
}

enum ProcessCommand {
    static func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        timeout: Duration = .seconds(300)
    ) async throws {
        _ = try await execute(
            executable: executable,
            arguments: arguments,
            environment: environment,
            timeout: timeout
        )
    }

    static func output(
        executable: URL,
        arguments: [String],
        timeout: Duration
    ) async throws -> String {
        try await execute(
            executable: executable,
            arguments: arguments,
            environment: nil,
            timeout: timeout
        )
    }

    /// Delegates to `SupervisedProcess.run` for correct SIGTERM->SIGKILL
    /// escalation and non-deadlocking pipe drainage; the previous
    /// `waitUntilExit()` implementation could wedge indefinitely when the
    /// child ignored SIGTERM (audit P1-11).
    private static func execute(
        executable: URL,
        arguments: [String],
        environment: [String: String]?,
        timeout: Duration
    ) async throws -> String {
        let outcome: SupervisedProcess.Outcome
        do {
            outcome = try await SupervisedProcess.run(
                executable: executable,
                arguments: arguments,
                environment: environment ?? LocalModelRuntime.subprocessEnvironment(),
                timeout: timeout
            )
        } catch let error as SupervisedProcess.LaunchError {
            throw error.underlying
        }
        // stdout and stderr are captured separately; concatenate for the
        // error message so callers see the full context, matching the
        // previous behaviour of a merged log file.
        var combined = outcome.stdout
        combined.append(outcome.stderr)
        let output = String(decoding: combined, as: UTF8.self)
        switch outcome.termination {
        case .exited(0):
            return output
        case .exited:
            let message = String(LogRedactor.redact(output.trimmingCharacters(in: .whitespacesAndNewlines)).prefix(600))
            throw ModelInstallationError.commandFailed(message.isEmpty ? "Command failed." : message)
        case .terminatedByTimeout:
            throw ModelInstallationError.commandFailed("Command timed out.")
        case .terminatedByCancellation:
            throw CancellationError()
        }
    }
}
