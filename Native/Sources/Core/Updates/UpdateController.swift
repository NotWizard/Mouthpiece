import Darwin
import Foundation
import OSLog
import Sparkle
import Combine

@MainActor
final class ArchitectureUpdateFeedDelegate: NSObject, SPUUpdaterDelegate {
    nonisolated static func feedURLString(architecture: String) -> String {
        "https://github.com/NotWizard/Mouthpiece/releases/latest/download/appcast-\(architecture).xml"
    }

    // P2-9: choose the appcast by HOST architecture at runtime, not by the
    // build architecture. An x86_64 build running on Apple Silicon under
    // Rosetta 2 previously fetched appcast-x64.xml forever and stranded users
    // on the translated slice with no notice; the seam below is exercised by
    // the unit test that pins both branches to their published feeds.
    nonisolated static func feedURLString(hostSupportsARM64: Bool) -> String {
        feedURLString(architecture: hostSupportsARM64 ? "arm64" : "x64")
    }

    // Two independent sysctl signals both mean "the CPU is arm64-capable":
    //   1. `hw.optional.arm64` == 1 on any Apple Silicon host (native or
    //      translated processes both see it).
    //   2. `sysctl.proc_translated` == 1 when THIS process is being translated
    //      by Rosetta 2, which is only possible on an arm64 host.
    // Either signal is sufficient, so a stranded x86_64 binary still migrates
    // to the arm64 appcast; on real Intel Macs both return 0 or ENOENT and we
    // fall back to the x64 appcast.
    nonisolated static func hostSupportsARM64() -> Bool {
        if sysctlFlag("hw.optional.arm64") == 1 { return true }
        if sysctlFlag("sysctl.proc_translated") == 1 { return true }
        return false
    }

    private nonisolated static func sysctlFlag(_ name: String) -> Int32? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return value
    }

    nonisolated static var feedURLString: String {
        feedURLString(hostSupportsARM64: hostSupportsARM64())
    }

    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        Self.feedURLString
    }

    // Sparkle invokes the updater-delegate callbacks below on the main
    // thread; the unsafe storage bridges that guarantee across the ObjC
    // protocol's nonisolated witnessing requirements.
    nonisolated(unsafe) var onValidUpdate: ((String?) -> Void)?
    nonisolated(unsafe) var onNoUpdate: (() -> Void)?

    // The update cycle's discovery callbacks, surfaced so the app can keep
    // a persistent "update available" hint alive after Sparkle's own dialog
    // is dismissed or deferred.
    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        onValidUpdate?(item.displayVersionString)
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        onNoUpdate?()
    }
}

@MainActor
final class UpdateController: ObservableObject {
    enum Activation: Equatable, Sendable {
        case disabledByEnvironment
        case missingPublicKey
        case enabled
    }

    // Shipping without a valid EdDSA key would let Sparkle fall back to
    // unauthenticated appcasts, so a missing key disables updates entirely.
    nonisolated static func activation(
        publicKey: String?,
        environment: [String: String]
    ) -> Activation {
        guard environment["MOUTHPIECE_DISABLE_UPDATES"] != "1" else {
            return .disabledByEnvironment
        }
        let key = (publicKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? .missingPublicKey : .enabled
    }

    private let feedDelegate: ArchitectureUpdateFeedDelegate?
    private let controller: SPUStandardUpdaterController?
    private var availabilityObservation: NSKeyValueObservation?
    @Published private(set) var canCheckForUpdates = false

    init(bundle: Bundle = .main) {
        switch Self.activation(
            publicKey: bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
            environment: ProcessInfo.processInfo.environment
        ) {
        case .disabledByEnvironment:
            feedDelegate = nil
            controller = nil
        case .missingPublicKey:
            Logger(subsystem: "com.mouthpiece.app", category: "updates")
                .warning("SUPublicEDKey is missing or empty; automatic updates are disabled")
            feedDelegate = nil
            controller = nil
        case .enabled:
            let feedDelegate = ArchitectureUpdateFeedDelegate()
            self.feedDelegate = feedDelegate
            let controller = SPUStandardUpdaterController(
                startingUpdater: false,
                updaterDelegate: feedDelegate,
                userDriverDelegate: nil
            )
            // The auto-download preference lives in the standard defaults
            // domain under Sparkle's own key — the same storage the update
            // window's checkbox reads and writes — so the General-page
            // toggle and Sparkle's checkbox can never disagree. Applied
            // before the updater starts so it governs the very first update
            // cycle; later toggle changes arrive via
            // applyAutoDownloadPreference(_:).
            controller.updater.automaticallyDownloadsUpdates =
                UserDefaults.standard.bool(forKey: Self.autoDownloadPreferenceKey)
            do {
                try controller.updater.start()
                self.controller = controller
            } catch {
                Logger(subsystem: "com.mouthpiece.app", category: "updates")
                    .error("Sparkle updater failed to start: \(error.localizedDescription)")
                self.controller = nil
            }
        }
        // Wired after every stored property is initialized so the weak-self
        // captures are legal in init.
        if let feedDelegate {
            feedDelegate.onValidUpdate = { [weak self] version in
                Task { @MainActor in self?.markUpdateAvailable(version) }
            }
            feedDelegate.onNoUpdate = { [weak self] in
                Task { @MainActor in self?.markUpToDate() }
            }
        }
        if let updater = controller?.updater {
            availabilityObservation = updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, change in
                let enabled = change.newValue ?? false
                Task { @MainActor in self?.canCheckForUpdates = enabled }
            }
        }
    }

    // MARK: - Availability state

    /// The display version of a pending update; nil when up to date. Very low
    /// frequency by nature, mirrored into AppEnvironment's published state so
    /// the sidebar indicator can render without polling Sparkle.
    private(set) var availableVersion: String?

    /// Fired whenever availability flips.
    var onAvailabilityChange: (() -> Void)?

    /// Records a discovered update. Callable directly in tests.
    func markUpdateAvailable(_ version: String?) {
        guard availableVersion != version else { return }
        availableVersion = version
        onAvailabilityChange?()
    }

    /// Clears the hint after a check that found nothing.
    func markUpToDate() {
        guard availableVersion != nil else { return }
        availableVersion = nil
        onAvailabilityChange?()
    }

    var isConfigured: Bool { controller != nil }

    /// Sparkle's own defaults key for the auto-download preference; shared
    /// storage keeps every control point (General-page toggle, Sparkle's
    /// in-window checkbox) in agreement.
    static let autoDownloadPreferenceKey = "SUAutomaticallyUpdate"

    /// Applies a runtime toggle change; SPUUpdater persists it to the same
    /// defaults key, so the preference survives relaunches.
    func applyAutoDownloadPreference(_ enabled: Bool) {
        controller?.updater.automaticallyDownloadsUpdates = enabled
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }
}
