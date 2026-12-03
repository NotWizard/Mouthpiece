import SwiftUI

struct RecoveryActionAvailability: Equatable {
    let canRetry: Bool
    let canCopy: Bool
    let canSave: Bool

    init(snapshot: RecoverySnapshot, busy: Bool, historyEnabled: Bool, route: RecoveryRoute?, now: Date) {
        let active = now < snapshot.expiresAt && !busy
        let preview = snapshot.phase == .preview && !(snapshot.previewText ?? "").isEmpty
        canRetry = active && snapshot.phase == .available && route != nil
        canCopy = active && preview
        canSave = active && preview && historyEnabled && snapshot.savedRecordID == nil
    }
}

struct RecordingRecoveryNotice: View {
    let snapshot: RecoverySnapshot
    let open: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform").accessibilityHidden(true)
            Text(snapshot.phase == .preview ? "recovery.previewReady"
                 : snapshot.phase == .transcribing ? "recovery.transcribing" : "recovery.available")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("recovery.open", action: open)
        }
        .padding(12)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).stroke(Color(nsColor: .separatorColor), lineWidth: 0.5) }
        .frame(maxWidth: 560)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }
}

struct RecordingRecoverySheet: View {
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        RecordingRecoveryContent(
            snapshot: environment.recovery, routes: environment.recoveryRoutes,
            error: environment.recoveryError, busy: environment.recoveryBusy,
            historyEnabled: environment.settings.historyEnabled, language: environment.settings.uiLanguage,
            loadRoutes: environment.loadRecoveryRoutes, retry: environment.retryRecovery,
            save: environment.saveRecoveryPreview, copy: environment.copyRecoveryPreview,
            discard: environment.discardRecovery, close: { dismiss() }
        )
        .environment(\.locale, environment.settings.uiLanguage.locale)
        .task(id: environment.recovery?.id) { environment.loadRecoveryRoutes() }
    }
}

struct RecordingRecoveryContent: View {
    let snapshot: RecoverySnapshot?
    let routes: [RecoveryRoute]
    let error: String?
    let busy: Bool
    let historyEnabled: Bool
    let language: UILanguage
    let loadRoutes: () -> Void
    let retry: (RecoveryRoute) -> Void
    let save: () -> Void
    let copy: () -> Void
    let discard: () -> Void
    let close: () -> Void
    @State private var selectedRouteID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("recovery.title").font(.title2)
            if let snapshot {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    content(snapshot, now: context.date)
                }
            } else {
                Text("recovery.expired").foregroundStyle(.secondary)
                Spacer()
            }
            HStack {
                if snapshot != nil {
                    Button("recovery.discard", role: .destructive, action: discard)
                }
                Spacer()
                Button("common.close", action: close).keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 620, height: 620)
        .onChange(of: snapshot?.id) { _, _ in selectedRouteID = nil }
        .onChange(of: routes) { _, choices in
            if !choices.contains(where: { $0.id == selectedRouteID }) { selectedRouteID = nil }
        }
    }

    private func content(_ snapshot: RecoverySnapshot, now: Date) -> some View {
        let route = routes.first { $0.id == selectedRouteID }
        let availability = RecoveryActionAvailability(snapshot: snapshot, busy: busy,
            historyEnabled: historyEnabled, route: route, now: now)
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("recovery.memoryOnly").font(.callout).foregroundStyle(.secondary)
                Text(AppLocalization.format("recovery.duration", language: language, Int(snapshot.durationSeconds.rounded())))
                Text(AppLocalization.format("recovery.remaining", language: language,
                    max(0, Int(snapshot.expiresAt.timeIntervalSince(now).rounded(.up)))))
                    .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                if snapshot.isPartial {
                    Label("recovery.partial", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if snapshot.phase != .preview, !snapshot.failureMessage.isEmpty {
                    Text(snapshot.failureMessage).textSelection(.enabled).font(.callout)
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red).textSelection(.enabled)
                }
                if now >= snapshot.expiresAt {
                    Text("recovery.expired").foregroundStyle(.secondary)
                } else if snapshot.phase == .preview, let preview = snapshot.previewText {
                    Text("recovery.preview").font(.headline)
                    Text("recovery.previewHelp").font(.caption).foregroundStyle(.secondary)
                    Text(preview).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12).background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                    HStack {
                        Button("recovery.copy", action: copy).disabled(!availability.canCopy)
                        Button(snapshot.savedRecordID == nil ? "recovery.save" : "recovery.saved", action: save)
                            .disabled(!availability.canSave)
                        if busy { ProgressView().controlSize(.small) }
                    }
                    if !historyEnabled { Text("recovery.historyDisabled").font(.caption).foregroundStyle(.secondary) }
                } else if snapshot.phase == .transcribing {
                    HStack { ProgressView().controlSize(.small); Text("recovery.transcribing") }
                    if let activeRoute = snapshot.route { routeDetails(activeRoute) }
                } else {
                    Text("recovery.route").font(.headline)
                    Picker("recovery.route", selection: $selectedRouteID) {
                        Text("recovery.chooseRoute").tag(Optional<String>.none)
                        ForEach(routes) { choice in
                            Text(verbatim: "\(choice.provider) · \(choice.model)").tag(Optional(choice.id))
                        }
                    }
                    .labelsHidden().frame(maxWidth: .infinity).disabled(busy)
                    if let route { routeDetails(route) }
                    if routes.isEmpty { Text("recovery.noRoutes").font(.callout).foregroundStyle(.secondary) }
                    Text("recovery.retryHelp").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("recovery.retry") { if let route { retry(route) } }
                            .disabled(!availability.canRetry)
                        Button("recovery.refreshRoutes", action: loadRoutes).disabled(busy)
                        if busy { ProgressView().controlSize(.small) }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func routeDetails(_ route: RecoveryRoute) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(route.kind == .local ? "recovery.localRoute" : "recovery.cloudRoute",
                  systemImage: route.kind == .local ? "desktopcomputer" : "network")
            Text(verbatim: "\(route.provider) · \(route.model)").textSelection(.enabled)
            if route.kind == .cloud {
                Text(AppLocalization.format("recovery.destination", language: language, route.host))
                    .textSelection(.enabled)
            }
        }.font(.callout)
    }
}
