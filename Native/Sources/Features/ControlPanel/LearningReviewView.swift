import AppKit
import SwiftUI

struct LearningReviewSelection {
    var termID: String?
    var outcome: String?
    var originalRange: LearningTextRange?
    var finalRange: LearningTextRange?

    func review(in draft: LearningReviewDraft) -> LearningTermReview? {
        guard let term = draft.eligibleTerms.first(where: { $0.id == termID }),
              let outcome, let verdict = LearningTermReview.Outcome(rawValue: outcome),
              let originalRange, originalRange.text(in: draft.original) != nil,
              let finalRange, finalRange.text(in: draft.final, allowEmpty: verdict == .intentionalRewrite) != nil else { return nil }
        return LearningTermReview(stableTermID: term.stableID, sampleRevision: draft.sampleRevision,
                                  originalRange: originalRange, finalRange: finalRange, outcome: verdict)
    }
}

struct LearningReviewSheet: View {
    let recordID: Int64
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var draft: LearningReviewDraft?
    @State private var selection = LearningReviewSelection()
    @State private var failure: Error?
    @State private var busy = false
    @State private var operation: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("metrics.review.title").font(.title2)
            Text("metrics.review.help").font(.callout).foregroundStyle(.secondary)
            if let draft, !draft.eligibleTerms.isEmpty {
                LearningReviewFields(draft: draft, selection: $selection)
                    .disabled(busy)
                    .id(draft.sampleRevision)
            } else if busy {
                ProgressView().controlSize(.small)
            } else {
                Text("metrics.review.unavailable").foregroundStyle(.secondary)
            }
            if let failure {
                Text(AppLocalization.error(failure, language: environment.settings.uiLanguage))
                    .foregroundStyle(.red).textSelection(.enabled)
            }
            Spacer(minLength: 0)
            HStack {
                Button("metrics.review.reload", action: load).disabled(busy)
                Spacer()
                Button("common.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("metrics.review.save", action: save)
                    .disabled(busy || draft.flatMap { selection.review(in: $0) } == nil)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 680, height: 700)
        .environment(\.locale, environment.settings.uiLanguage.locale)
        .onAppear(perform: load)
        .onDisappear { operation?.cancel() }
    }

    private func load() {
        operation?.cancel()
        busy = true
        failure = nil
        selection = LearningReviewSelection()
        operation = Task {
            defer { busy = false }
            do {
                let result = try await environment.loadLearningReview(recordID: recordID)
                try Task.checkCancellation()
                draft = result
            } catch is CancellationError {} catch { failure = error }
        }
    }

    private func save() {
        guard !busy, let draft, let review = selection.review(in: draft) else { return }
        busy = true
        failure = nil
        operation = Task {
            defer { busy = false }
            do {
                try await environment.saveLearningReview(recordID: recordID, review: review)
                try Task.checkCancellation()
                dismiss()
            } catch is CancellationError {} catch { failure = error }
        }
    }
}

struct LearningReviewFields: View {
    let draft: LearningReviewDraft
    @Binding var selection: LearningReviewSelection
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("metrics.review.term", selection: $selection.termID) {
                Text("metrics.review.chooseTerm").tag(Optional<String>.none)
                ForEach(draft.eligibleTerms) { term in Text(verbatim: term.spelling).tag(Optional(term.id)) }
            }
            Text("metrics.review.original").font(.headline)
            ReviewRangeTextView(text: draft.original, selection: $selection.originalRange)
                .accessibilityLabel("metrics.review.original")
                .frame(minHeight: 100, maxHeight: 140)
            Text("metrics.review.final").font(.headline)
            ReviewRangeTextView(text: draft.final, allowsEmptySelection: selection.outcome == "intentionalRewrite", selection: $selection.finalRange)
                .accessibilityLabel("metrics.review.final")
                .frame(minHeight: 100, maxHeight: 140)
            Text("metrics.review.rangeHelp").font(.caption).foregroundStyle(.secondary)
            Picker("metrics.review.outcome", selection: $selection.outcome) {
                Text("metrics.review.chooseOutcome").tag(Optional<String>.none)
                Text("metrics.review.correct").tag(Optional("expectedCorrect"))
                Text("metrics.review.corrected").tag(Optional("neededCorrection"))
                Text("metrics.review.rewrite").tag(Optional("intentionalRewrite"))
            }
            Text("metrics.review.rewriteHelp").font(.caption).foregroundStyle(.secondary)
            if selection.outcome == "intentionalRewrite" {
                Text("metrics.review.deleteHelp").font(.caption).foregroundStyle(.secondary)
                if let selected = selection.finalRange, selected.length == 0,
                   let range = Range(NSRange(location: selected.location, length: 0), in: draft.final) {
                    Text(AppLocalization.format("metrics.review.caret", language: environment.settings.uiLanguage,
                                               draft.final.distance(from: draft.final.startIndex, to: range.lowerBound)))
                        .font(.caption)
                }
            }
        }
    }
}

/// Selection comes only from these supplied history strings, never from another app.
struct ReviewRangeTextView: NSViewRepresentable {
    let text: String
    var allowsEmptySelection = false
    @Binding var selection: LearningTextRange?

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection, allowsEmptySelection: allowsEmptySelection) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        let textView = ReviewSelectionTextView(frame: .zero)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = .preferredFont(forTextStyle: .body)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.string = text
        textView.delegate = context.coordinator
        textView.onSelectionInteraction = { [weak coordinator = context.coordinator] field in
            coordinator?.recordUserSelection(field)
        }
        scroll.documentView = textView
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.selection = $selection
        context.coordinator.allowsEmptySelection = allowsEmptySelection
        if let textView = scroll.documentView as? NSTextView, textView.string != text {
            context.coordinator.hasSelectionInteraction = false
            textView.string = text
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var selection: Binding<LearningTextRange?>
        var allowsEmptySelection: Bool
        var hasSelectionInteraction = false
        init(selection: Binding<LearningTextRange?>, allowsEmptySelection: Bool = false) {
            self.selection = selection
            self.allowsEmptySelection = allowsEmptySelection
        }

        func recordUserSelection(_ textView: NSTextView) {
            hasSelectionInteraction = true
            recordSelection(textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            recordSelection(textView)
        }

        private func recordSelection(_ textView: NSTextView) {
            let range = textView.selectedRange()
            selection.wrappedValue = range.location != NSNotFound
                && (range.length > 0 || (allowsEmptySelection && hasSelectionInteraction))
                ? LearningTextRange(location: range.location, length: range.length) : nil
        }
    }
}

final class ReviewSelectionTextView: NSTextView {
    var onSelectionInteraction: ((NSTextView) -> Void)?
    private var forwardingReturn = false

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        onSelectionInteraction?(self)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36, event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty,
           !forwardingReturn {
            forwardingReturn = true
            defer { forwardingReturn = false }
            if window?.performKeyEquivalent(with: event) == true { return }
        }
        super.keyDown(with: event)
        if [123, 124, 125, 126, 115, 119, 116, 121].contains(event.keyCode) {
            onSelectionInteraction?(self)
        }
    }
}
