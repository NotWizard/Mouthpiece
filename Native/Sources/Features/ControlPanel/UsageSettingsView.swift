import SwiftUI

struct UsageSettingsView: View {
    @EnvironmentObject private var environment: AppEnvironment
    // Sparkle's own preference key: the General-page toggle and the checkbox
    // inside Sparkle's update window read and write the same storage, so the
    // two control points can never disagree.
    @AppStorage("SUAutomaticallyUpdate") private var automaticallyDownloadUpdates = false

    var body: some View {
        SettingsPage(title: "general.title", subtitle: "general.subtitle") {
            SettingsSection(title: "general.interface") {
                SettingsRow(icon: "globe", title: "general.language") {
                    Picker("general.language", selection: settingBinding(environment, \.uiLanguage)) {
                        Text("language.system").tag(UILanguage.system)
                        Text("language.zhHans").tag(UILanguage.simplifiedChinese)
                        Text("language.zhHant").tag(UILanguage.traditionalChinese)
                        Text("language.english").tag(UILanguage.english)
                    }
                    .labelsHidden()
                    .frame(width: 160, alignment: .trailing)
                }
                SettingsRow(icon: "circle.lefthalf.filled", title: "general.appearance", showsDivider: false) {
                    Picker("general.appearance", selection: settingBinding(environment, \.theme)) {
                        Text("appearance.system").tag(AppTheme.system)
                        Text("appearance.light").tag(AppTheme.light)
                        Text("appearance.dark").tag(AppTheme.dark)
                    }
                    .labelsHidden()
                    .frame(width: 140, alignment: .trailing)
                }
            }

            SettingsSection(title: "general.behavior") {
                SettingsRow(icon: "keyboard", title: "general.hotkey") {
                    HotkeyRecorder(value: settingBinding(environment, \.dictationKey))
                }
                SettingsRow(icon: "hand.tap", title: "general.hotkeyBehavior") {
                    Picker("general.hotkeyBehavior", selection: settingBinding(environment, \.hotkeyBehavior)) {
                        Text("hotkey.automatic").tag(HotkeyBehavior.automatic)
                        Text("hotkey.toggle").tag(HotkeyBehavior.toggle)
                        Text("hotkey.pushToTalk").tag(HotkeyBehavior.pushToTalk)
                    }
                    .labelsHidden()
                    .frame(width: 160, alignment: .trailing)
                }
                SettingsRow(icon: "power", title: "general.launchAtLogin") {
                    Toggle("general.launchAtLogin", isOn: settingBinding(environment, \.launchAtLogin))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                SettingsRow(icon: "dock.rectangle", title: "general.showInDock") {
                    Toggle("general.showInDock", isOn: dockVisibility)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                SettingsRow(icon: "menubar.rectangle", title: "general.showInMenuBar") {
                    Toggle("general.showInMenuBar", isOn: menuBarVisibility)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                SettingsRow(icon: "escape", title: "general.escapeCancels") {
                    Toggle("general.escapeCancels", isOn: settingBinding(environment, \.escapeCancelsRecording))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                SettingsRow(icon: "pause.circle", title: "general.pauseOtherMedia") {
                    Toggle("general.pauseOtherMedia", isOn: settingBinding(environment, \.pauseOtherMediaDuringDictation))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                SettingsRow(icon: "speaker.wave.2", title: "general.audioCues", showsDivider: !environment.settings.audioCuesEnabled) {
                    Toggle("general.audioCues", isOn: settingBinding(environment, \.audioCuesEnabled))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                if environment.settings.audioCuesEnabled {
                    SettingsRow(icon: "music.note", title: "general.soundPreset", showsDivider: false) {
                        HStack(spacing: 8) {
                            Picker("general.soundPreset", selection: settingBinding(environment, \.soundPreset)) {
                                ForEach(AudioCueService.presets) { preset in
                                    Text(LocalizedStringKey(preset.nameKey)).tag(preset.id)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 170, alignment: .trailing)
                            Button {
                                environment.audioCues.playStart(preset: environment.settings.soundPreset)
                            } label: {
                                Image(systemName: "play.fill")
                            }
                            .help("general.previewSound")
                            .accessibilityLabel("general.previewSound")
                        }
                    }
                }
            }

            SettingsSection(title: "general.transcriptionOutput") {
                SettingsRow(
                    icon: "text.cursor",
                    title: "general.autoPasteTranscription",
                    detail: "general.autoPasteTranscription.detail"
                ) {
                    Toggle("general.autoPasteTranscription", isOn: settingBinding(environment, \.automaticallyPasteTranscription))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                SettingsRow(
                    icon: "clipboard",
                    title: "general.keepInClipboard",
                    detail: "general.keepInClipboard.detail",
                    showsDivider: false
                ) {
                    Toggle("general.keepInClipboard", isOn: settingBinding(environment, \.keepTranscriptionInClipboard))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }

            SettingsSection(title: "general.microphone") {
                SettingsRow(icon: "mic", title: "general.inputDevice", showsDivider: false) {
                    Picker("general.inputDevice", selection: settingBinding(environment, \.selectedMicrophoneUID)) {
                        Text("general.systemDefault").tag("")
                        ForEach(environment.microphones) { device in
                            Text(device.name).tag(device.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 250, alignment: .trailing)
                }
            }

            SettingsSection(title: "general.updates") {
                SettingsRow(
                    icon: "arrow.triangle.2.circlepath",
                    title: "general.autoUpdate",
                    detail: "general.autoUpdate.detail",
                    showsDivider: false
                ) {
                    Toggle("general.autoUpdate", isOn: $automaticallyDownloadUpdates)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .onChange(of: automaticallyDownloadUpdates) { _, enabled in
                            environment.updates.applyAutoDownloadPreference(enabled)
                        }
                }
            }
        }
    }

    private var dockVisibility: Binding<Bool> {
        Binding(
            get: { environment.settings.showInDock },
            set: { visible in
                var settings = environment.settings
                settings.showInDock = visible
                if !visible, !settings.showInMenuBar {
                    settings.showInMenuBar = true
                }
                environment.saveSettings(settings)
            }
        )
    }

    private var menuBarVisibility: Binding<Bool> {
        Binding(
            get: { environment.settings.showInMenuBar },
            set: { visible in
                var settings = environment.settings
                settings.showInMenuBar = visible
                if !visible, !settings.showInDock {
                    settings.showInDock = true
                }
                environment.saveSettings(settings)
            }
        )
    }
}
