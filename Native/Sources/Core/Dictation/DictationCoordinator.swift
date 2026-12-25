import Foundation
import Carbon

// Test seam: the local transcription edge runs out-of-process (whisper /
// parakeet / qwen servers), which unit tests cannot launch. These are the only
// three calls the coordinator makes on it; LocalModelRuntime is the production
// conformance and stays the default.
protocol LocalTranscriptionRuntime: Sendable {
    func status(provider: LocalTranscriptionProvider, model: String) async -> LocalModelStatus
    func transcribe(pcm16: Data, settings: AppSettings, prompt: String?) async throws -> String
    func stopAll() async
}

extension LocalModelRuntime: LocalTranscriptionRuntime {}

actor DictationCoordinator {
    private let audio: AudioCaptureService
    private let history: HistoryRepository
    // P1-15: widened from `KeychainStore` to the CredentialStore protocol so
    // tests can inject an in-memory store and skip the SecurityAgent prompt
    // that otherwise makes DictationCoordinatorTests XCTSkip on CI / locked
    // screens. The production wire-up in AppEnvironment still passes the
    // KeychainStore singleton, so behavior is unchanged.
    private let keychain: any CredentialStore
    private let logger: DebugLogStore
    private let insertion: TextInsertionService
    private let capsule: CapsuleController
    private let batchClient: BatchTranscriptionClient
    private let localRuntime: any LocalTranscriptionRuntime
    private let reasoning: ReasoningService
    private let mediaPlayback = MediaPlaybackController()
    // Test seam: swaps the selected realtime provider for a scripted stub in
    // unit tests; nil (the default) keeps the production provider wiring.
    private let realtimeProviderOverride: (any RealtimeTranscriptionProvider)?
    private let onHistoryChanged: (@Sendable () -> Void)?
    private let onStartAccepted: (@MainActor @Sendable (AppSettings) -> Void)?
    private let onSnapshot: @MainActor @Sendable (DictationSnapshot) -> Void
    private let onFailure: (@MainActor @Sendable (Error) -> Void)?
    private let onTranscriptionSaved: (@MainActor @Sendable (TranscriptionRecord, TextInsertionTarget?, CorrectionTextSnapshot?) -> Void)?

    private var machine = DictationStateMachine()
    private var target: TextInsertionTarget?
    private var capture = RecordedAudioBuffer()
    private var sentByteCount = 0
    private var realtimeFailure: Error?
    private var captureInterrupted = false
    private var provider: (any RealtimeTranscriptionProvider)?
    private var providerSessionID: UUID?
    private var audioStreamingStarted = false
    private var activeSettings = AppSettings()
    // P2-10: the session's single sensitive-app decision, taken from the target
    // captured at start() and read by every transcript sink (insertion,
    // history, debug log, cloud reasoning) so they cannot drift apart.
    private var sensitivity = SensitivityGate.inactive
    private var privacyPermit: SessionPrivacyPermit?
    private var newestPrivacyRevision = -1
    private var newestPrivacyPolicy: AppSettings?
    private var usingCloudFallback = false
    private var speechGate = SpeechActivityGate()
    private var maximumDurationTask: Task<Void, Never>?
    private var preparingWatchdogTask: Task<Void, Never>?
    private var frameTask: Task<Void, Never>?
    private var frameContinuation: AsyncStream<Void>.Continuation?
    // P2-1: single-consumer AsyncStream drains provider events in emit
    // order. Pre-fix, one unstructured `Task { await handle(event) }` per
    // callback let a late `.partial` overwrite a `.final`. `testEventHandleDelay`
    // is the DEBUG-only seam for `testProviderEventsProcessInOrder`; nil
    // (default) means the delay hook is inert in production.
    private var providerEventTask: Task<Void, Never>?
    private var providerEventContinuation: AsyncStream<RealtimeTranscriptionEvent>.Continuation?
    private var testEventHandleDelay: (@Sendable (RealtimeTranscriptionEvent) -> Duration?)?
    private var reasoningTask: Task<String, Error>?
    private var transcriptionTask: Task<String, Error>?
    private var insertionTask: Task<TextInsertionOutcome, Error>?
    private var insertionDeadlineSessionID: UUID?
    private var stopWatchdogTask: Task<Void, Never>?
    private var stopTimeout: Duration = .seconds(120)
    #if DEBUG
    private var submittedFirstLevel = false
    private var testStopDeadlineSleep: (@Sendable (Duration) async throws -> Void)?
    #endif
    private var recoverableText: String?
    private var persistenceTask: Task<TranscriptionRecord, Error>?
    private var mediaPauseTask: Task<Void, Never>?
    private var cancellingSessionID: UUID?
    private var tearingDown = false

    init(
        audio: AudioCaptureService,
        history: HistoryRepository,
        keychain: any CredentialStore,
        logger: DebugLogStore,
        insertion: TextInsertionService,
        capsule: CapsuleController,
        batchClient: BatchTranscriptionClient = BatchTranscriptionClient(),
        localRuntime: any LocalTranscriptionRuntime = LocalModelRuntime(),
        reasoningService: ReasoningService? = nil,
        realtimeProviderOverride: (any RealtimeTranscriptionProvider)? = nil,
        onHistoryChanged: (@Sendable () -> Void)? = nil,
        onStartAccepted: (@MainActor @Sendable (AppSettings) -> Void)? = nil,
        onFailure: (@MainActor @Sendable (Error) -> Void)? = nil,
        onTranscriptionSaved: (@MainActor @Sendable (TranscriptionRecord, TextInsertionTarget?, CorrectionTextSnapshot?) -> Void)? = nil,
        onSnapshot: @escaping @MainActor @Sendable (DictationSnapshot) -> Void
    ) {
        self.audio = audio
        self.history = history
        self.keychain = keychain
        self.logger = logger
        self.insertion = insertion
        self.capsule = capsule
        self.batchClient = batchClient
        self.localRuntime = localRuntime
        self.reasoning = reasoningService ?? ReasoningService(keychain: keychain)
        self.realtimeProviderOverride = realtimeProviderOverride
        self.onHistoryChanged = onHistoryChanged
        self.onStartAccepted = onStartAccepted
        self.onSnapshot = onSnapshot
        self.onFailure = onFailure
        self.onTranscriptionSaved = onTranscriptionSaved
    }

    func shutdown() async {
        guard !tearingDown else { return }
        tearingDown = true
        defer { tearingDown = false }
        let endingSessionID = machine.snapshot.sessionID
        cancellingSessionID = endingSessionID
        privacyPermit?.invalidate()
        defer { if cancellingSessionID == endingSessionID { cancellingSessionID = nil } }
        maximumDurationTask?.cancel()
        maximumDurationTask = nil
        preparingWatchdogTask?.cancel()
        preparingWatchdogTask = nil
        frameTask?.cancel()
        frameTask = nil
        frameContinuation?.finish()
        frameContinuation = nil
        terminateProviderEventStream()
        reasoningTask?.cancel()
        reasoningTask = nil
        transcriptionTask?.cancel()
        transcriptionTask = nil
        insertionTask?.cancel()
        insertionTask = nil
        stopWatchdogTask?.cancel()
        stopWatchdogTask = nil
        let endingProvider = provider
        await stopAudioCapture()
        await resumePausedMedia()
        await endingProvider?.cancel()
        await localRuntime.stopAll()
        provider = nil
        providerSessionID = nil
        target = nil
        sensitivity = .inactive
        privacyPermit = nil
        capture.discard()
        machine.reset()
        await publish()
        await capsule.hide()
    }

    func start(settings: AppSettings, privacyRevision: Int = 0) async {
        guard cancellingSessionID == nil, !tearingDown, !Task.isCancelled else { return }
        // Delivery and the learning handoff are complete. Replace only the
        // success notice, claiming the next session before any suspension.
        if machine.snapshot.phase == .completed { retireSession() }
        guard machine.snapshot.sessionID == nil else { return }
        let sessionID = UUID()
        do {
            try machine.begin(sessionID: sessionID, isTranslation: settings.translationEnabled)
            #if DEBUG
            DictationTrace.mark("Start accepted", sessionID)
            #endif
            armPreparingWatchdog(for: sessionID)
            activeSettings = settings
            if privacyRevision >= newestPrivacyRevision {
                newestPrivacyRevision = privacyRevision
                newestPrivacyPolicy = settings
            } else if let newestPrivacyPolicy {
                applyPrivacyRestrictions(newestPrivacyPolicy)
            }
            try settings.validateEndpoints()
            audioStreamingStarted = false
            sentByteCount = 0
            #if DEBUG
            submittedFirstLevel = false
            #endif
            realtimeFailure = nil
            captureInterrupted = false
            usingCloudFallback = false
            recoverableText = nil
            persistenceTask = nil
            speechGate = SpeechActivityGate()
            if settings.pauseOtherMediaDuringDictation { pauseMedia(for: sessionID) }
            await MainActor.run {
                onStartAccepted?(settings)
                capsule.setLanguage(settings.uiLanguage)
            }
            guard isCurrent(sessionID, phase: .preparing) else { return }
            capture = RecordedAudioBuffer()
            let capturedTarget = await insertion.captureTarget()
            #if DEBUG
            DictationTrace.mark("Target captured", sessionID)
            #endif
            guard isCurrent(sessionID, phase: .preparing) else { return }
            target = capturedTarget
            sensitivity = SensitivityGate(target: target, settings: activeSettings)
            let sessionCapture = capture
            let permit = SessionPrivacyPermit { [weak self] in
                sessionCapture.discard()
                Task { await self?.privacyWasRevoked(sessionID: sessionID) }
            }
            if !activeSettings.historyEnabled { permit.disableHistory() }
            if !activeSettings.allowCloudFallback { permit.disableCloudFallback() }
            privacyPermit = permit
            guard await checkPrivacy(sessionID: sessionID), isCurrent(sessionID, phase: .preparing) else { return }
            await capsule.setTarget(
                processIdentifier: target?.processIdentifier,
                applicationName: target?.applicationName
            )
            await publish(show: true)
            #if DEBUG
            DictationTrace.mark("Preparing submitted", sessionID)
            #endif
            // P2-10: the log sink records that the gate closed, never any
            // transcript text — that is the whole point of gating it here.
            var startMetadata: [String: String] = settings.translationEnabled ? ["translation": "true"] : [:]
            if sensitivity.isProtectedSession { startMetadata["sensitiveApp"] = "true" }
            await logger.write(
                .info,
                "Dictation session started",
                metadata: startMetadata,
                sessionID: sessionID
            )
            await Self.logPreparingStep("audioPermission.begin", logger: logger, sessionID: sessionID)
            guard isCurrent(sessionID, phase: .preparing) else { return }
            guard await audio.requestPermission() else { throw AudioCaptureError.permissionDenied }
            await Self.logPreparingStep("audioPermission.end", logger: logger, sessionID: sessionID)
            guard isCurrent(sessionID, phase: .preparing) else { return }
            let (frameContinuation, levelContinuation) = startAudioStreams(for: sessionID)
            let capture = capture
            await Self.logPreparingStep("audioStart.begin", logger: logger, sessionID: sessionID)
            guard isCurrent(sessionID, phase: .preparing) else { return }
            #if DEBUG
            DictationTrace.mark("Capture requested", sessionID)
            #endif
            try await audio.start(
                selectedDeviceUID: settings.selectedMicrophoneUID,
                onFrame: { frame, rms in
                    guard permit.isValid, !frame.isEmpty else { return }
                    if capture.append(frame, rms: rms.isFinite && rms >= 0 ? rms : 0) {
                        levelContinuation.yield(capture.visualLevel)
                    }
                    frameContinuation.yield(())
                },
                onLevel: nil,
                onSessionInterrupted: { [weak self] in
                    Task { await self?.handleAudioSessionInterruption(sessionID: sessionID) }
                },
                onDiagnostics: { [weak self] droppedFrames in
                    if droppedFrames > 0 { capture.markIncomplete() }
                    Task { await self?.reportDroppedFrames(droppedFrames, sessionID: sessionID) }
                },
                onCaptureEvent: { [weak self, logger] event, metadata in
                    if event == "Audio conversion failed", capture.count > 0 {
                        capture.markIncomplete()
                        Task { await self?.handleAudioSessionInterruption(sessionID: sessionID) }
                    }
                    Task {
                        await logger.write(metadata["error"] == nil ? .debug : .warning,
                                           event, metadata: metadata, sessionID: sessionID)
                    }
                }
            )
            #if DEBUG
            DictationTrace.mark("Capture ready", sessionID)
            #endif
            await Self.logPreparingStep("audioStart.end", logger: logger, sessionID: sessionID)
            guard isCurrent(sessionID, phase: .preparing) else {
                return
            }

            if !settings.useLocalTranscription, let realtime = realtimeProvider(for: settings) {
                await Self.logPreparingStep("apiKeyRead.begin", logger: logger, sessionID: sessionID)
                guard let key = try await keychain.read(realtime.account), !key.isEmpty else {
                    throw BailianRealtimeError.missingAPIKey
                }
                await Self.logPreparingStep("apiKeyRead.end", logger: logger, sessionID: sessionID)
                guard isCurrent(sessionID, phase: .preparing) else { return }
                provider = realtime.provider
                providerSessionID = sessionID
                let configuration = realtimeConfiguration(
                    settings: settings,
                    apiKey: key,
                    defaultModel: realtime.defaultModel
                )
                // P2-1: one consumer task per session drains provider events
                // sequentially in emit order. Pre-fix, each event spawned its
                // own unstructured `Task { await handle(event) }`, so a late
                // `.partial` could overwrite a `.final` on `partialText`.
                let yieldEvent = armProviderEventStream(sessionID: sessionID)
                await Self.logPreparingStep("realtimeConnect.begin", logger: logger, sessionID: sessionID)
                #if DEBUG
                DictationTrace.mark("Connect requested", sessionID)
                #endif
                do {
                    guard await checkPrivacy(sessionID: sessionID), isCurrent(sessionID, phase: .preparing) else { return }
                    try await realtime.provider.connect(
                        configuration: configuration,
                        onEvent: yieldEvent
                    )
                    if settings.cloudTranscriptionProvider == "bailian" {
                        await logger.write(
                            .debug,
                            "Bailian realtime task started",
                            metadata: bailianMetadata(configuration),
                            sessionID: sessionID
                        )
                    }
                    guard isCurrent(sessionID, phase: .preparing) else {
                        await realtime.provider.cancel()
                        return
                    }
                    audioStreamingStarted = true
                    frameContinuation.yield(())
                } catch {
                    await realtime.provider.cancel()
                    guard isCurrent(sessionID, phase: .preparing) else { return }
                    if !providerHasBatchEndpoint(settings.cloudTranscriptionProvider) {
                        throw error
                    }
                    await logger.write(
                        .warning,
                        "Realtime connection failed; retaining audio for batch fallback",
                        metadata: ["error": error.localizedDescription],
                        sessionID: sessionID
                    )
                    guard isCurrent(sessionID, phase: .preparing) else { return }
                    provider = nil
                    providerSessionID = nil
                }
            }
            try machine.transition(to: .recording, sessionID: sessionID)
            #if DEBUG
            DictationTrace.mark("Recording ready", sessionID)
            #endif
            preparingWatchdogTask?.cancel()
            preparingWatchdogTask = nil
            armMaximumDuration(for: sessionID)
            await logger.write(.debug, "Dictation phase changed", metadata: ["phase": "recording"], sessionID: sessionID)
            await publish()
        } catch {
            // stop() may already be draining PCM while cancelling a pending
            // first-frame wait. Its stale startup error must not discard that recording.
            if isCurrent(sessionID, phase: .preparing), cancellingSessionID != sessionID {
                await fail(error, sessionID: sessionID)
            }
        }
    }

    func stop() async {
        guard let sessionID = machine.snapshot.sessionID,
              machine.snapshot.phase == .recording || machine.snapshot.phase == .preparing else { return }
        // A fast double-toggle stops before any audio arrives; surfacing
        // noAudioFrames for 2.4s would punish the user for changing their mind.
        if machine.snapshot.phase == .preparing, capture.count == 0 {
            await cancel()
            return
        }
        guard await checkPrivacy(sessionID: sessionID),
              isCurrent(sessionID, phase: .recording) || isCurrent(sessionID, phase: .preparing) else { return }
        var manualPasteText: String?
        do {
            maximumDurationTask?.cancel()
            maximumDurationTask = nil
            preparingWatchdogTask?.cancel()
            preparingWatchdogTask = nil
            try machine.transition(to: .stopping, sessionID: sessionID)
            #if DEBUG
            DictationTrace.mark("Stop accepted", sessionID)
            let deadlineSleep = testStopDeadlineSleep
            #endif
            let timeout = stopTimeout
            stopWatchdogTask = Task { [weak self] in
                do {
                    #if DEBUG
                    if let deadlineSleep { try await deadlineSleep(timeout) }
                    else { try await Task.sleep(for: timeout) }
                    #else
                    try await Task.sleep(for: timeout)
                    #endif
                } catch { return }
                guard !Task.isCancelled else { return }
                await self?.stopDeadlineExpired(sessionID: sessionID)
            }
            await publish()
            await stopAudioCapture()
            guard isCurrent(sessionID, phase: .stopping) else { return }
            #if DEBUG
            DictationTrace.mark("Capture drained", sessionID)
            #endif
            // audio.stop() drained the converter (emitRemainder included), so
            // every tail frame has been yielded by now. Finish the stream and
            // wait for the consumer to append/send them before snapshotting
            // the PCM; frames landing after the snapshot used to be lost.
            frameContinuation?.finish()
            frameContinuation = nil
            // P2-1: drain every already-yielded provider event through the
            // single consumer before we snapshot partialText for the fallback.
            providerEventContinuation?.finish()
            providerEventContinuation = nil
            // P2-2: bound both drains with a shared watchdog so a hung audio
            // engine (never releasing the frame continuation) or a dead
            // provider socket (whose event stream never finishes) can't wedge
            // the session in .stopping forever. On timeout we cancel the
            // consumers (safe: AsyncStream `for await` exits on cancellation)
            // and let finalize proceed with whatever PCM/partial text is
            // available — losing an in-flight tail beats losing the whole
            // recording, which is what unbounded drains cost the user pre-fix.
            await runBoundedStopDrain(sessionID: sessionID)
            #if DEBUG
            DictationTrace.mark("Send drained", sessionID)
            #endif
            guard isCurrent(sessionID, phase: .stopping) else { return }
            await resumePausedMedia()
            guard isCurrent(sessionID, phase: .stopping) else { return }
            try machine.transition(to: .finalizing, sessionID: sessionID)
            #if DEBUG
            DictationTrace.mark("Media resumed", sessionID)
            #endif
            await publish()

            captureInterrupted = captureInterrupted || capture.incomplete
            let captured = capture.take()
            speechGate = captured.gate
            let recordedPCM = speechGate.trimmed(captured.pcm)
            let capturedByteCount = captured.pcm.count
            // Free the raw capture buffer now (about 2 MB per recorded minute);
            // keeping it alive alongside the trimmed copy and the WAV payload
            // tripled peak memory on long sessions.
            await logger.write(
                .debug,
                "Audio capture completed",
                metadata: [
                    "bytes": String(capturedByteCount),
                    "durationMilliseconds": String(capturedByteCount * 1_000 / (AudioCaptureService.outputSampleRate * 2)),
                    "peakRMS": String(format: "%.6f", speechGate.peakRMS),
                    "speechDetected": String(speechGate.speechDetectedEver),
                ],
                sessionID: sessionID
            )

            var rawText = machine.snapshot.partialText
            // NEW-7: this path used to rethrow for providers without a batch
            // endpoint whenever no partial existed, and fail() -> resetIfCurrent
            // wipes the captured PCM — so a realtime error or finalize timeout
            // destroyed recoverable audio even with local fallback available.
            // Remember the error instead and let the same recovery ladder the
            // empty-transcript trigger uses decide; it resurfaces this error
            // when no fallback route exists.
            var realtimeError = realtimeFailure
            if let provider, providerSessionID == sessionID {
                do {
                    let realtimeText = try await Self.finishWithTimeout(provider)
                    #if DEBUG
                    DictationTrace.mark("Realtime finalized", sessionID)
                    #endif
                    guard isCurrent(sessionID, phase: .finalizing) else { return }
                    if !realtimeText.isEmpty { rawText = realtimeText }
                } catch {
                    guard isCurrent(sessionID, phase: .finalizing) else { return }
                    realtimeError = error
                    if let incomplete = error as? RealtimeIncompleteError, !incomplete.partialText.isEmpty {
                        rawText = incomplete.partialText
                    }
                    let hasPartial = !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    await logger.write(
                        .warning,
                        hasPartial
                            ? "Realtime finalize failed; retaining the partial while recovering audio"
                            : "Realtime finalize failed; recovering from the retained audio",
                        metadata: ["error": error.localizedDescription],
                        sessionID: sessionID
                    )
                    guard isCurrent(sessionID, phase: .finalizing) else { return }
                }
                self.provider = nil
                providerSessionID = nil
                await provider.cancel()
                guard isCurrent(sessionID, phase: .finalizing) else { return }
            }
            guard isCurrent(sessionID, phase: .finalizing) else { return }
            if realtimeError != nil || rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                do {
                    guard let recovered = try await recoverEmptyRealtimeTranscript(
                    pcm16: recordedPCM,
                    capturedByteCount: capturedByteCount,
                    realtimeError: realtimeError,
                    sessionID: sessionID
                    ) else { return }
                    rawText = recovered
                } catch {
                    guard isCurrent(sessionID, phase: .finalizing), !(error is CancellationError) else { return }
                    if !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        _ = try await persistIfAllowed(text: rawText, rawText: rawText, completion: "partial")
                        throw RealtimeIncompleteError(partialText: "", reason: "Recovery failed. Check the partial result in history before using it.")
                    }
                    throw error
                }
            }
            guard isCurrent(sessionID, phase: .finalizing) else { return }
            let normalizedRawText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedRawText.isEmpty else {
                throw DictationSessionError.noSpeech
            }
            recoverableText = normalizedRawText
            if captureInterrupted {
                _ = try await persistIfAllowed(text: normalizedRawText, rawText: normalizedRawText, completion: "partial")
                throw AudioCaptureError.inputDeviceChanged
            }
            // Only complete recognitions may become clipboard fallbacks.
            manualPasteText = normalizedRawText
            try await insertion.validateOutputContext(for: target, settings: activeSettings)
            guard isCurrent(sessionID, phase: .finalizing) else { return }
            let willProcess = ReasoningService.shouldCallModel(settings: activeSettings, target: target)
            if willProcess {
                try machine.transition(to: .processing, sessionID: sessionID)
                await publish()
            }
            let finalText: String
            let reasoningStartedAt = Date()
            #if DEBUG
            DictationTrace.mark("Reasoning started", sessionID)
            #endif
            var reasoningError: Error?
            // F4: reasoningTask holds the bounded wrapper, so cancel() /
            // shutdown() also cancels the request and the deadline timer.
            guard await checkPrivacy(sessionID: sessionID) else { return }
            let permit = privacyPermit
            let task = Self.startBoundedReasoning(service: reasoning, text: normalizedRawText, settings: activeSettings,
                                                 target: target, isAuthorized: { permit?.isValid != false })
            reasoningTask = task
            do {
                // Bound cloud cleanup at 8s; a slow provider falls back to the
                // raw transcript instead of stalling finalize for the full
                // request timeout.
                let result = try await task.value
                finalText = result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? normalizedRawText : result
                if machine.snapshot.sessionID == sessionID { reasoningTask = nil }
                guard isCurrent(sessionID, phase: .finalizing) || isCurrent(sessionID, phase: .processing) else { return }
            } catch {
                if machine.snapshot.sessionID == sessionID { reasoningTask = nil }
                // Cancellation belongs to cancel()/shutdown(): no raw fallback.
                if error is CancellationError { return }
                guard isCurrent(sessionID, phase: .finalizing) || isCurrent(sessionID, phase: .processing) else { return }
                finalText = normalizedRawText
                reasoningError = error
                await capsule.flashStatus(localizedKey: "capsule.polishingFallback", sessionID: sessionID)
                guard isCurrent(sessionID, phase: .finalizing) || isCurrent(sessionID, phase: .processing) else { return }
            }
            #if DEBUG
            DictationTrace.mark("Reasoning finished", sessionID)
            #endif
            await Self.logReasoning(
                logger, willProcess: willProcess, startedAt: reasoningStartedAt, settings: activeSettings,
                rawText: normalizedRawText, result: reasoningError == nil ? finalText : nil,
                error: reasoningError, sessionID: sessionID
            )
            guard machine.snapshot.sessionID == sessionID, cancellingSessionID != sessionID else { return }
            manualPasteText = finalText
            try await insertion.validateOutputContext(for: target, settings: activeSettings)
            guard await checkPrivacy(sessionID: sessionID) else { return }

            // insert() only guards the auto-paste branch; without this the
            // transcript still lands in the clipboard while a password manager
            // or bank app is frontmost. P2-10: same decision as every other
            // sink, so the policies cannot diverge again.
            if sensitivity.blocksInsertion, let target {
                throw TextInsertionError.blockedSensitiveApplication(target.applicationName)
            }

            // A complete recognition survives an unavailable or uncertain editor.
            // Learning starts only after a successful output, below.
            let savedRecord = try await persistIfAllowed(text: finalText, rawText: normalizedRawText)
            #if DEBUG
            DictationTrace.mark("Persistence finished", sessionID)
            #endif
            guard await checkPrivacy(sessionID: sessionID) else { return }

            #if DEBUG
            DictationTrace.mark("Delivery started", sessionID)
            #endif
            let completionPhase: DictationPhase
            var correctionBefore: CorrectionTextSnapshot?
            var copyReason: String?
            var deliveredTarget: TextInsertionTarget?
            if activeSettings.automaticallyPasteTranscription {
                try machine.transition(to: .inserting, sessionID: sessionID)
                await publish()
                do {
                    correctionBefore = try await deliver(finalText, to: target, sessionID: sessionID)
                    deliveredTarget = target
                } catch {
                    guard isCurrent(sessionID, phase: .inserting) else { return }
                    guard let reason = Self.clipboardFallbackReason(for: error) else { throw error }
                    copyReason = reason
                }
                guard isCurrent(sessionID, phase: .inserting) else { return }
                insertionTask = nil
                stopWatchdogTask?.cancel()
                stopWatchdogTask = nil
                completionPhase = .inserting
            } else {
                // F1: after reasoning the session is in .processing, not
                // .finalizing; both are allowed to reach .completed.
                guard machine.snapshot.phase == .finalizing || machine.snapshot.phase == .processing else { return }
                completionPhase = machine.snapshot.phase
            }
            guard isCurrent(sessionID, phase: completionPhase) else { return }
            if copyReason != nil || (activeSettings.keepTranscriptionInClipboard && machine.snapshot.insertionOutcome != .pasteEventSent) {
                let permit = privacyPermit
                try await insertion.copyToClipboard(finalText, isAuthorized: { permit?.isValid != false })
                guard isCurrent(sessionID, phase: completionPhase) else { return }
            }
            if let copyReason {
                await logger.write(.info, "Automatic insertion fell back to clipboard", metadata: ["reason": copyReason], sessionID: sessionID)
                guard isCurrent(sessionID, phase: completionPhase) else { return }
            }
            #if DEBUG
            DictationTrace.mark("Delivery finished", sessionID)
            #endif
            // P2-10: a sensitive session never reaches SQLite. Pre-fix this only
            // held when the insertion gate above threw first, so a user who
            // allowed insertion into a password manager still got the password
            // written to the history database in clear text. The clipboard stays
            // tied to the insertion policy the user opted into above.
            if let savedRecord, activeSettings.correctionLearningEnabled, !activeSettings.translationEnabled {
                await onTranscriptionSaved?(
                    savedRecord, deliveredTarget, correctionBefore
                )
            }
            guard isCurrent(sessionID, phase: completionPhase) else { return }
            try await completeDelivery(sessionID: sessionID, notice: copyReason == nil ? nil : "capsule.copiedToClipboard")
        } catch TextInsertionError.secureInputActive {
            await handleSecureKeyboardInput(manualPasteText, sessionID: sessionID)
        } catch {
            await fail(error, sessionID: sessionID)
        }
    }

    private func handleSecureKeyboardInput(_ text: String?, sessionID: UUID) async {
        guard await checkPrivacy(sessionID: sessionID) else { return }
        guard let text, !sensitivity.blocksInsertion,
              activeSettings.automaticallyPasteTranscription || activeSettings.keepTranscriptionInClipboard else {
            await fail(TextInsertionError.secureInputActive, sessionID: sessionID)
            return
        }
        stopWatchdogTask?.cancel()
        stopWatchdogTask = nil
        insertionTask = nil
        let permit = privacyPermit
        do {
            try await insertion.copyForManualPaste(text, from: target, isAuthorized: { permit?.isValid == true })
            guard await checkPrivacy(sessionID: sessionID) else { return }
            let delivered = machine.snapshot.insertionOutcome != nil
            await logger.write(.info, "Secure keyboard input: kept transcript on clipboard",
                               metadata: ["phase": machine.snapshot.phase.rawValue], sessionID: sessionID)
            guard await checkPrivacy(sessionID: sessionID) else { return }
            try await completeDelivery(sessionID: sessionID, notice: delivered ? nil : "capsule.secureInputBlocked")
        } catch {
            guard await checkPrivacy(sessionID: sessionID) else { return }
            await fail(error, sessionID: sessionID)
        }
    }

    private func completeDelivery(sessionID: UUID, notice: String?) async throws {
        stopWatchdogTask?.cancel()
        stopWatchdogTask = nil
        let duration: Duration = notice == nil ? .milliseconds(550) : .seconds(1.6)
        try machine.transition(to: .completed, sessionID: sessionID)
        await publish(copyNotice: notice)
        #if DEBUG
        DictationTrace.mark("Completion submitted", sessionID)
        #endif
        await logger.write(.info, "Dictation session completed", sessionID: sessionID)
        try? await Task.sleep(for: duration)
        await resetIfCurrent(sessionID)
    }

    private func deliver(_ text: String, to target: TextInsertionTarget?, sessionID: UUID) async throws -> CorrectionTextSnapshot? {
        guard let target else { throw TextInsertionError.targetUnavailable }
        var correctionBefore: CorrectionTextSnapshot?
        if activeSettings.correctionLearningEnabled, !activeSettings.translationEnabled, !sensitivity.blocksPersistence {
            correctionBefore = await TextInsertionService.correctionSnapshot(for: target)
        }
        guard isCurrent(sessionID, phase: .inserting) else { throw CancellationError() }
        guard insertionDeadlineSessionID != sessionID else { throw DictationSessionError.finalizeTimedOut }
        let insertion = insertion
        let settings = activeSettings
        let permit = privacyPermit
        let operation = Task {
            guard permit?.isValid != false else { throw CancellationError() }
            return try await insertion.insert(text, into: target, settings: settings)
        }
        let bounded = Task { try await Self.reasoningWithTimeout(operation, timeout: .seconds(6)) }
        insertionTask = bounded
        let outcome: TextInsertionOutcome
        do {
            outcome = try await bounded.value
        } catch is CancellationError where insertionDeadlineSessionID == sessionID {
            throw DictationSessionError.finalizeTimedOut
        }
        guard isCurrent(sessionID, phase: .inserting) else { throw CancellationError() }
        try machine.recordInsertionOutcome(outcome, sessionID: sessionID)
        return correctionBefore
    }

    private static func clipboardFallbackReason(for error: Error) -> String? {
        if (error as? DictationSessionError) == .finalizeTimedOut { return "insertion timeout" }
        return switch error as? TextInsertionError {
        case .targetUnavailable: "target unavailable"
        case .targetBusy: "target busy"
        case .accessibilityPermissionDenied: "accessibility permission denied"
        case .insertionFailed: "insertion failed"
        case .clipboardUnavailable: "clipboard unavailable"
        case .secureInputActive, .protectedField, .blockedSensitiveApplication, nil: nil
        }
    }

    private func stopDeadlineExpired(sessionID: UUID) async {
        guard !Task.isCancelled else { return }
        if isCurrent(sessionID, phase: .inserting) {
            insertionDeadlineSessionID = sessionID
            insertionTask?.cancel()
        } else {
            await fail(DictationSessionError.finalizeTimedOut, sessionID: sessionID)
        }
    }

    private func persistIfAllowed(
        text: String, rawText: String, completion: String = "complete"
    ) async throws -> TranscriptionRecord? {
        guard activeSettings.historyEnabled, !sensitivity.blocksPersistence,
              privacyPermit?.isValid != false else { return nil }
        if let persistenceTask { return try await persistenceTask.value }
        let history = history
        let permit = privacyPermit
        let task = Task { [onHistoryChanged] in
            let saved = try await history.save(text: text, rawText: rawText, completion: completion,
                                               canSave: { permit?.canPersist != false })
            // This task is shared with timeout recovery. Notify once even if
            // the user cancels insertion after a successful save.
            onHistoryChanged?()
            return saved
        }
        persistenceTask = task
        do { return try await task.value }
        catch is CancellationError {
            // Turning history off leaves the explicitly permitted dictation
            // usable, but its queued save must not commit or start learning.
            if !activeSettings.historyEnabled, privacyPermit?.isValid != false { return nil }
            throw CancellationError()
        }
    }

    func cancel() async {
        guard let sessionID = machine.snapshot.sessionID, machine.snapshot.phase.isActive,
              cancellingSessionID == nil else { return }
        cancellingSessionID = sessionID
        privacyPermit?.invalidate()
        defer { if cancellingSessionID == sessionID { cancellingSessionID = nil } }
        maximumDurationTask?.cancel()
        maximumDurationTask = nil
        preparingWatchdogTask?.cancel()
        preparingWatchdogTask = nil
        reasoningTask?.cancel()
        reasoningTask = nil
        transcriptionTask?.cancel()
        transcriptionTask = nil
        insertionTask?.cancel()
        insertionTask = nil
        stopWatchdogTask?.cancel()
        stopWatchdogTask = nil
        frameTask?.cancel()
        frameContinuation?.finish()
        capture.discard()
        await stopAudioCapture()
        guard machine.snapshot.sessionID == sessionID else { return }
        await resumePausedMedia()
        guard machine.snapshot.sessionID == sessionID else { return }
        if providerSessionID == sessionID { await provider?.cancel() }
        do { try machine.transition(to: .cancelled, sessionID: sessionID) } catch { return }
        await logger.write(.info, "Dictation session cancelled", sessionID: sessionID)
        await publish()
        try? await Task.sleep(for: .milliseconds(250))
        await resetIfCurrent(sessionID)
    }

    // B4: the translation hotkey used to decide cancel-vs-start from the
    // @Published UI snapshot, which lags the actor; a suffix press racing the
    // main hotkey skipped the cancel, start() no-oped against the already
    // active main session, and the mis-set activation owner kept push-to-talk
    // release from stopping it. Deciding on the actor against the machine's
    // real state closes that window. Returns true when the now-active session
    // is a translation session, so the caller only claims the translation
    // activation when it actually took effect.
    func restartForTranslation(settings: AppSettings, privacyRevision: Int = 0) async -> Bool {
        // The settle sleep suspends the actor, so a queued main-hotkey start
        // can claim the session slot before our start() runs and turn the
        // translation restart into a silent no-op. Re-cancel whatever
        // appeared, bounded so a genuinely failing start cannot loop forever.
        for _ in 0..<3 {
            if machine.snapshot.phase.isActive {
                await cancel()
                // Preserve the brief settle delay the hotkey handler used between
                // cancel and restart so the capsule hide/reset publishes cleanly.
                try? await Task.sleep(for: .milliseconds(80))
                continue
            }
            await start(settings: settings, privacyRevision: privacyRevision)
            break
        }
        let started = machine.snapshot.phase.isActive && machine.snapshot.isTranslation
        if !started {
            await logger.write(
                .warning,
                "Translation restart did not take effect",
                metadata: ["phase": String(describing: machine.snapshot.phase)],
                sessionID: machine.snapshot.sessionID
            )
        }
        return started
    }

    func snapshot() -> DictationSnapshot { machine.snapshot }

    /// Privacy can tighten during a recording; provider/model routing remains
    /// the start-time snapshot. Broader settings apply only to the next session.
    func updatePrivacyPolicy(_ settings: AppSettings, revision: Int) {
        guard revision > newestPrivacyRevision else { return }
        newestPrivacyRevision = revision
        newestPrivacyPolicy = settings
        guard machine.snapshot.sessionID != nil, machine.snapshot.phase.isActive else { return }
        applyPrivacyRestrictions(settings)
        sensitivity = SensitivityGate(target: target, settings: activeSettings)
    }

    private func applyPrivacyRestrictions(_ settings: AppSettings) {
        activeSettings.historyEnabled = activeSettings.historyEnabled && settings.historyEnabled
        if !activeSettings.historyEnabled {
            privacyPermit?.disableHistory()
            persistenceTask?.cancel()
        }
        activeSettings.correctionLearningEnabled = activeSettings.correctionLearningEnabled && settings.correctionLearningEnabled
            && activeSettings.historyEnabled
        activeSettings.sensitiveAppProtectionEnabled = activeSettings.sensitiveAppProtectionEnabled || settings.sensitiveAppProtectionEnabled
        activeSettings.allowCloudFallback = activeSettings.allowCloudFallback && settings.allowCloudFallback
        if !activeSettings.allowCloudFallback {
            privacyPermit?.disableCloudFallback()
            if usingCloudFallback { privacyPermit?.revoke() }
        }
        activeSettings.allowSensitiveAppCloudReasoning = activeSettings.allowSensitiveAppCloudReasoning && settings.allowSensitiveAppCloudReasoning
    }

    private func checkPrivacy(sessionID: UUID) async -> Bool {
        guard machine.snapshot.sessionID == sessionID, machine.snapshot.phase.isActive,
              cancellingSessionID != sessionID, !Task.isCancelled, privacyPermit?.isValid != false else { return false }
        return true
    }

    private func privacyWasRevoked(sessionID: UUID) async {
        guard machine.snapshot.sessionID == sessionID, machine.snapshot.phase.isActive,
              cancellingSessionID != sessionID else { return }
        let endingProvider = provider
        provider = nil
        providerSessionID = nil
        frameTask?.cancel()
        frameContinuation?.finish()
        reasoningTask?.cancel()
        transcriptionTask?.cancel()
        insertionTask?.cancel()
        persistenceTask?.cancel()
        await endingProvider?.cancel()
        guard machine.snapshot.sessionID == sessionID else { return }
        await cancel()
        if machine.snapshot.sessionID == nil { await onFailure?(SessionPrivacyError.contextChanged) }
    }

    private func startAudioStreams(for sessionID: UUID) -> (AsyncStream<Void>.Continuation, AsyncStream<Float>.Continuation) {
        // Keep the meter independent of suspended network sends. Buffer at
        // most one visible window when conversion delivers frames in bursts.
        let (frames, frameContinuation) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let (levels, levelContinuation) = AsyncStream<Float>.makeStream(
            bufferingPolicy: .bufferingNewest(CapsuleLevelHistory.defaultCount)
        )
        let meterTask = Task { [weak self] in
            for await level in levels {
                guard !Task.isCancelled else { break }
                await self?.consume(level: level, sessionID: sessionID)
            }
        }
        frameContinuation.onTermination = { _ in
            levelContinuation.finish()
            meterTask.cancel()
        }
        frameTask?.cancel()
        self.frameContinuation?.finish()
        self.frameContinuation = frameContinuation
        frameTask = Task { [weak self] in
            for await _ in frames {
                await self?.forwardRetainedAudio(sessionID: sessionID)
            }
        }
        return (frameContinuation, levelContinuation)
    }

    private func forwardRetainedAudio(sessionID: UUID) async {
        guard machine.snapshot.sessionID == sessionID else { return }
        switch machine.snapshot.phase {
        case .preparing, .recording, .stopping: break
        default: return
        }
        let buffer = capture
        if buffer.overflowed {
            Task { await self.stopForMaximumDuration(sessionID) }
        }
        guard audioStreamingStarted, providerSessionID == sessionID, let provider else { return }
        do {
            while machine.snapshot.sessionID == sessionID, providerSessionID == sessionID, !Task.isCancelled {
                guard await checkPrivacy(sessionID: sessionID), !Task.isCancelled else { return }
                let chunk = buffer.chunk(at: sentByteCount)
                if chunk.isEmpty { break }
                let permit = privacyPermit
                let operation = Task {
                    guard permit?.isValid != false else { throw CancellationError() }
                    try await provider.send(pcm16: chunk)
                    return ""
                }
                _ = try await Self.reasoningWithTimeout(operation, timeout: .seconds(5))
                guard machine.snapshot.sessionID == sessionID, !Task.isCancelled else { return }
                #if DEBUG
                if sentByteCount == 0 { DictationTrace.mark("First audio sent", sessionID) }
                #endif
                sentByteCount += chunk.count
            }
        } catch {
            guard !Task.isCancelled else { return }
            await degradeOrFailAfterRealtimeError(
                error,
                sessionID: sessionID,
                context: "Realtime frame send failed"
            )
        }
    }

    // A1: AVAudioEngineConfigurationChange fired for the session's engine —
    // the input device disappeared or changed (Bluetooth drop, unplugged
    // mic) and the engine stopped delivering frames. Owner-driven tear-downs
    // remove the observer before touching the engine, so only a live capture
    // (preparing/recording) reaches the fail path here.
    private func handleAudioSessionInterruption(sessionID: UUID) async {
        guard machine.snapshot.sessionID == sessionID else { return }
        switch machine.snapshot.phase {
        case .preparing, .recording:
            captureInterrupted = true
            if capture.count > 0 {
                await stop()
            } else {
                await fail(AudioCaptureError.inputDeviceChanged, sessionID: sessionID)
            }
        default:
            break
        }
    }

    private func reportDroppedFrames(_ droppedFrames: Int, sessionID: UUID) async {
        guard machine.snapshot.sessionID == sessionID else { return }
        if droppedFrames > 0 { captureInterrupted = true }
        await logger.write(
            .warning,
            "Audio frames were dropped during capture",
            metadata: ["droppedFrames": String(droppedFrames)],
            sessionID: sessionID
        )
    }

    private func consume(level: Float, sessionID: UUID) async {
        guard isCurrent(sessionID, phase: .preparing) || isCurrent(sessionID, phase: .recording) else { return }
        guard (try? machine.updateAudioLevel(level, sessionID: sessionID)) != nil else { return }
        #if DEBUG
        if level > 0, !submittedFirstLevel {
            submittedFirstLevel = true
            DictationTrace.mark("First active level", sessionID)
        }
        #endif
        await capsule.updateAudioLevel(level, sessionID: sessionID)
    }

    // A2: both the frame-send catch and the realtime `.error` event used to
    // decide degrade-vs-fail on their own, and the send catch failed the
    // session unconditionally for realtime-only providers — even mid-stop with
    // an essentially complete partial — so fail() -> resetIfCurrent wiped the
    // captured PCM. Routing both through this single policy keeps them from
    // diverging again and gives the send path the same hasPartial/winding-down
    // guard the event path already had.
    private func degradeOrFailAfterRealtimeError(_ error: Error, sessionID: UUID, context: String) async {
        guard machine.snapshot.sessionID == sessionID, machine.snapshot.phase.isActive,
              cancellingSessionID != sessionID else { return }
        realtimeFailure = error
        let phase = machine.snapshot.phase
        let hasPartial = !machine.snapshot.partialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isWindingDown = phase == .stopping || phase == .finalizing || phase == .processing || phase == .inserting

        // Stop streaming into the broken task before deciding degrade-vs-fail,
        // for every provider: otherwise a batch-capable session keeps sending
        // frames into a dead socket every 20 ms for the rest of the recording.
        // During wind-down keep the provider so an in-flight finish() can still
        // resolve (it has a hard timeout, so this cannot wedge finalizing).
        if phase == .preparing || phase == .recording,
           providerSessionID == sessionID, let provider {
            self.provider = nil
            providerSessionID = nil
            await provider.cancel()
        }

        guard !providerHasBatchEndpoint(activeSettings.cloudTranscriptionProvider) else {
            // Batch-capable providers keep the retained PCM for the fallback.
            await logger.write(
                .warning,
                "\(context); retaining audio for batch fallback",
                metadata: ["error": error.localizedDescription],
                sessionID: sessionID
            )
            return
        }

        guard hasPartial || isWindingDown || activeSettings.allowLocalFallback || capture.count > 0 else {
            // No text yet and still early in the session: nothing to salvage,
            // so surface the failure immediately.
            await logger.write(
                .warning,
                context,
                metadata: ["error": error.localizedDescription],
                sessionID: sessionID
            )
            await fail(error, sessionID: sessionID)
            return
        }

        await logger.write(
            .warning,
            "\(context); retaining audio for recovery at stop",
            metadata: ["error": error.localizedDescription, "phase": phase.rawValue],
            sessionID: sessionID
        )
    }

    private func batchTranscribe(pcm16: Data, settings: AppSettings, sessionID: UUID,
                                 requiresCloudFallback: Bool = false) async throws -> String {
        guard await checkPrivacy(sessionID: sessionID) else { throw CancellationError() }
        if requiresCloudFallback, !activeSettings.allowCloudFallback { throw SessionPrivacyError.contextChanged }
        if requiresCloudFallback { usingCloudFallback = true }
        defer { if requiresCloudFallback, machine.snapshot.sessionID == sessionID { usingCloudFallback = false } }
        guard providerHasBatchEndpoint(settings.cloudTranscriptionProvider) else {
            throw BailianRealtimeError.protocolError("The selected provider only supports realtime transcription.")
        }
        let permit = privacyPermit
        let authorization = RequestAuthorization {
            requiresCloudFallback ? permit?.canUseCloudFallback != false : permit?.isValid != false
        }
        let configuration = try await makeBatchConfiguration(settings: settings, authorization: authorization)
        try Task.checkCancellation()
        guard await checkPrivacy(sessionID: sessionID) else { throw CancellationError() }
        let text = try await batchClient.transcribe(
            wavData: WAVEncoder.pcm16Mono(pcm16), configuration: configuration
        )
        guard machine.snapshot.sessionID == sessionID else { throw CancellationError() }
        return text
    }

    private func makeBatchConfiguration(settings: AppSettings, authorization: RequestAuthorization) async throws -> BatchTranscriptionConfiguration {
        try authorization.check()
        let account: CredentialAccount
        switch settings.cloudTranscriptionProvider {
        case "mistral": account = .mistral
        case "openrouter": account = .openRouter
        case "groq": account = .groq
        case "deepgram": account = .deepgram
        case "soniox": account = .soniox
        case "assemblyai": account = .assemblyAI
        case "bailian": account = .bailian
        case "custom": account = .customTranscription
        default: account = .openAI
        }
        guard let key = try await keychain.read(account), !key.isEmpty else {
            throw BailianRealtimeError.protocolError("The selected transcription API key is missing.")
        }
        try authorization.check()
        let endpoint = try batchEndpoint(settings)
        var configuration = BatchTranscriptionConfiguration(
            provider: settings.cloudTranscriptionProvider,
            endpoint: endpoint,
            apiKey: key,
            model: settings.cloudTranscriptionModel,
            language: settings.preferredLanguage == "auto" ? nil : settings.preferredLanguage,
            prompt: settings.terminologyProfile.preferredTerms.joined(separator: ", ")
        )
        // Preferred terms reach every provider's hot-word mechanism:
        // Bailian's inline vocabulary (realtime and HTTP fallback), Soniox's
        // structured context, and Mistral's context_bias. Each client picks
        // the field that carries them.
        configuration.preferredTerms = settings.terminologyProfile.preferredTerms
        configuration.requestAuthorization = authorization
        if settings.cloudTranscriptionProvider == "mistral" {
            configuration.authorizationHeader = "x-api-key"
            configuration.authorizationPrefix = ""
        }
        return configuration
    }

    private func batchEndpoint(_ settings: AppSettings) throws -> URL {
        let value: String
        switch settings.cloudTranscriptionProvider {
        case "bailian": value = BatchTranscriptionClient.bailianEndpoint.absoluteString
        case "deepgram": value = "https://api.deepgram.com/v1/listen"
        case "assemblyai": value = "https://api.assemblyai.com/v2/transcript"
        case "soniox": value = "https://api.soniox.com/v1/transcriptions"
        default: value = batchBaseURL(settings).trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/audio/transcriptions"
        }
        return try AppSettings.validatedServiceURL(value)
    }

    private func transcribeRecordedAudio(
        pcm16: Data,
        settings: AppSettings,
        sessionID: UUID
    ) async throws -> String {
        guard await checkPrivacy(sessionID: sessionID) else { throw CancellationError() }
        if settings.useLocalTranscription {
            do {
                return try await localRuntime.transcribe(
                    pcm16: pcm16,
                    settings: settings,
                    prompt: terminologyPrompt(settings)
                )
            } catch {
                await logger.write(
                    .warning,
                    "Local transcription failed",
                    metadata: ["error": error.localizedDescription],
                    sessionID: sessionID
                )
                try Task.checkCancellation()
                guard await checkPrivacy(sessionID: sessionID) else { throw CancellationError() }
                guard settings.allowCloudFallback, activeSettings.allowCloudFallback else { throw error }
                return try await batchTranscribe(pcm16: pcm16, settings: settings, sessionID: sessionID, requiresCloudFallback: true)
            }
        }

        do {
            return try await batchTranscribe(pcm16: pcm16, settings: settings, sessionID: sessionID)
        } catch {
            try Task.checkCancellation()
            guard await checkPrivacy(sessionID: sessionID) else { throw CancellationError() }
            guard settings.allowLocalFallback else { throw error }
            await logger.write(
                .warning,
                "Cloud transcription failed; trying local Whisper fallback",
                metadata: ["error": error.localizedDescription],
                sessionID: sessionID
            )
            var fallback = settings
            fallback.useLocalTranscription = true
            fallback.localTranscriptionProvider = .whisper
            fallback.whisperModel = settings.fallbackWhisperModel
            return try await localRuntime.transcribe(
                pcm16: pcm16,
                settings: fallback,
                prompt: terminologyPrompt(settings)
            )
        }
    }

    private func terminologyPrompt(_ settings: AppSettings) -> String? {
        let terms = settings.terminologyProfile.preferredTerms
        return terms.isEmpty ? nil : terms.joined(separator: ", ")
    }

    private func batchBaseURL(_ settings: AppSettings) -> String {
        switch settings.cloudTranscriptionProvider {
        case "groq": "https://api.groq.com/openai/v1"
        case "mistral": "https://api.mistral.ai/v1"
        case "openrouter": "https://openrouter.ai/api/v1"
        case "custom": settings.cloudTranscriptionBaseURL
        default: "https://api.openai.com/v1"
        }
    }

    private func realtimeProvider(
        for settings: AppSettings
    ) -> (provider: any RealtimeTranscriptionProvider, account: CredentialAccount, defaultModel: String)? {
        let selected: (provider: any RealtimeTranscriptionProvider, account: CredentialAccount, defaultModel: String)?
        switch settings.cloudTranscriptionProvider {
        case "bailian":
            selected = (BailianRealtimeProvider(), .bailian, BailianRealtimeProvider.defaultModel)
        case "volcengine":
            selected = (VolcengineRealtimeProvider(), .volcengine, VolcengineRealtimeProvider.model)
        case "deepgram" where settings.deepgramStreamingEnabled:
            selected = (DeepgramRealtimeProvider(), .deepgram, "nova-3")
        case "soniox" where settings.sonioxRealtimeEnabled:
            selected = (SonioxRealtimeProvider(), .soniox, "stt-rt-v5")
        case "assemblyai" where settings.assemblyAIStreaming:
            selected = (AssemblyAIRealtimeProvider(), .assemblyAI, "universal-3-6-pro")
        default:
            selected = nil
        }
        guard let selected else { return nil }
        if let realtimeProviderOverride {
            return (realtimeProviderOverride, selected.account, selected.defaultModel)
        }
        return selected
    }

    private func realtimeConfiguration(
        settings: AppSettings,
        apiKey: String,
        defaultModel: String = BailianRealtimeProvider.defaultModel
    ) -> RealtimeTranscriptionConfiguration {
        let permit = privacyPermit
        return RealtimeTranscriptionConfiguration(
            apiKey: apiKey,
            model: Self.realtimeModel(
                provider: settings.cloudTranscriptionProvider,
                configured: settings.cloudTranscriptionModel,
                fallback: defaultModel
            ),
            language: settings.preferredLanguage,
            preferredTerms: settings.terminologyProfile.preferredTerms,
            requestAuthorization: RequestAuthorization { permit?.isValid != false }
        )
    }

    static func realtimeModel(provider: String, configured: String, fallback: String) -> String {
        let value = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        switch provider {
        case "bailian": return BailianASRModel(rawValue: value)?.rawValue ?? fallback
        case "volcengine": return VolcengineRealtimeProvider.model
        case "soniox": return value.hasPrefix("stt-rt-") ? value : fallback
        case "assemblyai": return value.hasPrefix("universal-") ? value : fallback
        default: return value.isEmpty ? fallback : value
        }
    }

    private func bailianMetadata(
        _ configuration: RealtimeTranscriptionConfiguration
    ) -> [String: String] {
        let strategy: String
        if configuration.preferredTerms.isEmpty {
            strategy = "none"
        } else {
            strategy = configuration.model == BailianASRModel.funASR.rawValue
                ? "precompiled"
                : "inline"
        }
        return [
            "provider": "bailian",
            "model": configuration.model,
            "hotwordStrategy": strategy,
            "hotwordCount": String(configuration.preferredTerms.count),
        ]
    }

    // Join the parallel pause first: resuming before pauseIfPlaying set its
    // "paused by us" flag would no-op and leave the user's media stuck paused.
    // The MediaRemote adapter can take seconds. Run it in parallel with
    // microphone startup and keep its task for the matching resume.
    private func pauseMedia(for sessionID: UUID) {
        mediaPauseTask = Task { [mediaPlayback, logger] in
            if !(await mediaPlayback.pauseIfPlaying()) {
                await logger.write(.debug, "No active media session was paused", sessionID: sessionID)
            }
        }
    }

    private func resumePausedMedia() async {
        if let task = mediaPauseTask {
            mediaPauseTask = nil
            await task.value
        }
        await mediaPlayback.resumeIfPaused()
    }

    private func fail(_ error: Error, sessionID: UUID) async {
        guard machine.snapshot.sessionID == sessionID, machine.snapshot.phase.isActive else { return }
        maximumDurationTask?.cancel()
        maximumDurationTask = nil
        preparingWatchdogTask?.cancel()
        preparingWatchdogTask = nil
        reasoningTask?.cancel()
        reasoningTask = nil
        transcriptionTask?.cancel()
        transcriptionTask = nil
        insertionTask?.cancel()
        insertionTask = nil
        stopWatchdogTask?.cancel()
        stopWatchdogTask = nil
        // Lock the state machine first: the awaits below allow other queued
        // actor calls (stop, max-duration) to interleave, and once audio/media
        // were already torn down there is no way to hand the session back.
        do {
            let message = AppLocalization.error(error, language: activeSettings.uiLanguage)
            guard machine.snapshot.sessionID == sessionID, cancellingSessionID != sessionID else { return }
            try machine.fail(message, sessionID: sessionID)
        } catch {
            return
        }
        if (error as? DictationSessionError) == .finalizeTimedOut, let recoverableText {
            _ = try? await persistIfAllowed(text: recoverableText, rawText: recoverableText, completion: "partial")
        }
        await onFailure?(error)
        guard machine.snapshot.sessionID == sessionID else { return }
        await publish()
        guard machine.snapshot.sessionID == sessionID else { return }
        await stopAudioCapture()
        guard machine.snapshot.sessionID == sessionID else { return }
        await resumePausedMedia()
        guard machine.snapshot.sessionID == sessionID else { return }
        if providerSessionID == sessionID { await provider?.cancel() }
        await Self.logFailEntry(error, logger: logger, sessionID: sessionID)
        await logger.write(
            .error,
            "Dictation session failed",
            metadata: ["error": error.localizedDescription],
            sessionID: sessionID
        )
        try? await Task.sleep(for: .seconds(2.4))
        await resetIfCurrent(sessionID)
    }

    private func resetIfCurrent(_ sessionID: UUID) async {
        guard machine.snapshot.sessionID == sessionID else { return }
        retireSession()
        await publish()
        // A new session may already be on screen (error-display overlap);
        // never hide its capsule from the stale reset.
        await capsule.hideIfIdle()
    }

    private func retireSession() {
        privacyPermit?.invalidate()
        privacyPermit = nil
        stopWatchdogTask?.cancel()
        stopWatchdogTask = nil
        insertionDeadlineSessionID = nil
        insertionTask?.cancel()
        insertionTask = nil
        maximumDurationTask?.cancel()
        maximumDurationTask = nil
        preparingWatchdogTask?.cancel()
        preparingWatchdogTask = nil
        frameTask?.cancel()
        frameTask = nil
        frameContinuation?.finish()
        frameContinuation = nil
        // F2: fail() can be running ON the event consumer task; awaiting its
        // drain here self-deadlocked and wedged the session in .failed.
        terminateProviderEventStream()
        reasoningTask?.cancel()
        reasoningTask = nil
        provider = nil
        providerSessionID = nil
        target = nil
        sensitivity = .inactive
        capture.discard()
        recoverableText = nil
        persistenceTask = nil
        machine.reset()
    }

    private func isCurrent(_ sessionID: UUID, phase: DictationPhase) -> Bool {
        machine.snapshot.sessionID == sessionID && machine.snapshot.phase == phase
            && cancellingSessionID != sessionID && !Task.isCancelled && privacyPermit?.isValid != false
    }

    private func stopAudioCapture() async {
        let audio = audio
        let capture = capture
        let stop = Task { await audio.stop() }
        if !(await Self.awaitDrainWithTimeout(frame: stop, event: nil, timeout: .seconds(2))) {
            capture.markIncomplete()
        }
    }

    private func armMaximumDuration(for sessionID: UUID) {
        maximumDurationTask?.cancel()
        maximumDurationTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30 * 60))
            guard !Task.isCancelled, let self else { return }
            await self.stopForMaximumDuration(sessionID)
        }
    }

    private func armPreparingWatchdog(for sessionID: UUID) {
        preparingWatchdogTask?.cancel()
        preparingWatchdogTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self else { return }
            await self.failPreparingTimeout(sessionID)
        }
    }

    private func failPreparingTimeout(_ sessionID: UUID) async {
        guard isCurrent(sessionID, phase: .preparing) else { return }
        await fail(DictationSessionError.preparingTimedOut, sessionID: sessionID)
    }

    private final class ClaimGate: @unchecked Sendable {
        private var claimed = false
        private let lock = NSLock()

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }

    // finish() can hang forever when the socket is half-dead (send never
    // completes and ignores cancellation), which would wedge this actor and
    // freeze the capsule in finalizing. Race it against a deadline and abandon
    // the loser; a timeout falls into the existing partial/batch fallback.
    nonisolated static func finishWithTimeout(
        _ provider: any RealtimeTranscriptionProvider,
        timeout: Duration = .seconds(8)
    ) async throws -> String {
        let operation = Task { try await provider.finish() }
        return try await reasoningWithTimeout(operation, timeout: timeout)
    }

    private func stopForMaximumDuration(_ sessionID: UUID) async {
        guard isCurrent(sessionID, phase: .recording) else { return }
        await logger.write(
            .warning,
            DictationSessionError.maximumDurationReached.localizedDescription,
            sessionID: sessionID
        )
        guard isCurrent(sessionID, phase: .recording) else { return }
        await stop()
    }

    private func publish(show: Bool = false, copyNotice: String? = nil) async {
        let snapshot = machine.snapshot
        // Keep both UI consumers in the same main-actor turn. A hotkey
        // reacting to completion may already be starting the next session.
        await MainActor.run {
            if let copyNotice {
                capsule.flashStatus(localizedKey: copyNotice, duration: .seconds(1.9), sessionID: snapshot.sessionID)
            }
            onSnapshot(snapshot)
            if show { capsule.show(snapshot) } else { capsule.update(snapshot) }
        }
    }
}

// MARK: - Empty-transcript degradation ladder (P1-2)

private extension DictationCoordinator {
    // A provider capability, not a fallback policy: volcengine exposes no
    // batch/HTTP transcription endpoint, so a failed or empty stream cannot
    // be re-uploaded to the same vendor. Bailian's qwen-audio-3.1-asr-flash
    // HTTP endpoint re-uploads the retained audio (with the same inline hot
    // words) up to ~4 minutes of 16 kHz mono WAV, guarded in the client.
    // Callers that mean "no fallback at all" must additionally consult the
    // user's settings — conflating the two is what made allowLocalFallback
    // inert and lost the user's speech.
    func providerHasBatchEndpoint(_ provider: String) -> Bool {
        provider != "volcengine"
    }

    // The realtime transcript came back empty, or finalizing it failed. This
    // used to throw noSpeech / rethrow the provider error for realtime-only
    // providers before transcribeRecordedAudio was ever reached, discarding the
    // retained PCM even with local fallback enabled and a model installed. Both
    // triggers converge here so they cannot drift apart again. Returns nil when
    // the session was superseded mid-recovery, so stop() bails out as it did
    // inline.
    func recoverEmptyRealtimeTranscript(
        pcm16: Data,
        capturedByteCount: Int,
        realtimeError: Error?,
        sessionID: UUID
    ) async throws -> String? {
        guard capturedByteCount > 0 else { throw AudioCaptureError.noAudioFrames }
        // Uploading an all-silence capture wastes a round-trip and can
        // hallucinate text; the gate already knows nothing was said.
        guard speechGate.speechDetectedEver else { throw DictationSessionError.noSpeech }
        // Speech was said but no text came back, so anything still reachable
        // beats dropping the audio. With nothing reachable, surface the realtime
        // failure that got us here — reporting noSpeech for a broken stream
        // would blame the user for the provider's error.
        guard let settings = await fallbackTranscriptionSettings(sessionID: sessionID) else {
            throw realtimeError ?? DictationSessionError.noSpeech
        }
        guard isCurrent(sessionID, phase: .finalizing) else { return nil }
        let operation = Task { try await self.transcribeRecordedAudio(pcm16: pcm16, settings: settings, sessionID: sessionID) }
        let bounded = Task { try await Self.reasoningWithTimeout(operation, timeout: .seconds(90)) }
        transcriptionTask = bounded
        defer { if machine.snapshot.sessionID == sessionID { transcriptionTask = nil } }
        return try await bounded.value
    }

    // Picks the surviving route for the retained audio: the provider's own
    // batch endpoint where it has one (unchanged behavior), otherwise the local
    // model when the user enabled local fallback and it is actually installed.
    func fallbackTranscriptionSettings(sessionID: UUID) async -> AppSettings? {
        if activeSettings.useLocalTranscription || providerHasBatchEndpoint(activeSettings.cloudTranscriptionProvider) {
            return activeSettings
        }
        guard activeSettings.allowLocalFallback else { return nil }
        let model = activeSettings.fallbackWhisperModel
        let status = await localRuntime.status(provider: .whisper, model: model)
        guard status.runtimeAvailable, status.modelAvailable else { return nil }
        await logger.write(
            .warning,
            "Realtime transcript was empty; falling back to local transcription",
            metadata: ["model": model],
            sessionID: sessionID
        )
        var fallback = activeSettings
        fallback.useLocalTranscription = true
        fallback.localTranscriptionProvider = .whisper
        fallback.whisperModel = model
        // No batch endpoint to escalate to: keep a local failure from bouncing
        // into batchTranscribe, which would only replace the real error with
        // "the selected provider only supports realtime transcription".
        fallback.allowCloudFallback = false
        return fallback
    }
}

// MARK: - Provider event stream (P2-1)

private extension DictationCoordinator {
    // Moved out of the actor body so SwiftLint's type_body_length rule keeps
    // its 800-line envelope intact. Semantics are unchanged from the pre-fix
    // implementation apart from the DEBUG-only delay seam.
    func handle(event: RealtimeTranscriptionEvent, sessionID: UUID) async {
        #if DEBUG
        if let delay = testEventHandleDelay?(event) {
            try? await Task.sleep(for: delay)
        }
        #endif
        guard machine.snapshot.sessionID == sessionID, !Task.isCancelled, privacyPermit?.isValid != false,
              cancellingSessionID != sessionID else { return }
        switch event {
        case .partial(let stable, let active):
            try? machine.updatePartial(stable + active, sessionID: sessionID)
            await publish()
        case .final(let text), .sessionFinished(let text):
            try? machine.updatePartial(text, sessionID: sessionID)
            await publish()
        case .speechStarted:
            break
        case .error(let message):
            await degradeOrFailAfterRealtimeError(
                BailianRealtimeError.protocolError(message),
                sessionID: sessionID,
                context: "Realtime provider error"
            )
        }
    }

    // Creates the per-session AsyncStream and spawns the single consumer
    // Task. Returns the @Sendable closure that yields events into the
    // continuation so start() can hand it straight to provider.connect.
    func armProviderEventStream(
        sessionID: UUID
    ) -> @Sendable (RealtimeTranscriptionEvent) -> Void {
        let (events, continuation) = AsyncStream<RealtimeTranscriptionEvent>.makeStream(
            bufferingPolicy: .unbounded
        )
        providerEventTask?.cancel()
        providerEventContinuation?.finish()
        providerEventContinuation = continuation
        providerEventTask = Task { [weak self] in
            for await event in events {
                await self?.handle(event: event, sessionID: sessionID)
            }
        }
        return { event in continuation.yield(event) }
    }

    // F2: termination-path (fail/cancel/reset/shutdown) event-stream
    // teardown. Unlike the bounded drain in stop(), this never awaits the
    // consumer task: fail() itself can be executing ON that task
    // (.error → degradeOrFailAfterRealtimeError → fail), and awaiting its
    // .value would be a self-deadlock. Synchronous finish + cancel + release
    // only; events already inside handle() still run, guarded by their own
    // session/phase checks. Normal stop keeps runBoundedStopDrain.
    func terminateProviderEventStream() {
        providerEventContinuation?.finish()
        providerEventContinuation = nil
        providerEventTask?.cancel()
        providerEventTask = nil
    }
}

// MARK: - Stop drain watchdog (P2-2)

private extension DictationCoordinator {
    // Extracts the stop() drain block into an actor method so the
    // `if !drainedCleanly` branch does not inflate stop()'s cyclomatic
    // complexity beyond its pre-fix count. Captures the pending consumer
    // Tasks into local `let`s so the actor stops referencing them while
    // the racer inside awaitDrainWithTimeout still holds them, then logs
    // a single warning when the watchdog fires. The finish() bookkeeping
    // for the two continuations stays inline in stop() next to its
    // P2-1 comment.
    func runBoundedStopDrain(sessionID: UUID) async {
        let pendingFrameTask = frameTask
        let pendingEventTask = providerEventTask
        frameTask = nil
        providerEventTask = nil
        let drainedCleanly = await Self.awaitDrainWithTimeout(
            frame: pendingFrameTask,
            event: pendingEventTask
        )
        if !drainedCleanly {
            guard machine.snapshot.sessionID == sessionID else { return }
            realtimeFailure = DictationSessionError.finalizeTimedOut
            await logger.write(
                .warning,
                "Stop drain watchdog fired; finalizing with the retained PCM and partial",
                sessionID: sessionID
            )
        }
    }

    // Bounded variant of `await frameTask?.value` + `await
    // providerEventTask?.value`. Pre-fix stop() awaited each drain
    // unbounded, so a hung audio engine that never released the frame
    // continuation or a dead provider socket whose event stream never
    // finished parked the session in .stopping forever with no user
    // recourse except Escape. Race the combined drain against a watchdog
    // via the same claim-gate shape as finishWithTimeout so the
    // continuation resumes on the first winner even when the loser Task
    // ignores cancellation (a `withTaskGroup` variant would still block
    // on the group's implicit join in that case). Cancelling the frame
    // and event consumer Tasks on timeout is best-effort: AsyncStream
    // `for await` exits on cancellation, but a stuck downstream await
    // (e.g. provider.send parked on a dead socket) won't unblock — the
    // point of the helper is to unwedge stop(), not to force the leak
    // task to unwind. Lives in this extension so SwiftLint's
    // type_body_length rule keeps the actor body under 800 lines, same
    // as the P2-1 helpers above.
    nonisolated static func awaitDrainWithTimeout(
        frame frameTask: Task<Void, Never>?,
        event eventTask: Task<Void, Never>?,
        timeout: Duration = .seconds(3)
    ) async -> Bool {
        let gate = ClaimGate()
        return await withCheckedContinuation { continuation in
            let drainTask = Task {
                await frameTask?.value
                await eventTask?.value
                if gate.claim() { continuation.resume(returning: true) }
            }
            Task {
                try? await Task.sleep(for: timeout)
                if gate.claim() {
                    frameTask?.cancel()
                    eventTask?.cancel()
                    drainTask.cancel()
                    continuation.resume(returning: false)
                }
            }
        }
    }
}

#if DEBUG
extension DictationCoordinator {
    func setTestStopTimeout(_ timeout: Duration) { stopTimeout = timeout }
    func setTestStopDeadlineSleep(_ sleep: (@Sendable (Duration) async throws -> Void)?) {
        testStopDeadlineSleep = sleep
    }
    func hasPendingPersistenceForTesting() -> Bool { persistenceTask != nil }
    func privacyPermitForTesting() -> SessionPrivacyPermit? { privacyPermit }

    // Test seam for DictationCoordinatorTests.testProviderEventsProcessInOrder.
    // Kept in a non-private extension so `@testable import` can reach it while
    // `testEventHandleDelay` itself stays `private` on the actor body.
    func setTestEventHandleDelay(
        _ delay: (@Sendable (RealtimeTranscriptionEvent) -> Duration?)?
    ) {
        testEventHandleDelay = delay
    }
}
#endif
