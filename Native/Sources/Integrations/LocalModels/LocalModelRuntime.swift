import Accelerate
import Darwin
import Foundation
import Security

enum LocalModelRuntimeError: LocalizedError, Equatable {
    case binaryMissing(String)
    case binaryVerificationFailed(URL)
    case modelMissing(String)
    case unsupported(String)
    case noAvailablePort(ClosedRange<Int>)
    case launchFailed(String)
    case startupTimedOut(String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .binaryMissing(let name): "Required local runtime is missing: \(name)."
        case .binaryVerificationFailed(let url):
            "Refusing to launch local model binary from outside the app bundle: \(url.path)."
        case .modelMissing(let name): "Local model is not downloaded: \(name)."
        case .unsupported(let reason): reason
        case .noAvailablePort(let range): "No local server port is available in \(range)."
        case .launchFailed(let message): "Local model server failed to launch: \(message)"
        case .startupTimedOut(let name): "\(name) did not become ready in time."
        case .invalidResponse(let message): "Local model returned an invalid response: \(message)"
        }
    }
}

struct LocalModelStatus: Equatable, Sendable {
    var runtimeAvailable: Bool
    var modelAvailable: Bool
    var running: Bool
}

actor LocalModelRuntime {
    private struct RunningServer {
        let process: Process
        let port: Int
        let model: String
        let apiKey: String?
        var channel: LocalProcessChannel?
        var diagnosticLog: LocalProcessLog?
        /// Path to the runtime-state record for this server, so a graceful
        /// stop can remove it. Nil when writing the record failed (best
        /// effort — the reaper still handles crash-time orphans).
        var stateURL: URL?
    }

    private let session: URLSession
    private let fileManager: FileManager
    private var whisper: RunningServer?
    private var parakeet: RunningServer?
    private var qwen: RunningServer?
    private var operationID: UUID?
    private var idleTask: Task<Void, Never>?
    /// Audit P1-10: reap orphan model-server subprocesses left behind by a
    /// previous crash/Force-Quit on the first ensure*() call of this
    /// instance. Guarded so a whisper spawn followed by a parakeet spawn
    /// does not rescan the runtime-state directory twice.
    private var didReapOrphans = false

    init(session: URLSession = ProviderHTTP.session, fileManager: FileManager = .default) {
        self.session = session
        self.fileManager = fileManager
    }

    func status(provider: LocalTranscriptionProvider, model: String) -> LocalModelStatus {
        let binary = binaryURL(for: provider) != nil
        let modelURL = modelURL(for: provider, model: model)
        let downloaded = modelIsValid(provider: provider, model: model, url: modelURL)
        let running: Bool
        switch provider {
        case .whisper: running = whisper?.process.isRunning == true && whisper?.model == model
        case .parakeet: running = parakeet?.process.isRunning == true && parakeet?.model == model
        case .qwen: running = qwen?.process.isRunning == true && qwen?.model == model
        }
        return LocalModelStatus(runtimeAvailable: binary, modelAvailable: downloaded, running: running)
    }

    func transcribe(pcm16: Data, settings: AppSettings, prompt: String?) async throws -> String {
        try await transcribe(pcm16: pcm16, settings: settings, prompt: prompt, requestTrace: nil)
    }

    func transcribe(
        pcm16: Data,
        settings: AppSettings,
        prompt: String?,
        requestTrace: LearningRequestTrace?
    ) async throws -> String {
        guard operationID == nil else { throw LocalModelRuntimeError.launchFailed("A local transcription is already running.") }
        let id = UUID()
        operationID = id
        idleTask?.cancel()
        // Only the selected runtime keeps its model resident in memory.
        for server in [whisper, parakeet, qwen].compactMap(\.self) where server.model != selectedModel(settings) {
            await stop(server)
        }
        defer {
            if operationID == id {
                operationID = nil
                idleTask = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(300)) } catch { return }
                    await self?.stopAll()
                }
            }
        }
        let result: String
        do {
        try Task.checkCancellation()
        guard operationID == id else { throw CancellationError() }
        switch settings.localTranscriptionProvider {
        case .whisper:
            result = try await transcribeWhisper(
                wav: WAVEncoder.pcm16Mono(pcm16),
                model: settings.whisperModel,
                language: settings.preferredLanguage,
                prompt: prompt,
                onSubmit: Self.traceSubmission(requestTrace, settings: settings, prompt: prompt, model: settings.whisperModel)
            )
        case .parakeet:
            result = try await transcribeParakeet(
                pcm16: pcm16,
                model: settings.parakeetModel.isEmpty ? "parakeet-tdt-0.6b-v3" : settings.parakeetModel,
                onSubmit: Self.traceSubmission(requestTrace, settings: settings, prompt: nil,
                    model: settings.parakeetModel.isEmpty ? "parakeet-tdt-0.6b-v3" : settings.parakeetModel)
            )
        case .qwen:
            result = try await transcribeQwen(
                wav: WAVEncoder.pcm16Mono(pcm16),
                model: settings.qwenASRModel,
                language: settings.preferredLanguage,
                prompt: prompt,
                onSubmit: Self.traceSubmission(requestTrace, settings: settings, prompt: prompt, model: qwenModelID(settings.qwenASRModel))
            )
        }
        try Task.checkCancellation()
        guard operationID == id else { throw CancellationError() }
        return result
        } catch {
            if operationID == id { await stopAll() }
            throw error
        }
    }

    private static func traceSubmission(_ trace: LearningRequestTrace?, settings: AppSettings,
                                        prompt: String?, model: String) -> @Sendable () -> Void {
        let supportsPrompt = settings.localTranscriptionProvider != .parakeet
        let terms = supportsPrompt && prompt == settings.terminologyProfile.preferredTerms.joined(separator: ", ")
            ? settings.terminologyProfile.preferredTerms : []
        let language = !supportsPrompt || (settings.localTranscriptionProvider == .qwen && settings.preferredLanguage == "auto")
            ? nil : settings.preferredLanguage
        return {
            trace?.submitted(provider: settings.localTranscriptionProvider.rawValue, model: model,
                language: language, terms: terms, requestedTerms: settings.terminologyProfile.preferredTerms,
                mechanism: supportsPrompt && prompt?.isEmpty == false ? "prompt" : "none",
                notCarriedReason: supportsPrompt ? nil : "unsupported")
        }
    }

    private func selectedModel(_ settings: AppSettings) -> String {
        switch settings.localTranscriptionProvider {
        case .whisper: settings.whisperModel
        case .parakeet: settings.parakeetModel.isEmpty ? "parakeet-tdt-0.6b-v3" : settings.parakeetModel
        case .qwen: settings.qwenASRModel
        }
    }

    func stopAll() async {
        operationID = nil
        idleTask?.cancel()
        let servers = [whisper, parakeet, qwen].compactMap(\.self)
        whisper = nil
        parakeet = nil
        qwen = nil
        for server in servers { await stop(server) }
    }

    private func transcribeWhisper(
        wav: Data,
        model: String,
        language: String,
        prompt: String?,
        onSubmit: @escaping @Sendable () -> Void
    ) async throws -> String {
        let server = try await ensureWhisper(model: model, language: language)
        let endpoint = URL(string: "http://127.0.0.1:\(server.port)/inference")!
        return try await multipartTranscribe(
            endpoint: endpoint,
            wav: wav,
            fields: [
                "language": language,
                "prompt": prompt,
                "response_format": "json",
            ],
            bearerToken: server.apiKey,
            onSubmit: onSubmit
        )
    }

    private func transcribeQwen(
        wav: Data,
        model: String,
        language: String,
        prompt: String?,
        onSubmit: @escaping @Sendable () -> Void
    ) async throws -> String {
        let server = try await ensureQwen(model: model)
        let endpoint = URL(string: "http://127.0.0.1:\(server.port)/v1/audio/transcriptions")!
        return try await multipartTranscribe(
            endpoint: endpoint,
            wav: wav,
            fields: [
                "model": qwenModelID(model),
                "language": language == "auto" ? nil : language,
                "prompt": prompt,
                "response_format": "json",
            ],
            bearerToken: server.apiKey,
            onSubmit: onSubmit
        )
    }

    private func transcribeParakeet(pcm16: Data, model: String,
                                   onSubmit: @Sendable () -> Void) async throws -> String {
        let server = try await ensureParakeet(model: model)
        guard let channel = server.channel else { throw LocalModelRuntimeError.invalidResponse("Missing private model channel") }
        let segments = pcm16.chunked(maximumBytes: 15 * 16_000 * 2)
        var results: [String] = []
        for segment in segments where Self.rms(ofPCM16: segment) >= 0.001 {
            var message = Data()
            message.appendLittleEndian(UInt32(segment.count))
            message.append(segment)
            try Task.checkCancellation()
            onSubmit()
            try await channel.write(message)
            let response = try await channel.nextLine(timeout: 60)
            guard let payload = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
                  let text = payload["text"] as? String else {
                throw LocalModelRuntimeError.invalidResponse("Malformed local transcript")
            }
            results.append(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return results.filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func ensureWhisper(model: String, language: String) async throws -> RunningServer {
        let expectedOperation = operationID
        await runReaperIfNeeded()
        guard expectedOperation != nil, expectedOperation == operationID else { throw CancellationError() }
        if let whisper, whisper.process.isRunning, whisper.model == model { return whisper }
        if let whisper { await stop(whisper) }
        try Task.checkCancellation()
        guard expectedOperation == operationID else { throw CancellationError() }
        guard let binary = binaryURL(for: .whisper) else {
            throw LocalModelRuntimeError.binaryMissing(Self.binaryName(for: .whisper))
        }
        let modelURL = modelURL(for: .whisper, model: model)
        guard modelIsValid(provider: .whisper, model: model, url: modelURL) else {
            throw LocalModelRuntimeError.modelMissing(model)
        }
        let port = try availablePort(in: 8178...8199)
        let apiKey = UUID().uuidString
        var environment = Self.subprocessEnvironment()
        environment["MOUTHPIECE_LOCAL_API_KEY"] = apiKey
        let server = try launch(
            executable: binary,
            arguments: [
                "--model", modelURL.path,
                "--host", "127.0.0.1",
                "--port", String(port),
                "--language", language.isEmpty ? "auto" : language,
            ],
            port: port,
            model: model,
            kind: "whisper",
            apiKey: apiKey,
            environment: environment
        )
        whisper = server
        do {
            try await waitForHTTP(server: server, paths: ["/health"], timeout: .seconds(60), bearerToken: apiKey)
        } catch {
            await stop(server)
            throw error
        }
        guard expectedOperation == operationID else { await stop(server); throw CancellationError() }
        return server
    }

    private func ensureParakeet(model: String) async throws -> RunningServer {
        let expectedOperation = operationID
        await runReaperIfNeeded()
        guard expectedOperation != nil, expectedOperation == operationID else { throw CancellationError() }
        if let parakeet, parakeet.process.isRunning, parakeet.model == model { return parakeet }
        if let parakeet { await stop(parakeet) }
        try Task.checkCancellation()
        guard expectedOperation == operationID else { throw CancellationError() }
        guard let binary = binaryURL(for: .parakeet) else {
            throw LocalModelRuntimeError.binaryMissing(Self.binaryName(for: .parakeet))
        }
        let modelURL = modelURL(for: .parakeet, model: model)
        guard modelIsValid(provider: .parakeet, model: model, url: modelURL) else {
            throw LocalModelRuntimeError.modelMissing(model)
        }
        let channel = LocalProcessChannel()
        let server = try launch(
            executable: binary,
            arguments: [
                modelURL.appendingPathComponent("tokens.txt").path,
                modelURL.appendingPathComponent("encoder.int8.onnx").path,
                modelURL.appendingPathComponent("decoder.int8.onnx").path,
                modelURL.appendingPathComponent("joiner.int8.onnx").path,
                String(max(1, min(4, ProcessInfo.processInfo.activeProcessorCount * 3 / 4))),
            ],
            port: 0,
            model: model,
            kind: "parakeet",
            channel: channel
        )
        parakeet = server
        do {
            let ready = try await channel.nextLine(timeout: 60)
            guard let payload = try? JSONSerialization.jsonObject(with: ready) as? [String: Any],
                  payload["ready"] as? Bool == true else {
                throw LocalModelRuntimeError.invalidResponse("Model did not confirm readiness")
            }
        } catch {
            await stop(server)
            throw error
        }
        guard expectedOperation == operationID else { await stop(server); throw CancellationError() }
        return server
    }

    private func ensureQwen(model: String) async throws -> RunningServer {
#if arch(arm64)
        let expectedOperation = operationID
        await runReaperIfNeeded()
        guard expectedOperation != nil, expectedOperation == operationID else { throw CancellationError() }
        if let qwen, qwen.process.isRunning, qwen.model == model { return qwen }
        if let qwen { await stop(qwen) }
        try Task.checkCancellation()
        guard expectedOperation == operationID else { throw CancellationError() }
        guard let binary = binaryURL(for: .qwen) else {
            throw LocalModelRuntimeError.binaryMissing(Self.binaryName(for: .qwen))
        }
        let modelURL = modelURL(for: .qwen, model: model)
        guard modelIsValid(provider: .qwen, model: model, url: modelURL) else {
            throw LocalModelRuntimeError.modelMissing(model)
        }
        let port = try availablePort(in: 6030...6059)
        let apiKey = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let qwenModelsDirectory = modelURL.deletingLastPathComponent().deletingLastPathComponent()
        var environment = Self.subprocessEnvironment()
        environment["HF_HOME"] = qwenModelsDirectory.path
        environment["HF_HUB_CACHE"] = qwenModelsDirectory.appendingPathComponent("hub").path
        environment["HUGGINGFACE_HUB_CACHE"] = environment["HF_HUB_CACHE"]
        environment["TRANSFORMERS_CACHE"] = qwenModelsDirectory.appendingPathComponent("transformers").path
        environment["TOKENIZERS_PARALLELISM"] = "false"
        environment["MLX_ASR_API_KEY"] = apiKey
        environment["HF_HUB_OFFLINE"] = "1"
        guard let revision = LocalModelCatalog.descriptor(provider: .qwen, id: model)?.remoteRevision else {
            throw LocalModelRuntimeError.modelMissing(model)
        }
        let snapshot = modelURL.appendingPathComponent("snapshots/\(revision)")
        let server = try launch(
            executable: binary,
            arguments: [
                "serve", "--host", "127.0.0.1", "--port", String(port),
                "--model", snapshot.path,
            ],
            port: port,
            model: model,
            kind: "qwen",
            apiKey: apiKey,
            environment: environment
        )
        qwen = server
        do {
            try await waitForHTTP(
                server: server,
                paths: ["/v1/models"],
                timeout: .seconds(120),
                bearerToken: apiKey,
                expectedModel: snapshot.path
            )
        } catch {
            await stop(server)
            throw error
        }
        guard expectedOperation == operationID else { await stop(server); throw CancellationError() }
        return server
#else
        throw LocalModelRuntimeError.unsupported("Qwen ASR MLX requires an Apple Silicon Mac.")
#endif
    }

    private func launch(
        executable: URL,
        arguments: [String],
        port: Int,
        model: String,
        kind: String,
        apiKey: String? = nil,
        environment: [String: String]? = nil,
        channel: LocalProcessChannel? = nil
    ) throws -> RunningServer {
        // Pre-launch defence-in-depth (audit P1-9, option 3): refuse any
        // resolved binary that lives outside Bundle.main.resourceURL. The
        // release-mode candidate list already excludes such paths so this
        // is redundant in production, but the redundancy is cheap and
        // catches any future regression that reintroduces a writable
        // candidate. In DEBUG the check is off by default so engineers
        // can iterate against locally-built model servers; a unit test
        // flips `testForceBundleOnly` to exercise the release policy.
        try Self.validateRuntimeExecutable(executable)
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.environment = environment ?? Self.subprocessEnvironment()
        // Keep only a bounded, in-memory diagnostic tail. Model subprocesses
        // must not silently persist dictated text while diagnostic logs are off.
        let diagnosticLog = LocalProcessLog()
        process.standardError = diagnosticLog.pipe
        process.standardOutput = channel?.output ?? diagnosticLog.pipe
        if let channel { process.standardInput = channel.input }
        do {
            try process.run()
        } catch {
            throw LocalModelRuntimeError.launchFailed(error.localizedDescription)
        }
        // Audit P1-10: drop an OS-visible record of this child so the next
        // Mouthpiece launch (after a crash / Force Quit) can identify it
        // as an orphan and reap it before scanning ports.
        let stateURL = Self.writeRuntimeStateRecord(
            childPID: process.processIdentifier,
            port: port,
            executable: executable,
            model: model,
            kind: kind
        )
        return RunningServer(
            process: process,
            port: port,
            model: model,
            apiKey: apiKey,
            channel: channel,
            diagnosticLog: diagnosticLog,
            stateURL: stateURL
        )
    }

    private nonisolated static func startupDiagnostics(_ server: RunningServer) -> String {
        let tail = LogRedactor.redact(server.diagnosticLog?.tail ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return tail.isEmpty ? "" : " — \(tail)"
    }

    private func waitForHTTP(
        server: RunningServer,
        paths: [String],
        timeout: Duration,
        bearerToken: String? = nil,
        expectedModel: String? = nil
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            try Task.checkCancellation()
            guard server.process.isRunning else {
                throw LocalModelRuntimeError.launchFailed(
                    "process exited during startup" + Self.startupDiagnostics(server)
                )
            }
            for path in paths {
                var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)\(path)")!)
                request.timeoutInterval = 2
                if let bearerToken { request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization") }
                if let (data, response) = try? await ProviderHTTP.data(for: request, session: session),
                   let http = response as? HTTPURLResponse,
                   (200..<300).contains(http.statusCode),
                   let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let expectedModel {
                        let models = payload["data"] as? [[String: Any]] ?? []
                        if models.contains(where: { $0["id"] as? String == expectedModel }) { return }
                    } else if payload["status"] as? String == "ok" { return }
                }
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        await stop(server)
        throw LocalModelRuntimeError.startupTimedOut(server.model + Self.startupDiagnostics(server))
    }

    private func multipartTranscribe(
        endpoint: URL,
        wav: Data,
        fields: [String: String?],
        bearerToken: String? = nil,
        onSubmit: @Sendable () -> Void = {}
    ) async throws -> String {
        let boundary = "Mouthpiece-\(UUID().uuidString)"
        var body = Data()
        body.append("--\(boundary)\r\n")
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"recording.wav\"\r\n")
        body.append("Content-Type: audio/wav\r\n\r\n")
        body.append(wav)
        body.append("\r\n")
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            guard let value, !value.isEmpty else { continue }
            body.append("--\(boundary)\r\n")
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            body.append("\(value)\r\n")
        }
        body.append("--\(boundary)--\r\n")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if let bearerToken { request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization") }
        request.httpBody = body
        let (data, response) = try await ProviderHTTP.data(for: request, session: session, onSubmit: onSubmit)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw LocalModelRuntimeError.invalidResponse(ProviderErrorSanitizer.message(from: data, statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0))
        }
        return Self.transcript(from: data)
    }

    private func modelURL(for provider: LocalTranscriptionProvider, model: String) -> URL {
        let candidates = modelURLs(for: provider, model: model)
        return candidates.first { modelIsValid(provider: provider, model: model, url: $0) } ?? candidates[0]
    }

    private func modelURLs(for provider: LocalTranscriptionProvider, model: String) -> [URL] {
        switch provider {
        case .whisper:
            let filename = LocalModelCatalog.descriptor(provider: .whisper, id: model)?.localFileName ?? "unsupported-model"
            return [AppPaths.whisperModelsDirectory, AppPaths.legacyWhisperModelsDirectory]
                .map { $0.appendingPathComponent(filename) }
        case .parakeet:
            return [AppPaths.parakeetModelsDirectory, AppPaths.legacyParakeetModelsDirectory]
                .map { $0.appendingPathComponent(model) }
        case .qwen:
            return [AppPaths.qwenASRModelsDirectory, AppPaths.legacyQwenASRModelsDirectory]
                .map {
                    $0.appendingPathComponent("hub", isDirectory: true)
                        .appendingPathComponent("models--\(qwenModelID(model).replacingOccurrences(of: "/", with: "--"))", isDirectory: true)
                }
        }
    }

    private func modelIsValid(provider: LocalTranscriptionProvider, model: String, url: URL) -> Bool {
        switch provider {
        case .whisper:
            guard let descriptor = LocalModelCatalog.descriptor(provider: .whisper, id: model) else {
                return false
            }
            return LocalModelInstallationService.whisperModelIsComplete(
                url,
                expectedSizeBytes: descriptor.expectedSizeBytes,
                fileManager: fileManager
            )
        case .parakeet:
            return LocalModelInstallationService.parakeetModelIsComplete(url, fileManager: fileManager)
        case .qwen:
            return LocalModelInstallationService.qwenCacheIsComplete(url,
                expectedRevision: LocalModelCatalog.descriptor(provider: .qwen, id: model)?.remoteRevision,
                fileManager: fileManager)
        }
    }

    private func binaryURL(for provider: LocalTranscriptionProvider) -> URL? {
        Self.binaryCandidateURLs(for: provider).first {
            fileManager.isExecutableFile(atPath: $0.path) && (try? Self.validateRuntimeExecutable($0)) != nil
        }
    }

    nonisolated static func validateRuntimeExecutable(_ executable: URL) throws {
        #if DEBUG
        let enforceContainment = testForceBundleOnly
        #else
        let enforceContainment = true
        #endif
        if enforceContainment, (!isBinaryInsideMainBundle(executable) || !hasReleaseSignature(executable)) {
            throw LocalModelRuntimeError.binaryVerificationFailed(executable)
        }
    }

    nonisolated static func subprocessEnvironment(allowNetworkConfiguration: Bool = false) -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        var allowed = ["HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE"]
        if allowNetworkConfiguration {
            allowed += ["HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY",
                        "https_proxy", "http_proxy", "all_proxy", "no_proxy",
                        "SSL_CERT_FILE", "SSL_CERT_DIR", "REQUESTS_CA_BUNDLE", "CURL_CA_BUNDLE"]
        }
        var environment = Dictionary(uniqueKeysWithValues: allowed.compactMap { key in inherited[key].map { (key, $0) } })
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        return environment
    }

    // MARK: - Binary resolution (audit P1-9 defence-in-depth)

    /// Enumerates the search order for a model-server binary. Bundle
    /// candidates ALWAYS come first; user-writable development paths only
    /// exist in `#if DEBUG` builds so a release-build attacker who can write
    /// to Application Support / the working directory / the legacy qwen
    /// runtime cache cannot preempt the shipped binary and inherit the
    /// Microphone + Accessibility TCC grants (plus
    /// `disable-library-validation`). Nonisolated so unit tests can inspect
    /// the resolution order without spinning up the actor.
    nonisolated static func binaryCandidateURLs(
        for provider: LocalTranscriptionProvider,
        bundle: Bundle = .main
    ) -> [URL] {
        let name = binaryName(for: provider)
        var bundleCandidates: [URL] = []
        if let resourceURL = bundle.resourceURL {
            bundleCandidates.append(resourceURL.appendingPathComponent("bin/\(name)"))
            bundleCandidates.append(
                resourceURL
                    .appendingPathComponent("Binaries/\(runtimeDirectory(for: provider))/\(name)")
            )
            bundleCandidates.append(resourceURL.appendingPathComponent(name))
        }
        var developmentCandidates: [URL] = []
#if DEBUG
        if !testForceBundleOnly {
            // Development-only: engineers can point at a locally-built
            // model server without repacking Mouthpiece.app. These paths
            // are user-writable so RELEASE builds MUST NOT reach them —
            // the entire block is compiled out. In DEBUG a test seam
            // (`testForceBundleOnly`) can force the release policy so the
            // regression test asserts the same shape production ships.
            if provider == .qwen {
                developmentCandidates.append(
                    AppPaths.qwenASRRuntimeDirectory.appendingPathComponent("bin/\(name)")
                )
                developmentCandidates.append(
                    AppPaths.legacyQwenASRRuntimeDirectory.appendingPathComponent("bin/\(name)")
                )
            }
            developmentCandidates.append(
                AppPaths.applicationSupportDirectory.appendingPathComponent("bin/\(name)")
            )
            developmentCandidates.append(
                URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                    .appendingPathComponent("resources/bin/\(name)")
            )
        }
#endif
        if provider == .whisper {
            // Legacy whisper.cpp builds shipped a bare `whisper-server`
            // binary; check the alias next to every real candidate.
            bundleCandidates.append(contentsOf: bundleCandidates.map {
                $0.deletingLastPathComponent().appendingPathComponent("whisper-server")
            })
            developmentCandidates.append(contentsOf: developmentCandidates.map {
                $0.deletingLastPathComponent().appendingPathComponent("whisper-server")
            })
        }
        return bundleCandidates + developmentCandidates
    }

    /// True when `url` resolves to a path inside `bundle.resourceURL`. Used
    /// as the release-mode candidate filter AND the pre-launch containment
    /// check. Chosen over a full `SecStaticCode` + requirement chain
    /// (option 2 of the audit) because the app is self-signed and
    /// unnotarised — there is no stable Team ID to pin, and the model
    /// servers are separately-built binaries whose cdhash differs from the
    /// host's. Structural path containment is the decisive gain here.
    nonisolated static func isBinaryInsideMainBundle(
        _ url: URL,
        bundle: Bundle = .main
    ) -> Bool {
        guard let resourceURL = bundle.resourceURL?.resolvingSymlinksInPath().standardizedFileURL else { return false }
        let base = resourceURL.path
        let target = url.resolvingSymlinksInPath().standardizedFileURL.path
        // The trailing "/" prevents a sibling path that only prefixes the
        // resource-URL string (e.g. `.../Contents/Resources.evil/...`) from
        // sneaking through.
        return target == base || target.hasPrefix(base + "/")
    }

    private nonisolated static func hasReleaseSignature(_ url: URL) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        // The same stable release certificate enforced by sign-native-app.sh.
        let expression = "certificate root = H\"DB4FFD2432826CB4DA396D12CD2B3193E51448D7\""
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let code, let requirement else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess
    }

#if DEBUG
    /// Test-only seam. When `true`, `binaryCandidateURLs(for:)` behaves as
    /// in a release build (bundle candidates only) and `launch(...)`
    /// enforces the pre-launch containment check. Production code never
    /// touches this — flipping it in a release build has no effect because
    /// the whole `#if DEBUG` block is absent.
    nonisolated(unsafe) static var testForceBundleOnly: Bool = false
#endif

    private nonisolated static func runtimeDirectory(for provider: LocalTranscriptionProvider) -> String {
        switch provider {
        case .whisper: "whisper"
        case .parakeet: "parakeet"
        case .qwen: "qwen"
        }
    }

    private nonisolated static func binaryName(for provider: LocalTranscriptionProvider) -> String {
#if arch(arm64)
        let architecture = "arm64"
#else
        let architecture = "x64"
#endif
        return switch provider {
        case .whisper: "whisper-server-darwin-\(architecture)"
        case .parakeet: "sherpa-onnx-ipc-darwin-\(architecture)"
        case .qwen: "mlx-qwen3-asr"
        }
    }

    private func qwenModelID(_ model: String) -> String {
        model.contains("1.7b") ? "Qwen/Qwen3-ASR-1.7B" : "Qwen/Qwen3-ASR-0.6B"
    }

    private func availablePort(in range: ClosedRange<Int>) throws -> Int {
        guard let port = range.first(where: Self.isPortAvailable) else {
            throw LocalModelRuntimeError.noAvailablePort(range)
        }
        return port
    }

    private nonisolated static func isPortAvailable(_ port: Int) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    private nonisolated static func rms(ofPCM16 pcm: Data) -> Double {
        let count = pcm.count / MemoryLayout<Int16>.size
        guard count > 0 else { return 0 }
        var floats = [Float](repeating: 0, count: count)
        pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            vDSP_vflt16(samples.baseAddress!, 1, &floats, 1, vDSP_Length(count))
        }
        var meanSquare: Float = 0
        vDSP_measqv(floats, 1, &meanSquare, vDSP_Length(count))
        return sqrt(Double(meanSquare)) / 32768.0
    }

    private nonisolated static func transcript(from data: Data) -> String {
        if let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let text = payload["text"] as? String {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func stop(_ server: RunningServer) async {
        server.channel?.fail(CancellationError())
        await Self.terminate(server.process)
        // Audit P1-10: a graceful stop removes the runtime-state record so
        // the next launch's reaper does not chase a pid we already killed.
        if !server.process.isRunning, let stateURL = server.stateURL {
            try? fileManager.removeItem(at: stateURL)
        }
    }

    nonisolated static func terminate(_ process: Process, gracePeriod: TimeInterval = 0.5) async {
        guard process.isRunning else { return }
        let identity = processStartIdentity(process.processIdentifier)
        process.terminate()
        let deadline = Date().addingTimeInterval(gracePeriod)
        while process.isRunning, Date() < deadline {
            await terminationPause()
        }
        if process.isRunning, let identity, processStartIdentity(process.processIdentifier) == identity {
            Darwin.kill(process.processIdentifier, SIGKILL)
        }
        let killedDeadline = Date().addingTimeInterval(0.5)
        while process.isRunning, Date() < killedDeadline { await terminationPause() }
    }

    private nonisolated static func terminationPause() async {
        // Cleanup still waits without spinning when its parent task is cancelled.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) { continuation.resume() }
        }
    }

    // MARK: - Orphan reaper (audit P1-10)

    /// Serialised on disk under `AppPaths.runtimeStateDirectory` as
    /// `<kind>-<childPID>.json`. `ownerPID` identifies the Mouthpiece
    /// process that spawned the server; on the next launch the reaper
    /// treats a missing `ownerPID` as evidence the previous parent
    /// crashed / was Force Quit and the child reparented to launchd.
    private struct RuntimeStateRecord: Codable {
        let ownerPID: Int32
        let port: Int
        let executable: String
        let model: String
        let launchedAt: Date
        let processStart: String?
    }

    /// Writes the runtime-state record atomically. Failure is best-effort
    /// (still returns nil) — the child is already running and the reaper
    /// only depends on the file when a graceful stop cannot happen.
    private nonisolated static func writeRuntimeStateRecord(
        childPID: Int32,
        port: Int,
        executable: URL,
        model: String,
        kind: String
    ) -> URL? {
        let directory = AppPaths.runtimeStateDirectory
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            let record = RuntimeStateRecord(
                ownerPID: ProcessInfo.processInfo.processIdentifier,
                port: port,
                executable: executable.path,
                model: model,
                launchedAt: Date(),
                processStart: processStartIdentity(childPID)
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            let data = try encoder.encode(record)
            let url = directory.appendingPathComponent("\(kind)-\(childPID).json")
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private func runReaperIfNeeded() async {
        guard !didReapOrphans else { return }
        didReapOrphans = true
        await Self.reapOrphanServers()
    }

    /// Scans `directory` for runtime-state records whose owning Mouthpiece
    /// process no longer exists (crash / Force Quit / kernel kill), and
    /// terminates the recorded child process before deleting the file. Safe
    /// to call multiple times; idempotent when no orphans exist. Runs
    /// entirely off the actor so a whisper spawn can reap parakeet/qwen
    /// orphans and vice versa.
    nonisolated static func reapOrphanServers(
        directory: URL = AppPaths.runtimeStateDirectory,
        fileManager: FileManager = .default
    ) async {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        for url in entries where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let record = try? decoder.decode(RuntimeStateRecord.self, from: data)
            else { continue }
            // kill(_, 0) is the canonical liveness probe: success (0) means
            // the pid exists and we may signal it; ESRCH means the previous
            // owner is definitely gone and its children are orphans. Any
            // other errno (EPERM etc.) is conservative → skip.
            if Darwin.kill(record.ownerPID, 0) == 0 { continue }
            if errno != ESRCH { continue }
            defer { try? fileManager.removeItem(at: url) }
            // Extract the child pid from the filename (`<kind>-<pid>.json`).
            let base = url.deletingPathExtension().lastPathComponent
            guard let dash = base.lastIndex(of: "-"),
                  let childPID = Int32(base[base.index(after: dash)...]),
                  childPID > 0
            else { continue }
            // PID reuse: if the OS has already recycled the pid to a
            // different program, do NOT signal it — we could kill a shell,
            // an editor, anything. proc_pidpath is the resolving check.
            guard Self.pidHasExecutable(childPID, expected: record.executable) else { continue }
            guard let recordedStart = record.processStart, Self.processStartIdentity(childPID) == recordedStart else { continue }
            _ = Darwin.kill(childPID, SIGTERM)
            let deadline = Date().addingTimeInterval(0.5)
            while Date() < deadline {
                if Darwin.kill(childPID, 0) != 0, errno == ESRCH { break }
                await terminationPause()
            }
            if Darwin.kill(childPID, 0) == 0, Self.processStartIdentity(childPID) == recordedStart {
                _ = Darwin.kill(childPID, SIGKILL)
            }
        }
    }

    /// True when `proc_pidpath(pid)` resolves to `expected`. Used to defend
    /// against PID reuse before signalling a recorded child.
    private nonisolated static func pidHasExecutable(_ pid: Int32, expected: String) -> Bool {
        // PROC_PIDPATHINFO_MAXSIZE is 4 * MAXPATHLEN (4096) on macOS.
        let capacity = 4096
        var buffer = [Int8](repeating: 0, count: capacity)
        let length = buffer.withUnsafeMutableBufferPointer { ptr -> Int32 in
            guard let base = ptr.baseAddress else { return 0 }
            return proc_pidpath(pid, UnsafeMutableRawPointer(base), UInt32(capacity))
        }
        guard length > 0 else { return false }
        return String(cString: buffer) == expected
    }

    nonisolated static func processStartIdentity(_ pid: Int32) -> String? {
        var info = proc_bsdinfo()
        let count = withUnsafeMutablePointer(to: &info) {
            proc_pidinfo(pid, 3, 0, UnsafeMutableRawPointer($0), Int32(MemoryLayout<proc_bsdinfo>.size))
        }
        guard count == MemoryLayout<proc_bsdinfo>.size else { return nil }
        return "\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)"
    }
}

/// libproc.h forward declaration — avoids a bridging-header change just to
/// resolve one symbol used by the orphan reaper.
@_silgen_name("proc_pidpath")
private func proc_pidpath(
    _ pid: pid_t,
    _ buffer: UnsafeMutableRawPointer?,
    _ buffersize: UInt32
) -> Int32

@_silgen_name("proc_pidinfo")
private func proc_pidinfo(_ pid: Int32, _ flavor: Int32, _ arg: UInt64, _ buffer: UnsafeMutableRawPointer, _ size: Int32) -> Int32

private extension Data {
    func chunked(maximumBytes: Int) -> [Data] {
        guard count > maximumBytes else { return [self] }
        return stride(from: startIndex, to: endIndex, by: maximumBytes).map { start in
            self[start..<Swift.min(start + maximumBytes, endIndex)]
        }
    }

    mutating func append(_ string: String) {
        append(contentsOf: string.utf8)
    }

    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }

    mutating func appendLittleEndian(_ value: Float32) {
        appendLittleEndian(value.bitPattern)
    }
}
