import SwiftUI

struct CorrectionLearningSection: View {
    @EnvironmentObject private var environment: AppEnvironment
    @ObservedObject var learning: CorrectionLearningController
    @State private var showClearConfirmation = false
    @State private var filter = "pending"
    @State private var spellingDrafts: [String: String] = [:]
    @State private var busyTerms = Set<String>()
    @State private var acceptingAll = false
    @AppStorage("controlPanel.selectedSection") private var panelSection = ControlPanelSection.usage.rawValue

    var body: some View {
        SettingsSection(title: "learning.title") {
            SettingsRow(icon: "text.badge.checkmark", title: "learning.enable", detail: "learning.privacy") {
                Toggle("learning.enable", isOn: settingBinding(environment, \.correctionLearningEnabled))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            if environment.settings.correctionLearningEnabled {
                SettingsRow(icon: "calendar", title: "learning.schedule") {
                    Picker("learning.schedule", selection: settingBinding(environment, \.correctionLearningSchedule)) {
                        Text("learning.schedule.count").tag("count")
                        Text("learning.schedule.daily").tag("daily")
                    }
                    .labelsHidden().frame(width: 180)
                }
                if environment.settings.correctionLearningSchedule == "count" {
                    SettingsRow(icon: "number", title: "learning.batchSize") {
                        Stepper(value: settingBinding(environment, \.correctionLearningBatchSize), in: 10...100, step: 10) {
                            Text(environment.settings.correctionLearningBatchSize, format: .number).monospacedDigit()
                        }.frame(width: 130)
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("learning.schedule.help").font(.caption).foregroundStyle(.secondary)
                    Text(AppLocalization.format("learning.progress", language: environment.settings.uiLanguage,
                                                learning.summary.pendingCount, learning.summary.correctedCount))
                    Text(AppLocalization.format("learning.eligibleProgress", language: environment.settings.uiLanguage,
                                                learning.summary.eligibleReadyCount, learning.summary.readyCount))
                    if learning.summary.readyCount > learning.summary.eligibleReadyCount {
                        HStack {
                            Text(AppLocalization.format("learning.privacyHeld", language: environment.settings.uiLanguage,
                                                        learning.summary.readyCount - learning.summary.eligibleReadyCount))
                            Button("learning.reviewHistory") { panelSection = ControlPanelSection.history.rawValue }
                        }
                    }
                    Text(AppLocalization.format("learning.metrics", language: environment.settings.uiLanguage,
                                                learning.summary.analyzedCount, learning.summary.acceptedCount,
                                                learning.summary.ignoredCount, learning.summary.disabledCount))
                        .foregroundStyle(.secondary)
                    Text(LocalizedStringKey(learning.captureStatus)).font(.caption).foregroundStyle(.secondary)
                    Text("learning.compatibility").font(.caption).foregroundStyle(.secondary)
                    if !environment.settings.correctionExcludedApplications.isEmpty {
                        Text("learning.exclusions.help").font(.caption).foregroundStyle(.secondary)
                    }
                    Text("learning.shortcut").font(.caption).foregroundStyle(.secondary)
                    Text(LocalizedStringKey(readinessKey)).foregroundStyle(.secondary)
                    if learning.summary.blockedCount > 0 {
                        Text(AppLocalization.format("learning.blockedCount", language: environment.settings.uiLanguage, learning.summary.blockedCount))
                            .foregroundStyle(.orange)
                    }
                    if learning.summary.quarantinedCount > 0 {
                        Text(AppLocalization.format("learning.error.corruptionCount", language: environment.settings.uiLanguage, learning.summary.quarantinedCount))
                            .foregroundStyle(.orange)
                    }
                    if let date = learning.nextEligibleAt, date > .now {
                        Text(AppLocalization.format("learning.nextAnalysis", language: environment.settings.uiLanguage,
                                                    AppLocalization.date(date, language: environment.settings.uiLanguage)))
                    }
                    if let message = learning.errorMessage {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red).textSelection(.enabled)
                    }
                    if learning.automaticRetryPaused {
                        Text("learning.retryPaused").foregroundStyle(.secondary)
                    }
                    HStack {
                        if learning.isAnalyzing {
                            ProgressView().controlSize(.small)
                            Text("learning.analyzing")
                        } else {
                            Button(learning.errorMessage == nil ? "learning.analyze" : "common.retry") {
                                learning.analyze(manual: true)
                            }
                            .disabled(!environment.settings.useReasoningModel || !environment.settings.historyEnabled
                                      || learning.isDictating || learning.summary.eligibleReadyCount < CorrectionBatch.minimumContextRecords)
                        }
                        Spacer()
                        Button("learning.clear", role: .destructive) { showClearConfirmation = true }
                    }
                    if let date = learning.lastAnalysis {
                        Text("learning.lastAnalysis") + Text(" ") + Text(AppLocalization.date(date, language: environment.settings.uiLanguage))
                    }
                }.font(.callout).padding(14)
            }
        }
        .confirmationDialog("learning.clear.title", isPresented: $showClearConfirmation, titleVisibility: .visible) {
            Button("learning.clear", role: .destructive) { Task { await environment.clearLearningAndRefreshMetrics() } }
            Button("common.cancel", role: .cancel) {}
        } message: { Text("learning.clear.body") }

        if environment.settings.correctionLearningEnabled || !learning.terms.isEmpty
            || learning.summary.acceptedCount + learning.summary.ignoredCount + learning.summary.disabledCount > 0 {
            SettingsSection(title: "learning.suggestions") {
                HStack {
                    Picker("learning.filter", selection: $filter) {
                        Text("learning.pending").tag("pending")
                        Text("learning.accepted").tag("accepted")
                        Text("learning.ignored").tag("ignored")
                        Text("learning.disabled").tag("disabled")
                    }.pickerStyle(.segmented).labelsHidden()
                        .disabled(!spellingDrafts.isEmpty || !busyTerms.isEmpty || acceptingAll)
                    if filter == "pending" {
                        Button("learning.acceptAll") {
                            guard spellingDrafts.isEmpty, busyTerms.isEmpty, !acceptingAll else { return }
                            acceptingAll = true
                            Task {
                                await learning.acceptPending()
                                acceptingAll = false
                            }
                        }.disabled(!spellingDrafts.isEmpty || !busyTerms.isEmpty || acceptingAll
                                   || learning.terms.allSatisfy { $0.status != "pending" })
                    }
                }.padding(12)
                if !spellingDrafts.isEmpty {
                    Text("learning.unconfirmedDrafts").font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 8)
                }
                if learning.terms.allSatisfy({ $0.status != filter }) {
                    Text("learning.empty").foregroundStyle(.secondary).padding(16)
                }
                ForEach(learning.terms.filter { $0.status == filter }) { term in
                    CorrectionTermRow(term: term, learning: learning,
                        spelling: Binding(get: { spellingDrafts[term.id] ?? term.term }, set: { value in
                            spellingDrafts[term.id] = value == term.term ? nil : value
                        }), busy: Binding(get: { busyTerms.contains(term.id) }, set: { value in
                            if value { busyTerms.insert(term.id) } else { busyTerms.remove(term.id) }
                        }))
                        .disabled(acceptingAll)
                }
                if learning.hasMoreTerms {
                    Button("history.loadMore") { Task { await learning.loadMoreTerms() } }
                        .padding(12)
                }
            }
            .task(id: filter) { await learning.setTermFilter(filter) }
            .onChange(of: learning.terms) { _, terms in
                let pending = Dictionary(uniqueKeysWithValues: terms.filter { $0.status == "pending" }.map { ($0.id, $0.term) })
                spellingDrafts = spellingDrafts.filter { pending[$0.key] != nil && pending[$0.key] != $0.value }
            }
            .onDisappear { spellingDrafts.removeAll() }
        }
    }

    private var readinessKey: String {
        if !environment.settings.historyEnabled { return "learning.historyRequired" }
        if !environment.settings.useReasoningModel { return "learning.enableModel" }
        if learning.isDictating { return "learning.waitDictation" }
        if learning.summary.eligibleReadyCount == 0 {
            return learning.summary.readyCount > 0 ? "learning.waitEligible" : "learning.waitSamples"
        }
        if learning.summary.eligibleReadyCount < CorrectionBatch.minimumContextRecords { return "learning.error.context" }
        if environment.settings.correctionLearningSchedule == "daily" { return "learning.waitDaily" }
        return learning.summary.eligibleReadyCount < environment.settings.correctionLearningBatchSize
            ? "learning.waitBatch" : "learning.ready"
    }
}

private struct CorrectionTermRow: View {
    let term: LearnedTerm
    @ObservedObject var learning: CorrectionLearningController
    @Binding var spelling: String
    @Binding var busy: Bool
    private var categoryKey: String { "learning.category.\(term.category)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                if term.status == "pending" {
                    TextField("learning.spelling", text: $spelling)
                        .textFieldStyle(.roundedBorder)
                } else { Text(term.term).font(.headline) }
                Text(LocalizedStringKey(categoryKey))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if term.status == "pending" {
                    Button("learning.accept") { accept() }
                        .disabled(spelling.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || spelling.count > 60 || spelling.contains(where: \.isNewline))
                    if spelling != term.term {
                        Button("learning.resetDraft") { spelling = term.term }
                    }
                    Button("learning.ignore") { perform { await learning.setStatus(term, status: "ignored") } }
                } else if term.status == "ignored" {
                    Button("learning.restore") { perform { await learning.setStatus(term, status: "pending") } }
                } else if term.status == "accepted" {
                    Button("learning.disable") { perform { await learning.disable(term) } }
                        .help("learning.disable.help")
                } else if term.status == "disabled" {
                    Button("learning.reenable") { perform { await learning.accept(term) } }
                }
                if busy { ProgressView().controlSize(.small).accessibilityLabel("common.saving") }
            }
            ForEach(term.evidence, id: \.sampleID) { evidence in
                HStack {
                    Text(verbatim: "\(evidence.before) → \(evidence.after)")
                        .font(.callout).textSelection(.enabled)
                    Spacer()
                    Button("learning.evidence") { learning.showEvidence(evidence.sampleID) }
                }
            }
        }
        .disabled(busy)
        .padding(.horizontal, 14).padding(.bottom, 12)
    }

    private func accept() {
        let clean = spelling.trimmingCharacters(in: .whitespacesAndNewlines)
        perform { await learning.accept(term, spelling: clean) }
    }

    private func perform(_ action: @escaping @MainActor () async -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            await action()
            busy = false
        }
    }
}

struct CorrectionEditorHost: View {
    @ObservedObject var learning: CorrectionLearningController
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .sheet(item: $learning.manualRecord) { record in
                CorrectionEditor(record: record, learning: learning, initialText: learning.manualText)
            }
            .sheet(item: $learning.evidenceSample) { sample in
                CorrectionEvidenceView(sample: sample)
            }
    }
}

private struct CorrectionEvidenceView: View {
    @EnvironmentObject private var environment: AppEnvironment
    let sample: CorrectionSample
    @Environment(\.dismiss) private var dismiss
    private var sourceKey: String { "learning.source.\(sample.source)" }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("learning.evidence").font(.title2)
            Text(AppLocalization.date(sample.timestamp, language: environment.settings.uiLanguage)).foregroundStyle(.secondary)
            Text(LocalizedStringKey(sourceKey))
            if !sample.application.isEmpty { Text(sample.application).foregroundStyle(.secondary) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("learning.editor.original").font(.headline)
                    Text(sample.original).textSelection(.enabled)
                    Text("learning.editor.corrected").font(.headline)
                    Text(sample.corrected ?? "").textSelection(.enabled)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack { Spacer(); Button("common.ok") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(24).frame(width: 600, height: 440)
    }
}

struct CorrectionEditor: View {
    let record: TranscriptionRecord
    @ObservedObject var learning: CorrectionLearningController
    let initialText: String
    @Environment(\.dismiss) private var dismiss
    @State private var corrected = ""
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("learning.correct").font(.title2)
            Text("learning.editor.help").foregroundStyle(.secondary)
            Text("learning.editor.original").font(.headline)
            ScrollView { Text(record.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(height: 100)
            Text("learning.editor.corrected").font(.headline)
            TextEditor(text: $corrected).font(.body).frame(minHeight: 140)
                .accessibilityLabel("learning.editor.corrected")
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("common.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("learning.editor.save") {
                    saving = true
                    Task {
                        do {
                            try await learning.recordCorrection(record, corrected: corrected)
                            dismiss()
                        } catch { self.error = AppLocalization.error(error, language: learning.settings.uiLanguage) }
                        saving = false
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saving || corrected == record.text || corrected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || !learning.settings.correctionLearningEnabled || !learning.settings.historyEnabled)
            }
        }
        .padding(24).frame(width: 600, height: 600)
        .onAppear { corrected = initialText }
    }
}
