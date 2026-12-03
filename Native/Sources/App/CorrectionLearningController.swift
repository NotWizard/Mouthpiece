import AppKit
import Foundation

@MainActor
final class CorrectionLearningController: ObservableObject {
    @Published private(set) var samples: [CorrectionSample] = []
    @Published private(set) var terms: [LearnedTerm] = []
    @Published private(set) var isAnalyzing = false
    @Published private(set) var errorMessage: String?
    private enum Failure {
        case error(Error)
        case key(String)
    }
    private var failure: Failure? {
        didSet { refreshErrorMessage() }
    }
    @Published private(set) var captureStatus = "learning.capture.idle"
    @Published private(set) var lastAnalysis: Date?
    @Published private(set) var summary = CorrectionLearningSummary()
    @Published private(set) var nextEligibleAt: Date?
    @Published private(set) var automaticRetryPaused = false
    @Published private(set) var hasMoreTerms = false
    var onDictionaryChanged: (@MainActor ([String]) -> Void)?
    @Published var manualRecord: TranscriptionRecord?
    @Published var evidenceSample: CorrectionSample?
    var manualText = ""
    var isDictating = false {
        didSet { if isDictating && !oldValue { trackingTask?.cancel() } }
    }
    var settings = AppSettings() {
        didSet {
            if oldValue.uiLanguage != settings.uiLanguage { refreshErrorMessage() }
            let exclusions = CorrectionSample.normalizedExcludedApplications(settings.correctionExcludedApplications)
            let previousExclusions = CorrectionSample.normalizedExcludedApplications(oldValue.correctionExcludedApplications)
            let addedExclusions = !Set(exclusions).subtracting(previousExclusions).isEmpty
            if exclusions != previousExclusions { refreshRevision += 1 }
            let privacyChanged = (oldValue.correctionLearningEnabled && !settings.correctionLearningEnabled)
                || (oldValue.historyEnabled && !settings.historyEnabled) || addedExclusions
            if privacyChanged {
                generation += 1
                trackingTask?.cancel()
                captureStatus = addedExclusions ? "learning.capture.privacyChanged" : "learning.capture.idle"
                if addedExclusions { lastRecord = nil; lastTarget = nil }
                let previous = trackingTask
                Task { [weak self] in
                    await previous?.value
                    await self?.refresh()
                }
            } else if exclusions != previousExclusions {
                Task { [weak self] in await self?.refresh() }
            }
            if oldValue.useReasoningModel != settings.useReasoningModel
                || LearningRetryPolicy.configurationKey(oldValue) != LearningRetryPolicy.configurationKey(settings) {
                analysisConfigurationChanged()
            } else if privacyChanged {
                cancelAnalysis(restoringUnsubmitted: true)
            }
        }
    }

    typealias Extract = @Sendable ([CorrectionSample], [String], AppSettings, LearningAnalysisPermit) async throws -> [LearnedTerm]
    typealias SnapshotReader = @Sendable (TextInsertionTarget, Bool) async -> CorrectionTextSnapshot?
    private let snapshotReader: SnapshotReader
    private let now: @Sendable () -> Date
    private var history: HistoryRepository?
    private var extract: Extract?
    private var timerTask: Task<Void, Never>?
    private var trackingTask: Task<Void, Never>?
    private var trackingRecordID: Int64?
    private var captureFinalizationTask: Task<Void, Error>?
    private var analysisTask: Task<Void, Never>?
    private var analysisTaskID: UUID?
    private var analysisRevision = 0
    private var analysisPermit: LearningAnalysisPermit?
    private var retryState: LearningRetryState?
    private var retryResetTask: Task<Void, Never>?
    private var retryResetPermit: LearningAnalysisPermit?
    private struct ReservedAttempt {
        let previous: LearningRetryState?
        let epoch: UUID
        let permit: LearningAnalysisPermit
    }
    private var reservedAttempt: ReservedAttempt?
    private var generation = 0
    private var lastRecord: TranscriptionRecord?
    private var lastTarget: TextInsertionTarget?
    private var isStopped = false
    private var termPageSize = 200
    private var termFilter: String?
    private var refreshRevision = 0

    #if DEBUG
    func waitForAnalysis() async { await analysisTask?.value; await retryResetTask?.value }
    func waitForTracking() async { await trackingTask?.value }
    #endif

    init(now: @escaping @Sendable () -> Date = { Date() }, snapshotReader: @escaping SnapshotReader = { target, selectedOnly in
        await TextInsertionService.correctionSnapshot(for: target, selectedOnly: selectedOnly)
    }) {
        self.snapshotReader = snapshotReader
        self.now = now
    }

    private func refreshErrorMessage() {
        switch failure {
        case .error(let error): errorMessage = AppLocalization.error(error, language: settings.uiLanguage)
        case .key(let key): errorMessage = AppLocalization.string(key, language: settings.uiLanguage)
        case nil: errorMessage = nil
        }
    }

    func configure(history: HistoryRepository, extract: @escaping Extract) async throws {
        isStopped = false
        self.history = history
        self.extract = extract
        do { try await history.recoverCorrectionSessions() }
        catch {
            isStopped = true
            failure = .error(error)
            throw error
        }
        do { setRetryState(try await history.learningRetryState()) }
        catch {
            automaticRetryPaused = true
            failure = .error(error)
        }
        await refresh()
        startTimer()
    }

    #if DEBUG
    func configure(history: HistoryRepository,
                   extract: @escaping @Sendable ([CorrectionSample], [String], AppSettings) async throws -> [LearnedTerm]) async throws {
        try await configure(history: history) { samples, excluded, settings, _ in
            try await extract(samples, excluded, settings)
        }
    }
    #endif

    private func startTimer() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { break }
                self?.analyze()
            }
        }
    }

    func refresh() async {
        guard let history else { return }
        refreshRevision += 1
        let revision = refreshRevision
        let filter = termFilter
        let pageSize = termPageSize
        let exclusions = settings.correctionExcludedApplications
        do {
            let currentSamples = try await history.correctionSamples(limit: 100)
            let page = try await history.learnedTerms(status: filter, limit: pageSize + 1)
            let currentSummary = try await history.correctionSummary(excludedApplications: exclusions)
            guard revision == refreshRevision else { return }
            samples = currentSamples
            terms = Array(page.prefix(pageSize))
            hasMoreTerms = page.count > pageSize
            summary = currentSummary
            nextEligibleAt = retryState?.nextEligibleAt
            if nextEligibleAt == nil, !automaticRetryPaused, settings.correctionLearningSchedule == "daily" {
                nextEligibleAt = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: .now))
            }
        } catch is CancellationError {
            // Ending capture or clearing learning cancels its refresh too;
            // cooperative database cancellation is not a user-facing failure.
            return
        } catch {
            if revision == refreshRevision { failure = .error(error) }
        }
    }

    func setTermFilter(_ status: String) async {
        guard termFilter != status else { return }
        termFilter = status
        termPageSize = 200
        await refresh()
    }

    func loadMoreTerms() async {
        termPageSize += 200
        await refresh()
    }

    func receive(_ record: TranscriptionRecord, target: TextInsertionTarget?, before: CorrectionTextSnapshot?) {
        guard !isStopped, settings.correctionLearningEnabled, settings.historyEnabled,
              record.completion == "complete", let history else { return }
        if let target, settings.correctionExcludedApplications.contains(where: {
            $0.caseInsensitiveCompare(target.bundleIdentifier ?? "") == .orderedSame
                || $0.caseInsensitiveCompare(target.applicationName) == .orderedSame
        }) {
            captureStatus = "learning.capture.excluded"
            return
        }
        lastRecord = record
        lastTarget = target
        let previous = trackingTask
        previous?.cancel()
        let epoch = generation
        trackingRecordID = record.id
        trackingTask = Task { [weak self] in
            await previous?.value
            guard let self, epoch == self.generation, !Task.isCancelled else { return }
            let storageEpoch = await history.correctionEpoch()
            guard epoch == self.generation, !Task.isCancelled else { return }
            defer { if self.trackingRecordID == record.id { self.trackingRecordID = nil } }
            var sample = CorrectionSample(id: record.id, original: record.text, timestamp: record.timestamp,
                                          application: target?.applicationName ?? "")
            sample.applicationBundleIdentifier = target?.bundleIdentifier
            sample.observation = LearningObservation(startedAt: .now)
            var finalObservation: LearningObservation?
            guard sample.original.utf16.count <= 16_000 else {
                self.captureStatus = "learning.capture.unavailable"
                return
            }
            do {
                sample.ready = before == nil
                sample.captureOutcome = before == nil ? "unavailable" : "tracking"
                try await history.saveCorrectionSample(sample, expectedEpoch: storageEpoch)
                await self.refresh()
                guard epoch == self.generation, !Task.isCancelled else { throw CancellationError() }
                if let before, let target {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard epoch == self.generation, !Task.isCancelled else { throw CancellationError() }
                    let after = await self.snapshotReader(target, false)
                    guard epoch == self.generation, !Task.isCancelled else { throw CancellationError() }
                    if !before.hasMarkedText, let after, !after.hasMarkedText,
                       CFEqual(before.element, after.element),
                       let anchor = CorrectionAnchor(before: before.text, selection: before.selection,
                                                     inserted: record.text, after: after.text) {
                        self.captureStatus = "learning.capture.tracking"
                        let observation = await CorrectionObservation.start(element: before.element, pid: target.processIdentifier)
                        defer { observation?.stop() }
                        let deadline = Date().addingTimeInterval(90)
                        var observed = record.text
                        var changedAt = Date()
                        while !Task.isCancelled, Date() < deadline, epoch == self.generation {
                            if let observation { await observation.waitForChange() }
                            else { do { try await Task.sleep(for: .milliseconds(750)) } catch { break } }
                            guard !Task.isCancelled,
                                  let current = await self.snapshotReader(target, false),
                                  epoch == self.generation, !Task.isCancelled,
                                  CFEqual(before.element, current.element),
                                  let corrected = anchor.correctedText(in: current.text) else {
                                sample.captureOutcome = "changed"
                                finalObservation = nil
                                break
                            }
                            let observedAt = Date()
                            if current.hasMarkedText {
                                sample.corrected = nil
                                finalObservation = nil
                                sample.captureOutcome = "composing"
                                sample.revision = UUID()
                                try await history.saveCorrectionSample(sample, expectedEpoch: storageEpoch)
                                break
                            }
                            finalObservation = nil
                            if corrected != observed {
                                observed = corrected
                                changedAt = observedAt
                                // A new edit (including Undo) invalidates the previous stable correction.
                                // Do not retain it if the user leaves before the new text settles.
                                if sample.corrected != nil {
                                    sample.corrected = nil
                                    sample.revision = UUID()
                                    try await history.saveCorrectionSample(sample, expectedEpoch: storageEpoch)
                                }
                            } else if observedAt.timeIntervalSince(changedAt) >= 2,
                                      sample.corrected != (corrected == sample.original ? nil : corrected) {
                                sample.corrected = corrected == sample.original ? nil : corrected
                                sample.revision = UUID()
                                try await history.saveCorrectionSample(sample, expectedEpoch: storageEpoch)
                                await self.refresh()
                            }
                            if observedAt.timeIntervalSince(changedAt) >= 2,
                               sample.corrected == (corrected == sample.original ? nil : corrected) {
                                finalObservation = LearningObservation(startedAt: sample.observation?.startedAt ?? record.timestamp,
                                                                       endedAt: observedAt, complete: true)
                            }
                        }
                        if sample.captureOutcome == "tracking" {
                            sample.captureOutcome = Date() >= deadline ? "expired" : "finished"
                        }
                        if epoch == self.generation, !Task.isCancelled {
                            self.captureStatus = "learning.capture.\(sample.captureOutcome ?? "finished")"
                        }
                    } else {
                        let outcome = before.hasMarkedText ? "composing" : "unavailable"
                        sample.captureOutcome = outcome
                        self.captureStatus = "learning.capture.\(outcome)"
                    }
                } else { self.captureStatus = "learning.capture.unavailable" }
            } catch {
                if epoch == self.generation, !Task.isCancelled, !(error is CancellationError) {
                    self.failure = .error(error)
                }
                sample.captureOutcome = "interrupted"
                finalObservation = nil
            }
            // Cancellation must not import the observer's last, possibly unsettled
            // text. Finish only the stable row already persisted by this capture.
            let outcome = epoch == self.generation ? (sample.captureOutcome ?? "finished") : "interrupted"
            await self.finishCapture(record.id, storageEpoch: storageEpoch,
                                     outcome: outcome == "tracking" ? "finished" : outcome, history: history,
                                     finalObservation: !Task.isCancelled && outcome == "expired" ? finalObservation : nil,
                                     expectedRevision: sample.revision)
            guard epoch == self.generation else { return }
            await self.refresh()
            // Stopping an observer never starts a new cloud batch.
            if !Task.isCancelled { self.analyze() }
        }
    }

    private func finishCapture(_ recordID: Int64, storageEpoch: UUID, outcome: String,
                               history: HistoryRepository, finalObservation: LearningObservation? = nil,
                               expectedRevision: UUID? = nil) async {
        // The bounded wrapper is independent of the cancelled observer. Retaining
        // its handle lets explicit data clearing revoke a queued database update.
        let operation = Task { try await history.finishCorrectionCapture(id: recordID,
                                                                          expectedEpoch: storageEpoch, outcome: outcome,
                                                                          finalObservation: finalObservation,
                                                                          expectedRevision: expectedRevision) }
        let finalization = Task<Void, Error> {
            _ = try await DictationCoordinator.reasoningWithTimeout(operation, timeout: .milliseconds(500))
        }
        captureFinalizationTask = finalization
        _ = try? await finalization.value
        captureFinalizationTask = nil
    }

    func recordCorrection(_ record: TranscriptionRecord, corrected: String) async throws {
        guard settings.correctionLearningEnabled, settings.historyEnabled,
              record.completion == "complete", let history else { throw CorrectionLearningError.invalidCorrection }
        let clean = corrected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != record.text, clean.utf16.count <= 16_000 else {
            throw CorrectionLearningError.invalidCorrection
        }
        let epoch = generation
        if trackingRecordID == record.id {
            trackingTask?.cancel()
            await trackingTask?.value
        }
        guard epoch == generation, settings.correctionLearningEnabled, !isStopped else { throw CancellationError() }
        let storageEpoch = await history.correctionEpoch()
        let prior = try await history.correctionSample(id: record.id)
        guard epoch == generation, settings.historyEnabled, !isStopped else { throw CancellationError() }
        var sample = CorrectionSample(id: record.id, original: record.text, corrected: clean,
                                      timestamp: record.timestamp, application: prior?.application ?? "", source: "manual")
        sample.applicationBundleIdentifier = prior?.applicationBundleIdentifier
        sample.reviewedExcludedApplications = CorrectionSample.normalizedExcludedApplications(settings.correctionExcludedApplications)
        guard sample.isEligibleForLearning(excludedApplications: settings.correctionExcludedApplications) else {
            throw CorrectionLearningError.excludedSource
        }
        sample.captureOutcome = "manual"
        sample.observation = LearningObservation(startedAt: .now, endedAt: .now, complete: true)
        sample.revision = UUID()
        try await history.saveCorrectionSample(sample, expectedEpoch: storageEpoch)
        await refresh()
        analyze()
    }

    func captureSelectedCorrection() {
        guard !isStopped, settings.correctionLearningEnabled, settings.historyEnabled,
              !isDictating, let record = lastRecord, let target = lastTarget else { return }
        let epoch = generation
        Task { [weak self] in
            guard let self else { return }
            let snapshot = await self.snapshotReader(target, true)
            guard epoch == self.generation, self.settings.correctionLearningEnabled else { return }
            guard let snapshot else {
                self.failure = .key("learning.error.selection")
                return
            }
            guard epoch == self.generation, self.settings.correctionLearningEnabled else { return }
            self.manualText = snapshot.text
            self.manualRecord = record
            ControlPanelWindowAccess.present()
        }
    }

    private func setRetryState(_ state: LearningRetryState?) {
        retryState = state
        automaticRetryPaused = state?.isPaused ?? false
        nextEligibleAt = state?.nextEligibleAt
    }

    private func cancelAnalysis(restoringUnsubmitted: Bool) {
        analysisRevision += 1
        analysisPermit?.invalidate()
        analysisTask?.cancel()
        retryResetPermit?.invalidate()
        retryResetTask?.cancel()
        if restoringUnsubmitted, let reservedAttempt, !reservedAttempt.permit.didSubmit {
            scheduleRetryWrite(reservedAttempt.previous, expectedEpoch: reservedAttempt.epoch)
        }
        reservedAttempt = nil
    }

    /// Called for relevant model settings or the active provider's credential change.
    func analysisConfigurationChanged() {
        cancelAnalysis(restoringUnsubmitted: false)
        failure = nil
        scheduleRetryWrite(nil)
    }

    private func scheduleRetryWrite(_ state: LearningRetryState?, expectedEpoch: UUID? = nil) {
        guard let history else { setRetryState(state); return }
        retryResetPermit?.invalidate()
        retryResetTask?.cancel()
        let permit = LearningAnalysisPermit(), revision = analysisRevision
        retryResetPermit = permit
        retryResetTask = Task { [weak self] in
            guard let self else { return }
            defer { permit.invalidate() }
            do {
                let epoch = if let expectedEpoch { expectedEpoch } else { await history.correctionEpoch() }
                guard revision == self.analysisRevision, permit.isValid else { return }
                try await history.saveLearningRetryState(state, expectedEpoch: epoch, canSave: { permit.isValid })
                guard revision == self.analysisRevision, permit.isValid else { return }
                self.setRetryState(state)
            } catch is CancellationError {
                // A newer reset or privacy clear owns the metadata now.
            } catch {
                guard revision == self.analysisRevision, permit.isValid else { return }
                self.automaticRetryPaused = true
                self.failure = .error(error)
            }
        }
    }

    private func analysisIsCurrent(_ revision: Int, permit: LearningAnalysisPermit) -> Bool {
        revision == analysisRevision && permit.isValid && !Task.isCancelled && !isStopped
            && settings.historyEnabled && settings.correctionLearningEnabled && settings.useReasoningModel
    }

    func analyze(manual: Bool = false) {
        guard !isStopped, settings.historyEnabled, settings.correctionLearningEnabled, settings.useReasoningModel,
              !isDictating, !isAnalyzing, let history, let extract else { return }
        isAnalyzing = true
        failure = nil
        let revision = analysisRevision, id = UUID(), permit = LearningAnalysisPermit()
        analysisTaskID = id
        analysisPermit = permit
        let configuration = settings
        let reset = retryResetTask
        analysisTask = Task { [weak self] in
            guard let self else { return }
            defer {
                permit.invalidate()
                if self.analysisTaskID == id {
                    self.isAnalyzing = false
                    self.analysisPermit = nil
                    self.reservedAttempt = nil
                }
            }
            await reset?.value
            guard self.analysisIsCurrent(revision, permit: permit) else { return }
            let storageEpoch = await history.correctionEpoch()
            var attempt: LearningRetryState?
            do {
                let cohort = try await history.correctionBatch(settings: configuration, manual: manual)
                guard self.analysisIsCurrent(revision, permit: permit) else { return }
                guard !cohort.isEmpty else {
                    if manual { self.failure = .error(CorrectionLearningError.insufficientContext) }
                    return
                }
                let known = try await history.excludedLearningTerms()
                try Task.checkCancellation()
                guard self.analysisIsCurrent(revision, permit: permit) else { return }
                let excluded = configuration.terminologyProfile.preferredTerms + known
                let plan = CorrectionBatch.prepare(cohort, excludedTerms: excluded)
                for oversized in plan.oversized {
                    try Task.checkCancellation()
                    guard self.analysisIsCurrent(revision, permit: permit) else { return }
                    try await history.blockOversizeCorrection(oversized)
                }
                if !plan.oversized.isEmpty {
                    self.failure = .error(CorrectionLearningError.tooMuchText)
                }
                let batch = plan.samples
                if batch.isEmpty, plan.oversized.isEmpty, plan.waitingForContext, manual {
                    self.failure = .error(CorrectionLearningError.insufficientContext)
                }
                guard !batch.isEmpty else { await self.refresh(); return }
                let result: [LearnedTerm]
                if batch.contains(where: \.hasCorrection) {
                    let saved: LearningRetryState?
                    do { saved = try await history.learningRetryState() }
                    catch {
                        guard manual else { throw error }
                        // Explicit retry may reset unreadable budget metadata, never the samples.
                        try await history.saveLearningRetryState(nil, expectedEpoch: storageEpoch, canSave: { permit.isValid })
                        saved = nil
                    }
                    guard self.analysisIsCurrent(revision, permit: permit) else { return }
                    let key = LearningRetryPolicy.configurationKey(configuration)
                    let previous = saved?.matches(batch, configuration: key) == true ? saved : nil
                    self.setRetryState(previous)
                    if !manual, let previous,
                       previous.isPaused || (previous.nextEligibleAt.map { $0 > self.now() } ?? false) { return }
                    let state = LearningRetryState.nextAttempt(batch: batch, configuration: key,
                                                               previous: manual ? nil : previous, now: self.now())
                    // Reserve before any external request so a crash cannot reset its cost budget.
                    self.reservedAttempt = ReservedAttempt(previous: previous, epoch: storageEpoch, permit: permit)
                    try await history.saveLearningRetryState(state, expectedEpoch: storageEpoch, canSave: { permit.isValid })
                    guard self.analysisIsCurrent(revision, permit: permit) else { return }
                    attempt = state
                    self.setRetryState(state)
                    result = try await extract(batch, excluded, configuration, permit)
                } else { result = [] }
                try Task.checkCancellation()
                guard self.analysisIsCurrent(revision, permit: permit) else { return }
                if try await history.finishCorrectionBatch(batch, terms: result) {
                    guard self.analysisIsCurrent(revision, permit: permit) else { return }
                    self.lastAnalysis = self.now()
                    self.setRetryState(nil)
                }
                await self.refresh()
            } catch is CancellationError {
                // Keep the batch pending for the next enabled run.
                if self.analysisIsCurrent(revision, permit: permit), let reservation = self.reservedAttempt, !permit.didSubmit {
                    self.reservedAttempt = nil
                    self.scheduleRetryWrite(reservation.previous, expectedEpoch: reservation.epoch)
                    await self.retryResetTask?.value
                }
            } catch {
                guard self.analysisIsCurrent(revision, permit: permit) else { return }
                if var state = attempt {
                    state.recordFailure(error, now: self.now())
                    do {
                        try await history.saveLearningRetryState(state, expectedEpoch: storageEpoch, canSave: { permit.isValid })
                        guard self.analysisIsCurrent(revision, permit: permit) else { return }
                        self.setRetryState(state)
                    } catch is CancellationError { return }
                    catch {
                        guard self.analysisIsCurrent(revision, permit: permit) else { return }
                        self.failure = .error(error)
                        return
                    }
                } else {
                    self.automaticRetryPaused = true
                }
                self.failure = .error(error)
                await self.refresh()
            }
        }
    }

    func setStatus(_ term: LearnedTerm, status: String, spelling: String? = nil) async {
        guard let history else { return }
        let epoch = generation
        do {
            // Ignore actions from views whose evidence was just cleared/deleted.
            let words = try await history.updateLearnedTerms(ids: [term.id], status: status, spelling: spelling)
            guard epoch == generation else { return }
            onDictionaryChanged?(words)
            await refresh()
        } catch { failure = .error(error) }
    }

    func accept(_ term: LearnedTerm, spelling: String? = nil) async {
        await setStatus(term, status: "accepted", spelling: spelling)
    }

    func disable(_ term: LearnedTerm) async { await setStatus(term, status: "disabled") }

    func acceptPending() async {
        guard let history else { return }
        let epoch = generation
        do {
            let pending = try await history.learnedTerms(status: "pending")
            let words = try await history.updateLearnedTerms(ids: pending.map(\.id), status: "accepted")
            guard epoch == generation else { return }
            onDictionaryChanged?(words)
            await refresh()
        } catch { failure = .error(error) }
    }

    func editCorrection(_ record: TranscriptionRecord) {
        guard record.completion == "complete", settings.historyEnabled, settings.correctionLearningEnabled else { return }
        let epoch = generation
        Task {
            do {
                let sample = try await history?.correctionSample(id: record.id)
                guard epoch == generation, settings.historyEnabled, settings.correctionLearningEnabled else { return }
                manualText = sample?.corrected ?? record.text
                manualRecord = record
            } catch { failure = .error(error) }
        }
    }

    func showEvidence(_ id: Int64) {
        let epoch = generation
        Task { [weak self] in
            guard let self, let history = self.history else { return }
            do {
                let sample = try await history.correctionSample(id: id)
                guard epoch == self.generation else { return }
                self.evidenceSample = sample
            }
            catch { self.failure = .error(error) }
        }
    }

    func clear() async {
        generation += 1
        trackingTask?.cancel()
        captureFinalizationTask?.cancel()
        cancelAnalysis(restoringUnsubmitted: false)
        lastRecord = nil
        lastTarget = nil
        manualRecord = nil
        evidenceSample = nil
        captureStatus = "learning.capture.idle"
        await trackingTask?.value
        do {
            try await history?.clearCorrectionLearning()
            lastAnalysis = nil
            setRetryState(nil)
            await refresh()
            isStopped = false
            startTimer()
            failure = nil
        } catch { failure = .error(error) }
    }

    func shutdown() async {
        isStopped = true
        timerTask?.cancel()
        analysisPermit?.invalidate()
        analysisTask?.cancel()
        await retryResetTask?.value
        cancelAnalysis(restoringUnsubmitted: true)
        trackingTask?.cancel()
        await trackingTask?.value
        await retryResetTask?.value
    }
}
