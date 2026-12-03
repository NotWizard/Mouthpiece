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
            if (oldValue.correctionLearningEnabled && !settings.correctionLearningEnabled)
                || (oldValue.historyEnabled && !settings.historyEnabled) || addedExclusions {
                generation += 1
                trackingTask?.cancel()
                analysisTask?.cancel()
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
        }
    }

    typealias Extract = @Sendable ([CorrectionSample], [String], AppSettings) async throws -> [LearnedTerm]
    typealias SnapshotReader = @Sendable (TextInsertionTarget, Bool) async -> CorrectionTextSnapshot?
    private let snapshotReader: SnapshotReader
    private var history: HistoryRepository?
    private var extract: Extract?
    private var timerTask: Task<Void, Never>?
    private var trackingTask: Task<Void, Never>?
    private var trackingRecordID: Int64?
    private var captureFinalizationTask: Task<Void, Error>?
    private var analysisTask: Task<Void, Never>?
    private var generation = 0
    private var lastAttempt: Date?
    private var lastRecord: TranscriptionRecord?
    private var lastTarget: TextInsertionTarget?
    private var isStopped = false
    private var termPageSize = 200
    private var termFilter: String?
    private var refreshRevision = 0

    #if DEBUG
    func waitForAnalysis() async { await analysisTask?.value }
    func waitForTracking() async { await trackingTask?.value }
    #endif

    init(snapshotReader: @escaping SnapshotReader = { target, selectedOnly in
        await TextInsertionService.correctionSnapshot(for: target, selectedOnly: selectedOnly)
    }) {
        self.snapshotReader = snapshotReader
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
        await refresh()
        startTimer()
    }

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
            nextEligibleAt = lastAttempt.map { $0.addingTimeInterval(300) }
            if nextEligibleAt == nil, settings.correctionLearningSchedule == "daily" {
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

    func analyze(manual: Bool = false) {
        guard !isStopped, settings.historyEnabled, settings.correctionLearningEnabled, settings.useReasoningModel,
              !isDictating, !isAnalyzing, let history, let extract else { return }
        if !manual, let lastAttempt, Date().timeIntervalSince(lastAttempt) < 300 { return }
        isAnalyzing = true
        failure = nil
        let epoch = generation
        let configuration = settings
        analysisTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isAnalyzing = false }
            do {
                let cohort = try await history.correctionBatch(settings: configuration, manual: manual)
                guard !cohort.isEmpty else {
                    if manual { self.failure = .error(CorrectionLearningError.insufficientContext) }
                    return
                }
                let known = try await history.excludedLearningTerms()
                try Task.checkCancellation()
                guard epoch == self.generation, self.settings.correctionLearningEnabled else { return }
                let excluded = configuration.terminologyProfile.preferredTerms + known
                let plan = CorrectionBatch.prepare(cohort, excludedTerms: excluded)
                for oversized in plan.oversized {
                    try Task.checkCancellation()
                    guard epoch == self.generation else { return }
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
                    self.lastAttempt = Date()
                    result = try await extract(batch, excluded, configuration)
                } else { result = [] }
                try Task.checkCancellation()
                guard epoch == self.generation, self.settings.correctionLearningEnabled else { return }
                if try await history.finishCorrectionBatch(batch, terms: result) {
                    self.lastAnalysis = Date()
                    self.lastAttempt = nil
                }
                await self.refresh()
            } catch is CancellationError {
                // Keep the batch pending for the next enabled run.
            } catch {
                self.lastAttempt = Date()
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
        analysisTask?.cancel()
        lastRecord = nil
        lastTarget = nil
        manualRecord = nil
        evidenceSample = nil
        captureStatus = "learning.capture.idle"
        await trackingTask?.value
        do {
            try await history?.clearCorrectionLearning()
            lastAnalysis = nil
            lastAttempt = nil
            await refresh()
            isStopped = false
            startTimer()
            failure = nil
        } catch { failure = .error(error) }
    }

    func shutdown() async {
        isStopped = true
        timerTask?.cancel()
        analysisTask?.cancel()
        trackingTask?.cancel()
        await trackingTask?.value
    }
}
