import AppKit
import SwiftUI

struct VocabularyRulesView: View {
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        SettingsPage(title: "personalization.title", subtitle: "personalization.subtitle") {
            CorrectionLearningSection(learning: environment.learning)
            LearningMetricsSection(learning: environment.learning)
            DictionaryEntriesSection()
        }
    }
}

struct DictionaryEntriesSection: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var newEntry = ""
    @State private var adding = false

    var body: some View {
        SettingsSection(title: "personalization.dictionary") {
            TermInputRow(
                placeholder: "personalization.newTerm",
                value: $newEntry,
                actionLabel: "personalization.addTerm",
                isBusy: adding,
                onAdd: addEntry
            )
            if let status = environment.vocabularySyncStatus {
                VocabularySyncStatusRow(status: status, language: environment.settings.uiLanguage,
                                        retry: environment.retryVocabularySynchronization)
            }
            if environment.dictionaryWords.isEmpty {
                EmptySettingsRow(text: "personalization.preferredEmpty", icon: "text.book.closed")
            } else {
                ForEach(Array(environment.dictionaryWords.enumerated()), id: \.element) { index, entry in
                    EditableTermRow(
                        icon: "textformat",
                        term: entry,
                        showsDivider: index < environment.dictionaryWords.count - 1,
                        onSave: { await environment.renameDictionaryWord(entry, to: $0) },
                        onDelete: { await environment.removeDictionaryWord(entry) }
                    )
                }
            }
        }
    }

    private func addEntry() {
        guard !adding else { return }
        let clean = newEntry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        adding = true
        Task {
            if await environment.addDictionaryWord(clean) { newEntry = "" }
            adding = false
        }
    }
}

struct VocabularySyncStatusRow: View {
    let status: BailianVocabularyService.SyncStatus
    let language: UILanguage
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if status.phase == .syncing {
                    ProgressView().controlSize(.small).accessibilityLabel("vocabulary.sync.title")
                } else {
                    Image(systemName: status.phase == .failed ? "exclamationmark.triangle"
                          : status.phase == .ready ? "checkmark.circle" : "info.circle")
                        .foregroundStyle(status.phase == .failed ? Color.orange : Color.secondary)
                        .accessibilityHidden(true)
                }
            }.frame(width: 18)
            VStack(alignment: .leading, spacing: 4) {
                Text("vocabulary.sync.title").font(.callout.weight(.medium))
                Text(Self.message(status, language: language))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if Self.allowsRetry(status) {
                Button("common.retry", action: retry)
                    .buttonStyle(.bordered)
                    .accessibilityLabel("vocabulary.sync.retry")
            }
        }
        .padding(.horizontal, 13).padding(.vertical, 10)
        .accessibilityElement(children: .contain)
    }

    static func allowsRetry(_ status: BailianVocabularyService.SyncStatus) -> Bool {
        status.phase == .idle || status.phase == .failed
    }

    static func message(_ status: BailianVocabularyService.SyncStatus, language: UILanguage) -> String {
        switch status.phase {
        case .idle: AppLocalization.string("vocabulary.sync.idle", language: language)
        case .syncing: AppLocalization.string("vocabulary.sync.syncing", language: language)
        case .ready: AppLocalization.format("vocabulary.sync.ready", language: language, status.termCount)
        case .failed: AppLocalization.string("vocabulary.sync.failed", language: language)
        }
    }
}

private struct TermInputRow: View {
    let placeholder: LocalizedStringKey
    @Binding var value: String
    let actionLabel: LocalizedStringKey
    let isBusy: Bool
    let onAdd: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            TextField(placeholder, text: $value)
                .onSubmit(onAdd)
                .disabled(isBusy)
            if isBusy { ProgressView().controlSize(.small).accessibilityLabel("common.saving") }
            Button(action: onAdd) {
                Image(systemName: "plus")
            }
            .help(actionLabel)
            .accessibilityLabel(actionLabel)
            .disabled(isBusy || value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(12)
        .overlay(alignment: .bottom) {
            Divider().padding(.leading, 12)
        }
    }
}

private struct EmptySettingsRow: View {
    let text: LocalizedStringKey
    let icon: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.tertiary)
                .frame(width: 20)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 13)
        .frame(minHeight: 44)
    }
}

private struct EditableTermRow: View {
    let icon: String
    let term: String
    let showsDivider: Bool
    let onSave: (String) async -> Bool
    let onDelete: () async -> Bool

    @State private var draft: String
    @State private var isEditing = false
    @State private var busy = false

    init(
        icon: String,
        term: String,
        showsDivider: Bool,
        onSave: @escaping (String) async -> Bool,
        onDelete: @escaping () async -> Bool
    ) {
        self.icon = icon
        self.term = term
        self.showsDivider = showsDivider
        self.onSave = onSave
        self.onDelete = onDelete
        _draft = State(initialValue: term)
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            if isEditing {
                TextField("learning.spelling", text: $draft)
                    .onSubmit(commit)
            } else {
                Text(verbatim: term)
                    .textSelection(.enabled)
            }
            if busy { ProgressView().controlSize(.small).accessibilityLabel("common.saving") }
            Spacer()
            Button {
                if isEditing { commit() } else { isEditing = true }
            } label: {
                Image(systemName: isEditing ? "checkmark" : "pencil")
                    .frame(
                        minWidth: SettingsControlMetrics.minIconHitTarget,
                        minHeight: SettingsControlMetrics.minIconHitTarget
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isEditing ? "common.done" : "common.edit")
            .accessibilityLabel(isEditing ? "common.done" : "common.edit")
            Button(action: delete) {
                Image(systemName: "trash")
                    .frame(
                        minWidth: SettingsControlMetrics.minIconHitTarget,
                        minHeight: SettingsControlMetrics.minIconHitTarget
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("common.delete")
            .accessibilityLabel("common.delete")
        }
        .disabled(busy)
        .padding(.horizontal, 13)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) {
            if showsDivider { Divider().padding(.leading, 44) }
        }
        .onChange(of: term) { _, value in draft = value }
    }

    private func commit() {
        guard !busy else { return }
        busy = true
        Task {
            if await onSave(draft) { isEditing = false }
            busy = false
        }
    }

    private func delete() {
        guard !busy else { return }
        busy = true
        Task {
            _ = await onDelete()
            busy = false
        }
    }
}

struct PromptStudioSheet: View {
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss

    @State private var tab = PromptStudioTab.edit
    @State private var draft = ""
    @State private var testInput = ""
    @State private var testOutput: String?
    @State private var testError: String?
    @State private var previewTask: Task<Void, Never>?
    @State private var previewID: UUID?
    @State private var showingDiscardConfirmation = false
    @FocusState private var testEditorFocused: Bool

    init(initialTestInput: String? = nil) {
        _tab = State(initialValue: initialTestInput == nil ? .edit : .test)
        _testInput = State(initialValue: initialTestInput ?? "")
    }

    // The editor always shows and compares against the default for the
    // current UI language, so saving it verbatim still means "use default".
    private var defaultPrompt: String {
        ReasoningService.defaultCleanupPrompt(for: environment.settings.uiLanguage)
    }

    private var savedPrompt: String {
        environment.settings.customPrompt.isEmpty ? defaultPrompt : environment.settings.customPrompt
    }

    private var isDirty: Bool { draft != savedPrompt }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("promptStudio.title")
                        .font(.title2.weight(.semibold))
                    Text("promptStudio.subtitle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Picker("promptStudio.title", selection: $tab) {
                    Label("promptStudio.edit", systemImage: "pencil").tag(PromptStudioTab.edit)
                    Label("promptStudio.test", systemImage: "testtube.2").tag(PromptStudioTab.test)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                content
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            HStack {
                Button {
                    if isDirty {
                        showingDiscardConfirmation = true
                    } else {
                        dismiss()
                    }
                } label: {
                    if isDirty {
                        Text("common.cancel")
                    } else {
                        Text("common.close")
                    }
                }
                Spacer()
                Button("promptStudio.reset") {
                    draft = defaultPrompt
                }
                Button("common.save") {
                    var settings = environment.settings
                    settings.customPrompt = draft == defaultPrompt ? "" : draft
                    environment.saveSettings(settings)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isDirty)
            }
            .padding(16)
        }
        .frame(width: 720, height: 570)
        .interactiveDismissDisabled(isDirty)
        .confirmationDialog(
            "promptStudio.discard.title",
            isPresented: $showingDiscardConfirmation,
            titleVisibility: .visible
        ) {
            Button("promptStudio.discard", role: .destructive) { dismiss() }
            Button("common.cancel", role: .cancel) {}
        }
        .onAppear {
            draft = savedPrompt
        }
        .onDisappear { previewTask?.cancel() }
        .onChange(of: testInput) { _, _ in invalidatePreview() }
        .onChange(of: draft) { _, _ in invalidatePreview() }
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .edit:
            TextEditor(text: $draft)
                .accessibilityLabel("promptStudio.edit")
                .font(.system(.caption, design: .monospaced))
                .padding(8)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
                }
        case .test:
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("promptStudio.testDraft", systemImage: "testtube.2")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if previewID != nil {
                        ProgressView().controlSize(.small)
                        Button("common.cancel") { cancelPreview() }
                    } else {
                        Button("promptStudio.runTest") { runPreview() }
                            .disabled(testInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                Text("promptStudio.testPrivacy").font(.caption).foregroundStyle(.secondary)

                ZStack(alignment: .topLeading) {
                    TextEditor(text: $testInput)
                        .font(.body)
                        .accessibilityLabel("promptStudio.testInput")
                        .focused($testEditorFocused)
                        .padding(8)
                    if testInput.isEmpty && !testEditorFocused {
                        Text("promptStudio.testPlaceholder")
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 16)
                            .allowsHitTesting(false)
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
                }
                if let testError {
                    Text(testError).foregroundStyle(.red).textSelection(.enabled)
                }
                if let testOutput {
                    Text("promptStudio.testOutput").font(.headline)
                    ScrollView {
                        Text(testOutput).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 80, maxHeight: 150)
                }
            }
        }
    }

    private func cancelPreview() {
        previewTask?.cancel()
        previewTask = nil
        previewID = nil
    }

    private func invalidatePreview() {
        cancelPreview()
        testOutput = nil
        testError = nil
    }

    private func runPreview() {
        cancelPreview()
        let id = UUID()
        let input = testInput
        let prompt = draft
        previewID = id
        testOutput = nil
        testError = nil
        previewTask = Task {
            defer { if previewID == id { previewID = nil } }
            do {
                let output = try await environment.previewReasoning(text: input, prompt: prompt)
                guard !Task.isCancelled, previewID == id else { return }
                testOutput = output
            } catch is CancellationError {
                return
            } catch {
                guard previewID == id else { return }
                testError = AppLocalization.error(error, language: environment.settings.uiLanguage)
            }
        }
    }
}

private enum PromptStudioTab: String, CaseIterable {
    case edit
    case test
}
