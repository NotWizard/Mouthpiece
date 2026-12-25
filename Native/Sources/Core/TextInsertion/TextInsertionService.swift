import AppKit
import ApplicationServices
import Carbon.HIToolbox

struct ClipboardSnapshot: Sendable {
    let items: [[NSPasteboard.PasteboardType: Data]]
    let changeCount: Int
}

enum TextInsertionOutcome: Equatable, Sendable {
    case confirmedAccessibility
    case pasteEventSent

}

// Pasteboard providers may synchronously supply even plain text. A timed-out
// read keeps its slot until it really returns; no queued work or late writes.
final class ClipboardSnapshotReader: @unchecked Sendable {
    typealias Read = @Sendable (String) -> ClipboardSnapshot?
    static let shared = ClipboardSnapshotReader()
    private let slots: DispatchSemaphore
    private let timeout: DispatchTimeInterval
    private let read: Read

    init(maxConcurrent: Int = 2, timeout: DispatchTimeInterval = .milliseconds(500),
         read: @escaping Read = ClipboardSnapshotReader.systemRead) {
        slots = DispatchSemaphore(value: max(1, maxConcurrent))
        self.timeout = timeout
        self.read = read
    }

    func snapshot(named name: String) async throws -> ClipboardSnapshot {
        try Task.checkCancellation()
        guard tryAcquireSlot() else { throw TextInsertionError.clipboardUnavailable }
        let request = Request()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard request.install(continuation) else { slots.signal(); return }
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    defer { slots.signal() }
                    guard !request.isFinished else { return }
                    let value = autoreleasepool { read(name) }
                    if let value { request.finish(.success(value)) }
                    else { request.finish(.failure(TextInsertionError.clipboardUnavailable)) }
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                    request.finish(.failure(TextInsertionError.clipboardUnavailable))
                }
            }
        } onCancel: {
            request.finish(.failure(CancellationError()))
        }
    }

    private func tryAcquireSlot() -> Bool {
        slots.wait(timeout: .now()) == .success
    }

    static func systemRead(_ name: String) -> ClipboardSnapshot? {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name(name))
        let count = pasteboard.changeCount
        guard let items = TextInsertionService.boundedSnapshot(of: pasteboard),
              count == pasteboard.changeCount else { return nil }
        return ClipboardSnapshot(items: items, changeCount: count)
    }

    private final class Request: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<ClipboardSnapshot, Error>?
        private var continuation: CheckedContinuation<ClipboardSnapshot, Error>?

        var isFinished: Bool {
            lock.lock()
            defer { lock.unlock() }
            return result != nil
        }

        func install(_ continuation: CheckedContinuation<ClipboardSnapshot, Error>) -> Bool {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
                return false
            }
            self.continuation = continuation
            lock.unlock()
            return true
        }

        func finish(_ result: Result<ClipboardSnapshot, Error>) {
            lock.lock()
            guard self.result == nil else { lock.unlock(); return }
            self.result = result
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(with: result)
        }
    }
}

extension NSPasteboard {
    // http://nspasteboard.org/ — clipboard managers (Alfred, Paste, Raycast,
    // Maccy, …) treat any of these marker types as "do not retain in history"
    // signals. AppKit has no first-party concealed flag, so this community
    // convention is the only way to keep dictation content off long-lived
    // clipboard-manager stores.
    static let concealedTranscriptType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    static let transientTranscriptType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    // Every transcript write in the app funnels through this helper so the
    // markers cannot be forgotten at a call site; the marker payload is empty
    // Data, only the presence of the type matters per the convention.
    // `transient` also stamps TransientType for the paste-then-restore fast
    // path where the transcript is on the clipboard for <1 s.
    // Implementation uses NSPasteboardItem + writeObjects (the same shape
    // `restore()` below uses) so all types are declared atomically — Apple's
    // NSPasteboard.setData docs require declared types, and the recommended
    // modern write path is a single writeObjects call.
    @discardableResult
    func writeTranscriptText(_ text: String, transient: Bool = false) -> Bool {
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string),
              item.setData(Data(), forType: Self.concealedTranscriptType),
              !transient || item.setData(Data(), forType: Self.transientTranscriptType) else { return false }
        clearContents()
        return writeObjects([item])
    }
}

struct TextInsertionTarget: Equatable, @unchecked Sendable {
    enum FieldProtection: Sendable { case ordinary, protected, unknown }

    let processIdentifier: pid_t
    let bundleIdentifier: String?
    let applicationName: String
    let focusedElement: AXUIElement?
    let fieldProtection: FieldProtection

    init(
        processIdentifier: pid_t,
        bundleIdentifier: String?,
        applicationName: String,
        focusedElement: AXUIElement? = nil,
        fieldProtection: FieldProtection = .ordinary
    ) {
        self.processIdentifier = processIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.applicationName = applicationName
        self.focusedElement = focusedElement
        self.fieldProtection = fieldProtection
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.processIdentifier == rhs.processIdentifier
            && lhs.bundleIdentifier == rhs.bundleIdentifier
            && lhs.applicationName == rhs.applicationName
            && lhs.fieldProtection == rhs.fieldProtection
    }
}

enum TextInsertionError: LocalizedError {
    case targetUnavailable
    case blockedSensitiveApplication(String)
    case accessibilityPermissionDenied
    case targetBusy(String)
    case protectedField
    case secureInputActive
    case insertionFailed(AXError)
    case clipboardUnavailable

    var errorDescription: String? {
        switch self {
        case .targetUnavailable: "The application that started dictation is no longer available."
        case .blockedSensitiveApplication(let name): "Text insertion is disabled for \(name)."
        case .accessibilityPermissionDenied: "Accessibility permission is required to insert text."
        case .targetBusy(let name): "\(name) is busy and could not accept text. Try again."
        case .protectedField: "A protected input field blocked delivery."
        case .secureInputActive: "Secure keyboard input blocked automatic delivery."
        case .insertionFailed(let error): "Text insertion failed with Accessibility error \(error.rawValue)."
        case .clipboardUnavailable: "The current clipboard cannot be temporarily replaced safely. Clear or copy it elsewhere before trying again."
        }
    }
}

// P2-10: the single sensitive-app decision for one dictation session. The rule
// used to be re-derived at every sink with a different formula — insert(),
// DictationCoordinator.stop() and ReasoningService.shouldCallModel() each had
// their own — so the sinks drifted apart: a transcript dictated into a password
// manager was still persisted to SQLite (and described in the debug log)
// whenever the user left "block insertion" off. Every sink now reads its answer
// from one value, built once from the target captured at session start.
struct SensitivityGate: Sendable {
    // Nothing captured yet, or the session was torn down: no sink is gated.
    static let inactive = SensitivityGate(target: nil, settings: AppSettings())

    // The captured frontmost app matched the sensitive list and the user left
    // the master protection switch on. Every decision below derives from it.
    let isProtectedSession: Bool
    private let settings: AppSettings

    init(target: TextInsertionTarget?, settings: AppSettings) {
        isProtectedSession = settings.sensitiveAppProtectionEnabled
            && target.map { TextInsertionService.isSensitive($0) } == true
        self.settings = settings
    }

    // Unchanged semantics: master switch plus the per-policy insertion toggle.
    var blocksInsertion: Bool { isProtectedSession && settings.sensitiveAppBlockInsertion }

    // History rows and any transcript-bearing log metadata. Deliberately has no
    // per-policy opt-out: keeping a password field on disk is never intended,
    // and pre-fix this only held as a side effect of the insertion gate
    // throwing first, which is exactly how the leak went unnoticed.
    var blocksPersistence: Bool { isProtectedSession }

    // Cloud round-trip for cleanup/translation, which the user can opt into.
    // Pre-fix this one branch ignored the master switch, so the sinks disagreed
    // in both directions; the switch now governs all of them uniformly.
    var blocksCloudReasoning: Bool {
        isProtectedSession && !settings.allowSensitiveAppCloudReasoning
    }
}

@MainActor
final class TextInsertionService {
    private let clipboardReader: ClipboardSnapshotReader
    private let transcriptPasteboard: NSPasteboard
    private var clipboardReadGeneration = 0
    private var lastExternalApplication: NSRunningApplication?
    private nonisolated(unsafe) var activationObserver: NSObjectProtocol?
    // Test seam: the only public way to detect Secure Input (Apple TN2150) is
    // this global HIToolbox flag, which no test can turn on; injecting it keeps
    // the paste gate coverable. Production always uses the real API.
    var secureInputActive: () -> Bool = { IsSecureEventInputEnabled() }
    #if DEBUG
    // Test seam (P2-10): the captured target is whatever app happens to be
    // frontmost while the suite runs, so no test can exercise the sensitive-app
    // sinks deterministically. DEBUG-only, so release builds always take the
    // real NSWorkspace / AX capture in captureTarget().
    var capturedTargetOverride: (() -> TextInsertionTarget?)?
    // Test seam (P2-5): insert() guards on AXIsProcessTrusted() (false on CI)
    // before it can reach the AX/paste pipeline, so a coordinator session that
    // must run insertion to reach .completed cannot be driven deterministically
    // in tests. When set, insert() delegates here and returns; DEBUG-only, so
    // release builds always run the real AX/paste implementation below.
    var insertOverride: ((String, TextInsertionTarget, AppSettings) async throws -> Void)?
    var insertOverrideOutcome = TextInsertionOutcome.confirmedAccessibility
    #endif

    init(clipboardReader: ClipboardSnapshotReader = .shared, transcriptPasteboard: NSPasteboard = .general) {
        self.clipboardReader = clipboardReader
        self.transcriptPasteboard = transcriptPasteboard
        rememberExternalApplication(NSWorkspace.shared.frontmostApplication)
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication else { return }
            Task { @MainActor in self?.rememberExternalApplication(application) }
        }
    }

    deinit {
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
    }

    // Secure Event Input is system-wide and can outlive a focus change. Never
    // latch it onto the recording target. Only wait on the exceptional path.
    func validateOutputContext(for target: TextInsertionTarget?, settings: AppSettings) async throws {
        if target?.fieldProtection == .protected { throw TextInsertionError.protectedField }
        if secureInputActive() { try await Task.sleep(for: .milliseconds(120)) }
        let current = await captureTarget()
        try Task.checkCancellation()
        if current?.fieldProtection == .protected { throw TextInsertionError.protectedField }
        if let current, SensitivityGate(target: current, settings: settings).blocksInsertion {
            throw TextInsertionError.blockedSensitiveApplication(current.applicationName)
        }
        if secureInputActive() { throw TextInsertionError.secureInputActive }
    }

    func copyToClipboard(_ text: String, isAuthorized: @Sendable () -> Bool) throws {
        try Task.checkCancellation()
        guard isAuthorized() else { throw CancellationError() }
        if secureInputActive() { throw TextInsertionError.secureInputActive }
        try keepTranscript(text)
    }

    // No keyboard events, AX writes or delayed retries. Recheck the actual
    // field before retaining text when the system-wide keyboard flag is set.
    func copyForManualPaste(_ text: String, from target: TextInsertionTarget?,
                            isAuthorized: @Sendable () -> Bool) async throws {
        try Task.checkCancellation()
        guard isAuthorized() else { throw CancellationError() }
        let changeCount = transcriptPasteboard.changeCount
        guard let target, target.fieldProtection == .ordinary, !Self.isSensitive(target),
              let current = await captureTarget(), current.fieldProtection == .ordinary, !Self.isSensitive(current) else {
            throw TextInsertionError.protectedField
        }
        try Task.checkCancellation()
        guard isAuthorized() else { throw CancellationError() }
        guard transcriptPasteboard.changeCount == changeCount else { throw TextInsertionError.clipboardUnavailable }
        try keepTranscript(text)
    }

    private func keepTranscript(_ text: String) throws {
        discardPendingRestore()
        guard transcriptPasteboard.writeTranscriptText(text) else { throw TextInsertionError.clipboardUnavailable }
    }

    func captureTarget() async -> TextInsertionTarget? {
        #if DEBUG
        if let capturedTargetOverride { return capturedTargetOverride() }
        #endif
        let frontmost = NSWorkspace.shared.frontmostApplication
        if isExternalApplication(frontmost) { rememberExternalApplication(frontmost) }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        // Mouthpiece frontmost means a real window of ours is key (control panel,
        // prompt-studio test): dictate into our own focused field instead of
        // leaking the transcript into the previously active app.
        let candidate = isExternalApplication(frontmost)
            ? frontmost
            : (frontmost?.processIdentifier == ownPID ? frontmost : lastExternalApplication)
        guard let app = candidate,
              isExternalApplication(app) || app.processIdentifier == ownPID else {
            return nil
        }
        // In-process AX requests short-circuit and run AppKit's accessibility
        // handlers on the calling (background) thread, which is unsafe; the
        // self-target insertion uses the paste path and needs no element.
        if app.processIdentifier == ownPID {
            return TextInsertionTarget(
                processIdentifier: app.processIdentifier,
                bundleIdentifier: app.bundleIdentifier,
                applicationName: app.localizedName ?? app.bundleIdentifier ?? "Unknown App",
                focusedElement: nil,
                fieldProtection: (NSApp.keyWindow?.firstResponder as? NSTextView)?.delegate is NSSecureTextField ? .protected : .ordinary
            )
        }
        // Never block the main thread on AX messaging: a hung target app makes
        // the synchronous call spin HIServices exception machinery on this
        // thread, which poisons the Swift concurrency executor state and leads
        // to delayed EXC_BAD_ACCESS crashes in unrelated @MainActor code.
        let focused = await Self.currentFocusedElement(processIdentifier: app.processIdentifier)
        let protection = await Self.fieldProtection(of: focused.element)
        return TextInsertionTarget(
            processIdentifier: app.processIdentifier,
            bundleIdentifier: app.bundleIdentifier,
            applicationName: app.localizedName ?? app.bundleIdentifier ?? "Unknown App",
            focusedElement: focused.element,
            fieldProtection: protection
        )
    }

    nonisolated static func fieldProtection(of element: AXUIElement?) async -> TextInsertionTarget.FieldProtection {
        guard let element else { return .unknown }
        let box = AXElementBox(element: element)
        return await raceWithTimeout(.milliseconds(700)) { () -> TextInsertionTarget.FieldProtection in
            AXUIElementSetMessagingTimeout(box.element, 0.3)
            var subrole: CFTypeRef?
            let roleStatus = AXUIElementCopyAttributeValue(box.element, kAXSubroleAttribute as CFString, &subrole)
            if subrole as? String == kAXSecureTextFieldSubrole { return .protected }
            var protected: CFTypeRef?
            let contentStatus = AXUIElementCopyAttributeValue(box.element, "AXProtectedContent" as CFString, &protected)
            if protected as? Bool == true { return .protected }
            // Ordinary fields often omit both optional attributes. An AX
            // transport failure, unlike an absent attribute, proves nothing.
            let valid: [AXError] = [.success, .attributeUnsupported, .noValue]
            return valid.contains(roleStatus) && valid.contains(contentStatus) ? .ordinary : .unknown
        } ?? .unknown
    }

    private func rememberExternalApplication(_ application: NSRunningApplication?) {
        guard isExternalApplication(application) else { return }
        lastExternalApplication = application
    }

    private func isExternalApplication(_ application: NSRunningApplication?) -> Bool {
        guard let application else { return false }
        return Self.isExternalApplication(
            processIdentifier: application.processIdentifier,
            bundleIdentifier: application.bundleIdentifier,
            currentProcessIdentifier: ProcessInfo.processInfo.processIdentifier,
            currentBundleIdentifier: Bundle.main.bundleIdentifier,
            isTerminated: application.isTerminated
        )
    }

    nonisolated static func isExternalApplication(
        processIdentifier: pid_t,
        bundleIdentifier: String?,
        currentProcessIdentifier: pid_t,
        currentBundleIdentifier: String?,
        isTerminated: Bool
    ) -> Bool {
        guard !isTerminated, processIdentifier != currentProcessIdentifier else { return false }
        guard let currentBundleIdentifier else { return true }
        return bundleIdentifier != currentBundleIdentifier
    }

    @discardableResult
    func insert(
        _ text: String,
        into target: TextInsertionTarget,
        settings: AppSettings
    ) async throws -> TextInsertionOutcome {
        if SensitivityGate(target: target, settings: settings).blocksInsertion {
            throw TextInsertionError.blockedSensitiveApplication(target.applicationName)
        }
        try Task.checkCancellation()
        if target.fieldProtection == .protected { throw TextInsertionError.protectedField }
        if secureInputActive() { throw TextInsertionError.secureInputActive }
        #if DEBUG
        if let insertOverride {
            try await insertOverride(text, target, settings)
            return insertOverrideOutcome
        }
        #endif
        guard let application = NSRunningApplication(processIdentifier: target.processIdentifier) else {
            throw TextInsertionError.targetUnavailable
        }
        guard AXIsProcessTrusted() else {
            throw TextInsertionError.accessibilityPermissionDenied
        }

        // In-process AX SetValue runs the AppKit handler (NSTextView/TSM
        // mutation) on the calling background thread and trips the main-queue
        // assertion; paste is delivered through the main event loop instead.
        if target.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            try await paste(text, into: target, keepTranscript: settings.keepTranscriptionInClipboard)
            return .pasteEventSent
        }

        if try await insertViaAccessibilityPreferringLiveFocus(text, into: target) { return .confirmedAccessibility }

        try Task.checkCancellation()
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
            application.activate(options: [.activateIgnoringOtherApps])
            for _ in 0..<20 {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier { break }
                try await Task.sleep(for: .milliseconds(30))
            }
            if try await insertViaAccessibilityPreferringLiveFocus(text, into: target) { return .confirmedAccessibility }
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else {
            throw TextInsertionError.targetBusy(target.applicationName)
        }

        try await paste(text, into: target, keepTranscript: settings.keepTranscriptionInClipboard)
        return .pasteEventSent
    }

    // The captured `target.focusedElement` is a snapshot taken when dictation
    // started. If the user clicks another field in the same app while dictating,
    // that stale element usually still is a writable text control, so trying it
    // first wrote the transcript into the field the user had LEFT (audit P1-4).
    // Live focus is therefore authoritative and the captured element is only a
    // fallback for when the live read itself fails (no element, .apiDisabled,
    // timeout) — a live element that merely refuses the write (GPU terminals
    // report AXGroup) must fall through to paste, not to the stale element.
    //
    // Internal (not private) so tests can drive this ordering without a live AX
    // session; both closures default to the real AX calls.
    func insertViaAccessibilityPreferringLiveFocus(
        _ text: String,
        into target: TextInsertionTarget,
        readFocusedElement: @MainActor (pid_t) async -> (element: AXUIElement?, error: AXError) = {
            await TextInsertionService.currentFocusedElement(processIdentifier: $0)
        },
        write: @MainActor (String, AXElementBox?) async -> AXInsertOutcome = {
            await TextInsertionService.insertViaAccessibility($0, on: $1?.element)
        }
    ) async throws -> Bool {
        let live = await readFocusedElement(target.processIdentifier)
        try Task.checkCancellation()
        if await Self.fieldProtection(of: live.element) == .protected { throw TextInsertionError.protectedField }
        try Task.checkCancellation()
        if secureInputActive() { throw TextInsertionError.secureInputActive }
        switch await write(text, live.element.map(AXElementBox.init(element:))) {
        case .inserted: return true
        case .denied: throw TextInsertionError.accessibilityPermissionDenied
        case .notInserted: break
        }

        try Task.checkCancellation()
        if live.element == nil || live.error != .success {
            if await Self.fieldProtection(of: target.focusedElement) == .protected { throw TextInsertionError.protectedField }
            try Task.checkCancellation()
            if secureInputActive() { throw TextInsertionError.secureInputActive }
            switch await write(text, target.focusedElement.map(AXElementBox.init(element:))) {
            case .inserted: return true
            case .denied: throw TextInsertionError.accessibilityPermissionDenied
            case .notInserted: break
            }
        }
        if live.error == .apiDisabled {
            throw TextInsertionError.accessibilityPermissionDenied
        }
        return false
    }

    // Internal (not private) so the insertViaAccessibilityPreferringLiveFocus
    // seam can carry an element across the main-actor boundary the way the rest
    // of this file does: AXUIElement is not Sendable.
    struct AXElementBox: @unchecked Sendable {
        let element: AXUIElement
    }

    // Internal (not private) so tests can assert on the AX outcome reduction.
    enum AXInsertOutcome: Sendable {
        case inserted
        case denied
        case notInserted
    }

    // A timed-out operation must not dispatch a late AX write.
    final class AXWriteAttempt: @unchecked Sendable {
        private let lock = NSLock()
        private var expired = false

        func beginWrite() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !expired else { return false }
            return true
        }

        func expire() -> AXInsertOutcome {
            lock.lock()
            defer { lock.unlock() }
            expired = true
            return .notInserted
        }
    }

    private final class ResumeGate: @unchecked Sendable {
        private var claimed = false
        private let lock = NSLock()

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }

    private struct FocusedResult: @unchecked Sendable {
        let element: AXUIElement?
        let error: AXError
    }

    // Internal rather than private so the insertion tests can drive the live
    // focus read directly.
    nonisolated static func currentFocusedElement(
        processIdentifier: pid_t
    ) async -> (element: AXUIElement?, error: AXError) {
        let appElement = AXElementBox(element: AXUIElementCreateApplication(processIdentifier))
        let result = await raceWithTimeout(.milliseconds(1500)) {
            AXUIElementSetMessagingTimeout(appElement.element, 0.5)
            var focusedValue: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(
                appElement.element,
                kAXFocusedUIElementAttribute as CFString,
                &focusedValue
            )
            return FocusedResult(
                element: Self.accessibilityElement(from: focusedValue),
                error: err
            )
        }
        guard let result else { return (nil, .cannotComplete) }
        return (result.element, result.error)
    }

    nonisolated static func insertViaAccessibility(
        _ text: String,
        on element: AXUIElement?
    ) async -> AXInsertOutcome {
        guard let element else { return .notInserted }
        let box = AXElementBox(element: element)
        let attempt = AXWriteAttempt()
        let outcome = await withTaskCancellationHandler {
          await raceWithTimeout(.seconds(3)) { () -> AXInsertOutcome in
            AXUIElementSetMessagingTimeout(box.element, 0.5)
            var roleValue: CFTypeRef?
            let roleError = AXUIElementCopyAttributeValue(
                box.element,
                kAXRoleAttribute as CFString,
                &roleValue
            )
            if roleError == .apiDisabled { return .denied }
            let editableRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]
            guard let role = roleValue as? String, editableRoles.contains(role) else {
                // GPU terminals (Ghostty/kitty/Alacritty) expose AXGroup/AXUnknown and
                // never truly accept an AX text set, so skip to the paste fallback.
                return .notInserted
            }
            var beforeValue: CFTypeRef?
            AXUIElementCopyAttributeValue(box.element, kAXValueAttribute as CFString, &beforeValue)
            let before = beforeValue as? String
            guard attempt.beginWrite() else { return .notInserted }
            let setError = AXUIElementSetAttributeValue(
                box.element,
                kAXSelectedTextAttribute as CFString,
                text as CFTypeRef
            )
            if setError == .apiDisabled { return .denied }
            guard setError == .success else { return .notInserted }
            var afterValue: CFTypeRef?
            AXUIElementCopyAttributeValue(box.element, kAXValueAttribute as CFString, &afterValue)
            if let before, let after = afterValue as? String, before == after { return .notInserted }
            return .inserted
          }
        } onCancel: {
            _ = attempt.expire()
        }
        return outcome ?? attempt.expire()
    }

    // AX calls are blocking C APIs that ignore Task cancellation, so race them
    // on unstructured GCD threads and abandon the loser. A withTaskGroup child
    // blocked inside AX would keep the scope (and the caller) waiting on a hung
    // target app, which made the previous 3-second timeout unenforceable.
    private final class AbandonedBudget: @unchecked Sendable {
        static let shared = AbandonedBudget()
        private let lock = NSLock()
        private var outstanding = 0

        func acquire() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            // ponytail: eight total in-flight AX requests; per-app quotas only if measured contention warrants them.
            guard outstanding < 8 else { return false }
            outstanding += 1
            return true
        }

        func markReturned() {
            lock.lock()
            defer { lock.unlock() }
            outstanding -= 1
        }
    }

    nonisolated static func raceWithTimeout<T: Sendable>(
        _ timeout: DispatchTimeInterval,
        operation: @escaping @Sendable () -> T
    ) async -> T? {
        // Each timeout leaves one GCD thread blocked inside the hung AX call;
        // stop attempting new ones before the pool (~64 threads) drains and
        // let callers fall through to the Cmd+V paste path instead.
        guard AbandonedBudget.shared.acquire() else { return nil }
        let gate = ResumeGate()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                defer { AbandonedBudget.shared.markReturned() }
                let result = operation()
                if gate.claim() {
                    continuation.resume(returning: result)
                }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                if gate.claim() {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    nonisolated static func accessibilityElement(from value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private func preparePasteEvents(to target: TextInsertionTarget) throws -> () -> Void {
        try validatePasteTarget(target)
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else {
            throw TextInsertionError.targetUnavailable
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        return {
            down.postToPid(target.processIdentifier)
            up.postToPid(target.processIdentifier)
        }
    }

    private func validatePasteTarget(_ target: TextInsertionTarget) throws {
        try Task.checkCancellation()
        guard !secureInputActive() else { throw TextInsertionError.secureInputActive }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else {
            throw TextInsertionError.targetBusy(target.applicationName)
        }
    }

    private struct PendingRestore {
        let items: [[NSPasteboard.PasteboardType: Data]]
        let changeCount: Int
        let text: String
        let pasteboardName: NSPasteboard.Name
        let task: Task<Void, Never>
    }

    private var pendingRestore: PendingRestore?

    // Internal (not private) so tests can assert the Secure Input path leaves
    // no restore behind to erase the retained transcript.
    var hasPendingClipboardRestore: Bool { pendingRestore != nil }

    private func discardPendingRestore() {
        clipboardReadGeneration &+= 1
        pendingRestore?.task.cancel()
        pendingRestore = nil
    }

    // P2-14: the delayed restore below lives in a `Task` that simply dies
    // with the process, so quitting inside its ~1.1 s window left the user's
    // real clipboard replaced by our transcript — permanently, and with the
    // dictated text still sitting there for the next ⌘V in any app. Called
    // from `AppEnvironment.shutdown()`: cancel the timer and run the very
    // same guarded restore synchronously. No await, so it cannot delay
    // termination, and `restore(_:ifUnchanged:expectedText:pasteboard:)`
    // still refuses to touch a clipboard the user has overwritten since.
    func flushPendingRestore() {
        clipboardReadGeneration &+= 1
        guard let pending = pendingRestore else { return }
        pending.task.cancel()
        pendingRestore = nil
        Self.restore(
            pending.items,
            ifUnchanged: pending.changeCount,
            expectedText: pending.text,
            pasteboard: NSPasteboard(name: pending.pasteboardName)
        )
    }

    // A synthetic paste must stop before it can alter the clipboard.
    func retainTranscriptIfSecureInputActive(_ text: String, pasteboard: NSPasteboard) throws {
        guard secureInputActive() else { return }
        if let pending = pendingRestore {
            pending.task.cancel()
            pendingRestore = nil
            Self.restore(pending.items, ifUnchanged: pending.changeCount, expectedText: pending.text, pasteboard: pasteboard)
        }
        throw TextInsertionError.secureInputActive
    }

    private func paste(_ text: String, into target: TextInsertionTarget, keepTranscript: Bool) async throws {
        try await paste(text, into: target, pasteboard: transcriptPasteboard, keepTranscript: keepTranscript,
                        validate: { try self.validatePasteTarget(target) },
                        prepareEvents: { try self.preparePasteEvents(to: target) })
    }

    func paste(_ text: String, into target: TextInsertionTarget, pasteboard: NSPasteboard, keepTranscript: Bool = false,
               validate: () throws -> Void, prepareEvents: () throws -> () -> Void) async throws {
        let delay = pasteDelay(for: target)
        if keepTranscript {
            try retainTranscriptIfSecureInputActive(text, pasteboard: pasteboard)
            try validate()
            let postEvents = try prepareEvents()
            try Task.checkCancellation()
            discardPendingRestore()
            guard pasteboard.writeTranscriptText(text) else { throw TextInsertionError.clipboardUnavailable }
            postEvents()
            try await Task.sleep(for: delay)
            return
        }
        let prepared = try await prepareClipboardForPaste(text, pasteboard: pasteboard, validate: validate)
        let oldItems = prepared.items
        let insertedChangeCount = prepared.changeCount

        do {
            try prepareEvents()()
        } catch {
            Self.restore(oldItems, ifUnchanged: insertedChangeCount, expectedText: text, pasteboard: pasteboard)
            throw error
        }

        // Restore the original clipboard only after giving the target time to
        // consume it. Some apps (Electron, browsers, busy apps) read the
        // pasteboard asynchronously, so restoring inside a quick defer clobbered
        // the text before they pasted it. The delayed restore no-ops if the user
        // copied something new in the meantime. Register it BEFORE the
        // cancellable pacing sleep below: the paste events are already posted,
        // so a cancelled session must still restore the user's clipboard.
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay + .milliseconds(900))
            guard !Task.isCancelled else { return }
            Self.restore(
                oldItems,
                ifUnchanged: insertedChangeCount,
                expectedText: text,
                pasteboard: pasteboard
            )
            self?.pendingRestore = nil
        }
        pendingRestore = PendingRestore(
            items: oldItems,
            changeCount: insertedChangeCount,
            text: text,
            pasteboardName: pasteboard.name,
            task: task
        )
        try await Task.sleep(for: delay)
    }

    // Shared with named-pasteboard fault tests; posting events remains private.
    func prepareClipboardForPaste(
        _ text: String, pasteboard: NSPasteboard, validate: () throws -> Void = {}
    ) async throws -> ClipboardSnapshot {
        let attempt = AXWriteAttempt()
        return try await withTaskCancellationHandler {
            try retainTranscriptIfSecureInputActive(text, pasteboard: pasteboard)
            clipboardReadGeneration &+= 1
            let generation = clipboardReadGeneration
            let snapshot = try await clipboardReader.snapshot(named: pasteboard.name.rawValue)
            try Task.checkCancellation()
            guard generation == clipboardReadGeneration else { throw CancellationError() }
            try retainTranscriptIfSecureInputActive(text, pasteboard: pasteboard)
            try validate()
            guard pasteboard.changeCount == snapshot.changeCount else { throw TextInsertionError.clipboardUnavailable }
            var oldItems = snapshot.items
            if let pending = pendingRestore, pending.changeCount == snapshot.changeCount,
               snapshot.items.first?[.string].flatMap({ String(data: $0, encoding: .utf8) }) == pending.text {
                oldItems = pending.items
            }
            guard attempt.beginWrite() else { throw CancellationError() }
            // Keep the previous restore alive while awaiting a new read.
            pendingRestore?.task.cancel()
            pendingRestore = nil
            guard pasteboard.writeTranscriptText(text, transient: true) else { throw TextInsertionError.clipboardUnavailable }
            return ClipboardSnapshot(items: oldItems, changeCount: pasteboard.changeCount)
        } onCancel: {
            _ = attempt.expire()
        }
    }

    nonisolated static func boundedSnapshot(of pasteboard: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]]? {
        let items = pasteboard.pasteboardItems ?? []
        guard items.count <= 16 else { return nil }
        // Promises can trigger file materialization. Reject them before reading any payload.
        let typesByItem = items.map(\.types)
        // Legacy promises appear as opaque dyn.* UTIs on items, but the board also advertises their original names.
        guard !(pasteboard.types ?? []).contains(where: isUnsafePromiseType),
              !typesByItem.joined().contains(where: isUnsafePromiseType) else { return nil }
        var bytes = 0
        var result: [[NSPasteboard.PasteboardType: Data]] = []
        for (item, types) in zip(items, typesByItem) {
            var values: [NSPasteboard.PasteboardType: Data] = [:]
            for type in types {
                guard let data = item.data(forType: type) else { return nil }
                bytes += data.count
                guard bytes <= 8 * 1024 * 1024 else { return nil }
                values[type] = data
            }
            result.append(values)
        }
        return result
    }

    private nonisolated static func isUnsafePromiseType(_ type: NSPasteboard.PasteboardType) -> Bool {
        let name = type.rawValue.lowercased()
        switch name {
        case "nsfilespromisepboardtype", "apple files promise pasteboard type", "nspromisecontentspboardtype", "com.apple.finder.noderef":
            return true
        default:
            return name.contains("promised")
        }
    }

    static func restore(
        _ oldItems: [[NSPasteboard.PasteboardType: Data]],
        ifUnchanged changeCount: Int,
        expectedText: String,
        pasteboard: NSPasteboard
    ) {
        guard pasteboard.changeCount == changeCount,
              pasteboard.string(forType: .string) == expectedText else { return }
        pasteboard.clearContents()
        guard !oldItems.isEmpty else { return }
        let restored = oldItems.map { values -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in values { item.setData(data, forType: type) }
            return item
        }
        pasteboard.writeObjects(restored)
    }

    // Internal (not private) so tests can cover the pacing decision table.
    func pasteDelay(for target: TextInsertionTarget) -> Duration {
        let bundle = target.bundleIdentifier?.lowercased() ?? ""
        if bundle.contains("terminal") || bundle.contains("iterm") { return .milliseconds(90) }
        if bundle.contains("electron") || bundle.contains("chrome") || bundle.contains("code") {
            return .milliseconds(220)
        }
        return .milliseconds(180)
    }

    nonisolated static func isSensitive(_ target: TextInsertionTarget) -> Bool {
        let bundleID = target.bundleIdentifier?.lowercased() ?? ""
        let name = target.applicationName.lowercased()
        let sensitiveTokens = [
            "1password", "bitwarden", "keepass", "keychain", "password",
            "wallet", "bank", "authenticator",
        ]
        return sensitiveTokens.contains { bundleID.contains($0) || name.contains($0) }
    }
}
