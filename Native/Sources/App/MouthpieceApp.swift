import AppKit
import SwiftUI

struct ControlPanelActivationState {
    var showInDock = true
    var isPresenting = false

    func policy(panelIsVisible: Bool) -> NSApplication.ActivationPolicy {
        showInDock || isPresenting || panelIsVisible ? .regular : .accessory
    }
}

@MainActor
enum ControlPanelWindowAccess {
    static let id = "control-panel"
    static var open: OpenWindowAction?
    private static weak var window: NSWindow?
    private static var activation = ControlPanelActivationState()
    private static var frontmostTask: Task<Void, Never>?
    private static let closeObserver = NotificationCenter.default.addObserver(
        forName: NSWindow.willCloseNotification,
        object: nil,
        queue: .main
    ) { notification in
        guard let closed = notification.object as? NSWindow else { return }
        MainActor.assumeIsolated {
            guard closed === window else { return }
            frontmostTask?.cancel()
            frontmostTask = nil
            activation.isPresenting = false
            // AppKit sends willClose before the window's visibility changes.
            if !activation.showInDock { applyPolicy(panelIsVisible: false) }
        }
    }

    static func register(_ window: NSWindow) {
        _ = closeObserver
        self.window = window
        applyPolicy(panelIsVisible: panelIsVisible)
        if activation.isPresenting { assertFrontmost() }
    }

    static func updateDockPreference(_ showInDock: Bool) {
        activation.showInDock = showInDock
        applyPolicy(panelIsVisible: panelIsVisible)
    }

    static func present() {
        frontmostTask?.cancel()
        activation.isPresenting = true
        applyPolicy(panelIsVisible: panelIsVisible)
        NSApp.unhide(nil)
        if let window, window.isMiniaturized {
            window.deminiaturize(nil)
        } else if window?.isVisible != true, let open {
            open(id: id)
        }
        assertFrontmost()
        // Spotlight and status-menu dismissal can win the initial focus request.
        frontmostTask = Task { @MainActor in
            for delay in [Duration.milliseconds(80), .milliseconds(100)] {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                assertFrontmost()
            }
            frontmostTask = nil
            activation.isPresenting = false
            applyPolicy(panelIsVisible: panelIsVisible)
        }
    }

    private static var panelIsVisible: Bool {
        window?.isVisible == true && window?.isMiniaturized == false && !NSApp.isHidden
    }

    private static func applyPolicy(panelIsVisible: Bool) {
        let policy = activation.policy(panelIsVisible: panelIsVisible)
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    private static func assertFrontmost() {
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

@main
struct MouthpieceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var environment = AppEnvironment(bootstrap: !AppEnvironment.isTestHost)

    var body: some Scene {
        Window("Mouthpiece", id: ControlPanelWindowAccess.id) {
            if AppEnvironment.isTestHost {
                EmptyView()
            } else {
            ControlPanelView()
                .environmentObject(environment)
                .environment(\.locale, locale)
                .preferredColorScheme(colorScheme)
                .frame(
                    minWidth: environment.settings.onboardingCompleted
                        ? ControlPanelWindowMetrics.minimumContentSize.width : 760,
                    minHeight: environment.settings.onboardingCompleted
                        ? ControlPanelWindowMetrics.minimumContentSize.height : 560
                )
            }
        }
        .defaultSize(width: 1040, height: 700)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unifiedCompact)
    }

    private var locale: Locale {
        switch environment.settings.uiLanguage {
        case .simplifiedChinese: Locale(identifier: "zh-Hans")
        case .traditionalChinese: Locale(identifier: "zh-Hant")
        case .english: Locale(identifier: "en")
        case .system: .current
        }
    }

    private var colorScheme: ColorScheme? {
        switch environment.settings.theme {
        case .light: .light
        case .dark: .dark
        case .system: nil
        }
    }
}
