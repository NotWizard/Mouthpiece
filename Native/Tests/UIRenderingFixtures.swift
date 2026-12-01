#if MOUTHPIECE_UI_RENDER_FIXTURE
import AppKit
import SwiftUI
@testable import Mouthpiece

/// Standalone, offscreen acceptance fixture. Never bootstraps the installed app,
/// reads its preferences or credentials, records audio, or touches a pasteboard.
@main
struct UIRenderingFixtures {
    @MainActor
    static func main() async throws {
        let variables = ProcessInfo.processInfo.environment
        guard variables["MOUTHPIECE_TEST_HOST"] == "1", variables["MOUTHPIECE_UI_FIXTURE"] == "1",
              variables["MOUTHPIECE_DISABLE_UPDATES"] == "1", let root = variables["MOUTHPIECE_DATA_ROOT"] else {
            fatalError("UI fixtures require explicit isolated test-host configuration")
        }
        let output = URL(fileURLWithPath: root).appendingPathComponent("renders", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        LocalModelRuntime.testForceBundleOnly = true
        let history = try HistoryRepository(databaseURL: URL(fileURLWithPath: root).appendingPathComponent("fixture-\(UUID()).sqlite"))
        let record = try await history.save(text: "Review the Whisper project with Mei Lin.", rawText: "Review the whisper project with May Lin.")
        let sample = CorrectionSample(id: record.id, original: record.text, corrected: "Review the Whisper project with Mei Ling.", timestamp: record.timestamp, application: "Fixture Editor")
        try await history.saveCorrectionSample(sample)
        try await history.saveLearnedTerm(LearnedTerm(term: "Mei Ling", category: "name", evidence: [
            .init(sampleID: record.id, before: "Mei Lin", after: "Mei Ling")
        ]))

        for language in [UILanguage.english, .simplifiedChinese, .traditionalChinese] {
            let suite = "Mouthpiece.UIFixture.\(UUID())"
            let defaults = UserDefaults(suiteName: suite)!
            let repository = SettingsRepository(defaults: defaults)
            var settings = AppSettings()
            settings.uiLanguage = language
            settings.onboardingCompleted = true
            settings.correctionLearningEnabled = true
            settings.correctionExcludedApplications = ["com.example.private-editor"]
            settings.reasoningProvider = "gemini"
            settings.reasoningModel = "gemini-2.0-flash"
            try repository.save(settings)
            let environment = AppEnvironment(bootstrap: false, settingsRepository: repository)
            try await environment.learning.configure(history: history) { _, _, _ in [] }
            let prefix = language.localizationIdentifier!

            defaults.set("privacy", forKey: "controlPanel.selectedSection")
            try await render(AnyView(ControlPanelView().defaultAppStorage(defaults)), environment: environment,
                             name: "\(prefix)-window-860", scheme: .light, width: 860, height: 640, output: output)

            for scheme in [ColorScheme.light, .dark] {
                let suffix = scheme == .light ? "light" : "dark"
                try await render(AnyView(PrivacyDiagnosticsView()), environment: environment, name: "\(prefix)-privacy-\(suffix)", scheme: scheme, width: 740, height: 1650, output: output)
                try await render(AnyView(VocabularyRulesView()), environment: environment, name: "\(prefix)-learning-\(suffix)", scheme: scheme, width: 740, height: 1100, output: output)
            }
            try await render(AnyView(ProcessingSettingsView()), environment: environment, name: "\(prefix)-processing-compact", scheme: .light, width: 560, height: 1000, output: output)
            try await render(AnyView(PromptStudioSheet(initialTestInput: "Please review the Mouhtpiece build and Qwen ASR results.")), environment: environment, name: "\(prefix)-prompt-test", scheme: .light, width: 720, height: 570, output: output)
            settings.useLocalTranscription = true
            environment.saveSettings(settings)
            try await render(AnyView(DictationSettingsView()), environment: environment, name: "\(prefix)-local-model", scheme: .light, width: 740, height: 700, output: output)
            let partial = TranscriptionRecord(id: 9, text: "A recovered sentence without its ending…", rawText: nil, timestamp: record.timestamp, completion: "partial")
            try await render(AnyView(HistoryCard(item: partial, onCopyProcessed: {}, onCopyOriginal: { _ in }, onDelete: {}).padding(24)), environment: environment, name: "\(prefix)-partial-history", scheme: .light, width: 740, height: 310, output: output)
            await environment.learning.shutdown()
            repository.flush()
            defaults.removePersistentDomain(forName: suite)
        }
        print("Rendered 27 isolated native fixtures at \(output.path)")
    }

    @MainActor
    private static func render(_ view: AnyView, environment: AppEnvironment, name: String, scheme: ColorScheme,
                               width: CGFloat, height: CGFloat, output: URL) async throws {
        let root = view.environmentObject(environment).environment(\.locale, environment.settings.uiLanguage.locale)
            .frame(width: width, height: height).background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, scheme)
        let host = NSHostingView(rootView: root)
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        window.contentView = host
        host.frame = rect
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: rect) else { fatalError("No bitmap for \(name)") }
        host.cacheDisplay(in: rect, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { fatalError("No PNG for \(name)") }
        try data.write(to: output.appendingPathComponent(name + ".png"))
        let tree = accessibilityTree(host)
        try JSONSerialization.data(withJSONObject: tree, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent(name + "-accessibility.json"))
        window.close()
    }

    @MainActor
    private static func accessibilityTree(_ root: NSObject) -> [[String: String]] {
        var result: [[String: String]] = []
        var visited = Set<ObjectIdentifier>()
        func attribute(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue()
        }
        func visit(_ object: NSObject, depth: Int) {
            guard depth < 20, result.count < 500, visited.insert(ObjectIdentifier(object)).inserted else { return }
            var row: [String: String] = [:]
            for name in ["accessibilityRole", "accessibilityLabel", "accessibilityValue", "accessibilityHelp", "accessibilityPlaceholderValue"] {
                if let value = attribute(object, name), !(value is NSArray) { row[name] = String(describing: value) }
            }
            if !row.isEmpty { result.append(row) }
            for child in attribute(object, "accessibilityChildren") as? [NSObject] ?? [] { visit(child, depth: depth + 1) }
        }
        visit(root, depth: 0)
        return result
    }
}
#endif
