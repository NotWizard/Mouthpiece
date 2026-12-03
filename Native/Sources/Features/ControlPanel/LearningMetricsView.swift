import SwiftUI

struct LearningMetricsSection: View {
    @EnvironmentObject private var environment: AppEnvironment
    @ObservedObject var learning: CorrectionLearningController
    @AppStorage("controlPanel.selectedSection") private var panelSection = ControlPanelSection.usage.rawValue
    @State private var visibleTerms = 50

    var body: some View {
        Group {
            if environment.settings.correctionLearningEnabled || !environment.learningMetrics.terms.isEmpty {
                LearningMetricsContent(report: environment.learningMetrics,
                    busy: environment.learningMetricsBusy, error: environment.learningMetricsError,
                    language: environment.settings.uiLanguage, visibleTerms: $visibleTerms,
                    refresh: environment.refreshLearningMetrics,
                    review: { panelSection = ControlPanelSection.history.rawValue })
            }
        }
        .task { environment.refreshLearningMetrics() }
        .onChange(of: [learning.summary.acceptedCount, learning.summary.disabledCount,
                       learning.summary.ignoredCount, learning.summary.analyzedCount]) { _, _ in
            environment.refreshLearningMetrics()
        }
        .onChange(of: learning.samples.map(\.revision)) { _, _ in
            environment.refreshLearningMetrics()
        }
    }
}

struct LearningMetricsContent: View {
    let report: LearningMetricsReport
    let busy: Bool
    let error: String?
    let language: UILanguage
    @Binding var visibleTerms: Int
    let refresh: () -> Void
    let review: () -> Void

    var body: some View {
        SettingsSection(title: "metrics.title") {
            VStack(alignment: .leading, spacing: 12) {
                Text("metrics.help").font(.callout).foregroundStyle(.secondary)
                HStack {
                    Text("metrics.coverage")
                    Spacer()
                    Text(Self.value(report.coverage, emptyKey: "metrics.noSessions", language: language)).monospacedDigit()
                }
                Text(AppLocalization.format("metrics.unknown", language: language,
                                             report.unknownSessions, report.legacyHistoryCount))
                    .font(.caption).foregroundStyle(.secondary)
                DisclosureGroup("metrics.definitions") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("metrics.coverageHelp")
                        Text("metrics.recurrenceHelp")
                        Text("metrics.misuseHelp")
                        Text("metrics.alignmentHelp")
                        Text("metrics.groupHelp")
                    }.font(.caption).foregroundStyle(.secondary).padding(.top, 6)
                }
                HStack {
                    Button("metrics.reviewHistory", action: review)
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button("metrics.refresh", action: refresh).disabled(busy)
                }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                if report.terms.isEmpty {
                    Text("metrics.empty").foregroundStyle(.secondary)
                }
                ForEach(report.terms.prefix(visibleTerms)) { metric in
                    Divider()
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: "\(metric.group.stage) · \(metric.group.provider) · \(metric.group.requestedModel)")
                                .textSelection(.enabled)
                            Text(AppLocalization.format("metrics.language", language: language, displayLanguage(metric.group.language)))
                            Text(configurationSummary(metric.group.reasoningConfiguration))
                                .help(metric.group.reasoningConfiguration)
                            Text(AppLocalization.format("metrics.termObservation", language: language,
                                metric.observedSessions, metric.unknownSessions))
                                .font(.caption).foregroundStyle(.secondary)
                        }.padding(.top, 8)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: metric.term).font(.headline)
                            Text(verbatim: "\(metric.group.provider) · \(metric.group.requestedModel) · \(displayLanguage(metric.group.language))")
                                .font(.caption).foregroundStyle(.secondary)
                            metricRow("metrics.recurrence", value: metric.recurrence, emptyKey: "metrics.noReviews")
                            metricRow("metrics.suspectedMisuse", value: metric.suspectedMisuse, emptyKey: "metrics.noOccurrences")
                            if metric.unknownAlignmentSessions > 0 {
                                Text(AppLocalization.format("metrics.alignmentUnknown", language: language,
                                                            metric.unknownAlignmentSessions))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if report.terms.count > visibleTerms {
                    Button("history.loadMore") { visibleTerms += 50 }
                }
            }.padding(14)
        }
    }

    private func metricRow(_ title: LocalizedStringKey, value: LearningMetricCount, emptyKey: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
            Spacer()
            Text(Self.value(value, emptyKey: emptyKey, language: language))
                .monospacedDigit().multilineTextAlignment(.trailing)
        }.font(.callout)
    }

    private func displayLanguage(_ value: String) -> String {
        value.isEmpty || value == "unspecified" ? AppLocalization.string("metrics.languageUnspecified", language: language) : value
    }

    private func configurationSummary(_ value: String) -> String {
        let fields = value.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        func flag(_ field: String, prefix: String) -> Bool? {
            guard field.hasPrefix(prefix) else { return nil }
            switch field.dropFirst(prefix.count) {
            case "true": return true
            case "false": return false
            default: return nil
            }
        }
        guard fields.count == 3, let cleanup = flag(fields[0], prefix: "cleanup="),
              let translation = flag(fields[1], prefix: "translation="), fields[2].hasPrefix("profile=") else {
            return AppLocalization.string("metrics.configurationUnknown", language: language)
        }
        let fingerprint = String(fields[2].dropFirst("profile=".count))
        guard fingerprint.count == 64, fingerprint.allSatisfy({ "0123456789abcdefABCDEF".contains($0) }) else {
            return AppLocalization.string("metrics.configurationUnknown", language: language)
        }
        return AppLocalization.format("metrics.configuration", language: language,
            AppLocalization.string(cleanup ? "metrics.on" : "metrics.off", language: language),
            AppLocalization.string(translation ? "metrics.on" : "metrics.off", language: language), String(fingerprint.prefix(12)))
    }

    static func value(_ metric: LearningMetricCount, emptyKey: String, language: UILanguage) -> String {
        guard metric.denominator > 0 else { return AppLocalization.string(emptyKey, language: language) }
        return AppLocalization.format("metrics.fraction", language: language, metric.numerator, metric.denominator)
    }
}
