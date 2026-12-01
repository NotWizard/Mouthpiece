import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct PrivacyDiagnosticsView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var excludedApplication = ""
    @State private var exporting = false

    var body: some View {
        SettingsPage(title: "privacy.title", subtitle: "privacy.subtitle") {
            PermissionRows()

            SettingsSection(title: "privacy.dataFlow") {
                flowRow("privacy.audioDestination", value: audioDestination)
                flowRow("privacy.textDestination", value: environment.settings.useReasoningModel ? reasoningDestination : localized("privacy.off"))
                flowRow("privacy.learningDestination", value: learningDestination)
                Text("privacy.dataFlow.detail").font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }

            SettingsSection(title: "privacy.history") {
                SettingsRow(icon: "clock", title: "privacy.historyEnabled", detail: "privacy.historyEnabled.detail") {
                    Toggle("privacy.historyEnabled", isOn: settingBinding(environment, \.historyEnabled))
                        .labelsHidden().toggleStyle(.switch)
                }
                SettingsRow(icon: "calendar", title: "privacy.retentionDays") {
                    Picker("privacy.retentionDays", selection: settingBinding(environment, \.historyRetentionDays)) {
                        ForEach([7, 30, 90, 365], id: \.self) { days in
                            Text(AppLocalization.format("privacy.days", language: environment.settings.uiLanguage, days)).tag(days)
                        }
                    }.labelsHidden().frame(width: 150)
                }
                SettingsRow(icon: "number", title: "privacy.maximumRecords") {
                    Stepper(value: settingBinding(environment, \.historyMaximumRecords), in: 100...10000, step: 100) {
                        Text(environment.settings.historyMaximumRecords, format: .number).monospacedDigit()
                    }.frame(width: 150)
                }
                SettingsRow(icon: "square.and.arrow.up", title: "privacy.backup", detail: "privacy.backup.detail", showsDivider: false) {
                    Button("privacy.exportBackup") { exportBackup() }.disabled(exporting)
                }
            }

            SettingsSection(title: "privacy.protection") {
                SettingsRow(icon: "lock.shield", title: "privacy.sensitiveProtection", detail: "privacy.sensitiveProtection.detail") {
                    Toggle("privacy.sensitiveProtection", isOn: settingBinding(environment, \.sensitiveAppProtectionEnabled))
                        .labelsHidden().toggleStyle(.switch)
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("privacy.excludedApps").font(.headline)
                    Text("privacy.excludedApps.detail").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        TextField("privacy.bundleID", text: $excludedApplication)
                            .onSubmit(addExcludedApplication)
                        Button("privacy.addApp", action: addExcludedApplication)
                            .disabled(!Self.validBundleID(excludedApplication))
                        Button("privacy.chooseApp", action: chooseExcludedApplication)
                    }
                    ForEach(environment.settings.correctionExcludedApplications, id: \.self) { bundleID in
                        HStack {
                            Text(bundleID).textSelection(.enabled)
                            Spacer()
                            Button("common.delete") {
                                var next = environment.settings
                                next.correctionExcludedApplications.removeAll { $0 == bundleID }
                                environment.saveSettings(next)
                            }
                        }
                    }
                }.padding(14)
            }

            SettingsSection(title: "privacy.diagnostics") {
                SettingsRow(
                    icon: "ladybug",
                    title: "privacy.debugLogging",
                    detail: "privacy.debugRetention",
                    showsDivider: false
                ) {
                    Toggle("privacy.debugLogging", isOn: settingBinding(environment, \.debugLoggingEnabled))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }

            SettingsSection(title: "privacy.updates") {
                UpdateCheckRow(updates: environment.updates, check: environment.checkForUpdates)
            }

            SettingsSection(title: "privacy.about") {
                SettingsRow(icon: "info.circle", title: "privacy.version", showsDivider: false) {
                    Text(version)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    private var reasoningDestination: String {
        if environment.settings.reasoningProvider == "custom" {
            return URL(string: environment.settings.reasoningBaseURL)?.host ?? localized("privacy.invalidDestination")
        }
        return ReasoningProviderSupport.displayName(for: environment.settings.reasoningProvider, language: environment.settings.uiLanguage)
    }

    private var learningDestination: String {
        guard environment.settings.correctionLearningEnabled, environment.settings.historyEnabled else { return localized("privacy.off") }
        return environment.settings.useReasoningModel ? reasoningDestination : localized("privacy.learningLocalOnly")
    }

    private var audioDestination: String {
        let cloud = environment.settings.cloudTranscriptionProvider == "custom"
            ? URL(string: environment.settings.cloudTranscriptionBaseURL)?.host ?? localized("privacy.invalidDestination")
            : CloudTranscriptionSupport.displayName(for: environment.settings.cloudTranscriptionProvider, language: environment.settings.uiLanguage)
        guard environment.settings.useLocalTranscription else { return cloud }
        return environment.settings.allowCloudFallback
            ? AppLocalization.format("privacy.localWithFallback", language: environment.settings.uiLanguage, cloud)
            : localized("privacy.onDevice")
    }

    private func flowRow(_ title: LocalizedStringKey, value: String) -> some View {
        SettingsRow(icon: "arrow.up.right", title: title) {
            Text(value).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private func localized(_ key: String) -> String { AppLocalization.string(key, language: environment.settings.uiLanguage) }

    private func addExcludedApplication() {
        let value = excludedApplication.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validBundleID(value) else { return }
        var next = environment.settings
        if !next.correctionExcludedApplications.contains(value) { next.correctionExcludedApplications.append(value) }
        environment.saveSettings(next)
        excludedApplication = ""
    }

    nonisolated static func validBundleID(_ value: String) -> Bool {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.contains(".") && value.count <= 255
            && value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
                !part.isEmpty && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            }
    }

    private func chooseExcludedApplication() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url, let identifier = Bundle(url: url)?.bundleIdentifier else { return }
            excludedApplication = identifier
            addExcludedApplication()
        }
    }

    private func exportBackup() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.database]
        panel.nameFieldStringValue = "Mouthpiece-backup.sqlite"
        panel.message = localized("privacy.backup.detail")
        exporting = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { exporting = false; return }
            Task { @MainActor in
                defer { exporting = false }
                do { try await environment.backupHistory(to: url) }
                catch { environment.report(error) }
            }
        }
    }
}

private struct UpdateCheckRow: View {
    @ObservedObject var updates: UpdateController
    let check: () -> Void

    var body: some View {
        SettingsRow(icon: "arrow.triangle.2.circlepath", title: "privacy.checkForUpdates", showsDivider: false) {
            HStack(spacing: 8) {
                if !updates.isConfigured {
                    InlineStatus("privacy.updatesUnavailable", kind: .neutral)
                }
                Button("privacy.checkNow", action: check)
                    .disabled(!updates.canCheckForUpdates)
            }
        }
    }
}
