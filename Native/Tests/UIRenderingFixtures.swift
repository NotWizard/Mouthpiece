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
        let visibleWindowOnly = variables["MOUTHPIECE_VISIBLE_UI_FIXTURE"] == "1"
        application.setActivationPolicy(visibleWindowOnly ? .accessory : .prohibited)
        LocalModelRuntime.testForceBundleOnly = true
        let history = try HistoryRepository(databaseURL: URL(fileURLWithPath: root).appendingPathComponent("fixture-\(UUID()).sqlite"))
        let record = try await history.save(text: "Review the Whisper project with Mei Lin.", rawText: "Review the whisper project with May Lin.")
        let sample = CorrectionSample(id: record.id, original: record.text, corrected: "Review the Whisper project with Mei Ling.", timestamp: record.timestamp, application: "Fixture Editor")
        try await history.saveCorrectionSample(sample)
        try await history.saveLearnedTerm(LearnedTerm(term: "Mei Ling", category: "name", evidence: [
            .init(sampleID: record.id, before: "Mei Lin", after: "Mei Ling")
        ]))

        let languages: [UILanguage] = visibleWindowOnly ? [.english] : [.english, .simplifiedChinese, .traditionalChinese]
        for language in languages {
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
            if variables["MOUTHPIECE_VOCABULARY_STATUS_FIXTURE"] == "1" {
                let statuses: [BailianVocabularyService.SyncStatus] = [
                    .init(phase: .idle, revision: 1, eventRevision: 1, termCount: 12),
                    .init(phase: .syncing, revision: 1, eventRevision: 2, termCount: 12),
                    .init(phase: .ready, revision: 1, eventRevision: 3, termCount: 12),
                    .init(phase: .failed, revision: 2, eventRevision: 4, termCount: 14),
                ]
                let states = VStack(spacing: 0) {
                    ForEach(Array(statuses.enumerated()), id: \.offset) { index, status in
                        VocabularySyncStatusRow(status: status, language: language, retry: {})
                        if index < statuses.count - 1 { Divider() }
                    }
                }.padding(24)
                try await render(AnyView(states), environment: environment, name: "\(prefix)-vocabulary-sync-states",
                                 scheme: .light, width: 560, height: 380, output: output)
                await environment.learning.shutdown()
                repository.flush()
                defaults.removePersistentDomain(forName: suite)
                continue
            }
            if visibleWindowOnly {
                try await renderVisibleWindow(environment: environment, defaults: defaults, output: output)
                await environment.learning.shutdown()
                repository.flush()
                defaults.removePersistentDomain(forName: suite)
                continue
            }
            try await render(AnyView(ControlPanelView().defaultAppStorage(defaults)), environment: environment,
                             name: "\(prefix)-window-860", scheme: .light, width: 860, height: 640, output: output)

            for scheme in [ColorScheme.light, .dark] {
                let suffix = scheme == .light ? "light" : "dark"
                try await render(AnyView(PrivacyDiagnosticsView()), environment: environment, name: "\(prefix)-privacy-\(suffix)", scheme: scheme, width: 740, height: 1650, output: output)
                try await render(AnyView(VocabularyRulesView()), environment: environment, name: "\(prefix)-learning-\(suffix)", scheme: scheme, width: 740, height: 1100, output: output)
            }
            try await render(AnyView(ProcessingSettingsView()), environment: environment, name: "\(prefix)-processing-compact", scheme: .light, width: 560, height: 1000, output: output)
            try await render(AnyView(PromptStudioSheet(initialTestInput: "Please review the Mouhtpiece build and Qwen ASR results.")), environment: environment, name: "\(prefix)-prompt-test", scheme: .light, width: 720, height: 570, output: output)
            try await render(AnyView(CorrectionEditor(record: record, learning: environment.learning,
                                                     initialText: "Review the Whisper project with Mei Ling.")),
                             environment: environment, name: "\(prefix)-correction-review", scheme: .light,
                             width: 600, height: 600, output: output)
            settings.useLocalTranscription = true
            environment.saveSettings(settings)
            try await render(AnyView(DictationSettingsView()), environment: environment, name: "\(prefix)-local-model", scheme: .light, width: 740, height: 700, output: output)
            let partial = TranscriptionRecord(id: 9, text: "A recovered sentence without its ending…", rawText: nil, timestamp: record.timestamp, completion: "partial")
            try await render(AnyView(HistoryCard(item: partial, onCopyProcessed: {}, onCopyOriginal: { _ in }, onDelete: {}).padding(24)), environment: environment, name: "\(prefix)-partial-history", scheme: .light, width: 740, height: 310, output: output)
            await environment.learning.shutdown()
            repository.flush()
            defaults.removePersistentDomain(forName: suite)
        }
        try await history.close()
        print("Rendered \(visibleWindowOnly ? "one visible window" : "33 isolated native fixtures") at \(output.path)")
    }

    @MainActor
    private static func renderVisibleWindow(environment: AppEnvironment, defaults: UserDefaults, output: URL) async throws {
        let root = ControlPanelView().defaultAppStorage(defaults)
            .environmentObject(environment).environment(\.locale, environment.settings.uiLanguage.locale)
            .preferredColorScheme(.light)
            .frame(minWidth: ControlPanelWindowMetrics.minimumContentSize.width,
                   minHeight: ControlPanelWindowMetrics.minimumContentSize.height)
        let controller = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.title = "Mouthpiece — isolated synthetic fixture"
        window.setContentSize(NSSize(width: 860, height: 640))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        defer { window.close() }
        try await Task.sleep(for: .seconds(2))
        controller.view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        print("visible-window frame=\(window.frame), content=\(controller.view.bounds), layout=\(window.contentLayoutRect)")
        func geometry(_ view: NSView, depth: Int) {
            guard depth < 6 else { return }
            print("visible-frame \(depth) \(type(of: view)) frame=\(view.frame)")
            for child in view.subviews { geometry(child, depth: depth + 1) }
        }
        geometry(controller.view, depth: 0)
        let bounds = controller.view.bounds
        guard let bitmap = controller.view.bitmapImageRepForCachingDisplay(in: bounds) else { fatalError("No window bitmap") }
        controller.view.cacheDisplay(in: bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { fatalError("No window PNG") }
        try data.write(to: output.appendingPathComponent("en-visible-window-860.png"))
        let screenshot = Process()
        screenshot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        screenshot.arguments = ["-x", "-l", String(window.windowNumber), output.appendingPathComponent("en-visible-window-860-screen.png").path]
        try screenshot.run()
        screenshot.waitUntilExit()
        print("visible-window screenshot exit=\(screenshot.terminationStatus)")
        if ProcessInfo.processInfo.environment["MOUTHPIECE_TOP_ONLY_FIXTURE"] == "1" { return }
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        let candidates = scrollViews(controller.view)
        for scroll in candidates {
            print("visible-scroll frame=\(scroll.convert(scroll.bounds, to: controller.view)), document=\(scroll.documentView?.bounds ?? .zero)")
        }
        guard let detail = candidates.first(where: { $0.convert($0.bounds, to: controller.view).minX > 180 }),
              let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: -10_000, wheel2: 0, wheel3: 0),
              let scrollEvent = NSEvent(cgEvent: event) else { fatalError("Missing fixture detail scroll view") }
        detail.scrollWheel(with: scrollEvent) // Direct only to this fixture; never post a system event.
        try await Task.sleep(for: .milliseconds(300))
        print("visible-scroll after=\(detail.contentView.bounds), document=\(detail.documentView?.bounds ?? .zero)")
        let bottomScreenshot = Process()
        bottomScreenshot.executableURL = screenshot.executableURL
        bottomScreenshot.arguments = ["-x", "-l", String(window.windowNumber), output.appendingPathComponent("en-visible-window-860-bottom-screen.png").path]
        try bottomScreenshot.run()
        bottomScreenshot.waitUntilExit()
        print("visible-window bottom screenshot exit=\(bottomScreenshot.terminationStatus)")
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
        let renderedBounds = host.bounds
        print("\(name): requested=\(rect.size), rendered=\(renderedBounds)")
        if name.hasSuffix("window-860") {
            func geometry(_ view: NSView, depth: Int) {
                guard depth < 6 else { return }
                print("fixture-frame \(depth) \(type(of: view)) frame=\(view.frame) bounds=\(view.bounds)")
                for child in view.subviews { geometry(child, depth: depth + 1) }
            }
            geometry(host, depth: 0)
        }
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: renderedBounds) else { fatalError("No bitmap for \(name)") }
        host.cacheDisplay(in: renderedBounds, to: bitmap)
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
