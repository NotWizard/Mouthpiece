import AppKit
import ApplicationServices

enum SessionPrivacyError: LocalizedError {
    case contextChanged

    var errorDescription: String? { String(localized: "error.privacyContextChanged") }
}

/// Shared with the notification callbacks so revocation does not wait for the
/// coordinator actor. A permit is never re-enabled or reused by another session.
final class SessionPrivacyPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    private var historyAllowed = true
    private var cloudFallbackAllowed = true
    private var learningAllowed = true
    private let onRevoked: @Sendable () -> Void

    init(onRevoked: @escaping @Sendable () -> Void) { self.onRevoked = onRevoked }
    var isValid: Bool { lock.withLock { valid } }
    var canPersist: Bool { lock.withLock { valid && historyAllowed } }
    func disableHistory() { lock.withLock { historyAllowed = false } }
    var canLearn: Bool { lock.withLock { valid && historyAllowed && learningAllowed } }
    func disableLearning() { lock.withLock { learningAllowed = false } }
    var canUseCloudFallback: Bool { lock.withLock { valid && cloudFallbackAllowed } }
    func disableCloudFallback() { lock.withLock { cloudFallbackAllowed = false } }

    func invalidate() { lock.withLock { valid = false } }

    func revoke() {
        let changed = lock.withLock {
            guard valid else { return false }
            valid = false
            return true
        }
        if changed { onRevoked() }
    }
}

fileprivate final class SessionFocusObserver: @unchecked Sendable {
    let observer: AXObserver
    let permit: SessionPrivacyPermit
    init(observer: AXObserver, permit: SessionPrivacyPermit) {
        self.observer = observer
        self.permit = permit
    }
}

@MainActor
final class SessionPrivacyObservation {
    fileprivate var quickCheck: Task<Void, Never>?
    fileprivate var focusCheck: Task<Void, Never>?
    fileprivate var focusObserver: SessionFocusObserver?
    fileprivate nonisolated(unsafe) var activationObserver: NSObjectProtocol?
    private let notificationCenter = NSWorkspace.shared.notificationCenter

    func stop() {
        quickCheck?.cancel()
        focusCheck?.cancel()
        if let activationObserver { notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        if let focusObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(focusObserver.observer), .commonModes)
        }
        focusObserver = nil
    }

    deinit {
        quickCheck?.cancel()
        focusCheck?.cancel()
        if let activationObserver { notificationCenter.removeObserver(activationObserver) }
        if let focusObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(focusObserver.observer), .commonModes)
        }
    }
}

extension TextInsertionService {
    /// This check is cheap enough for each outgoing chunk: no AX messaging.
    /// Unknown AX controls remain usable, but are not confirmed safe for learning.
    func streamingTargetStillMatches(_ target: TextInsertionTarget?) -> Bool {
        guard !secureInputActive() else { return false }
        #if DEBUG
        if let capturedTargetOverride {
            let current = capturedTargetOverride()
            return current?.processIdentifier == target?.processIdentifier && current?.isSecureInput != true
        }
        #endif
        guard let target else { return true }
        let application = NSWorkspace.shared.frontmostApplication
        return application?.processIdentifier == target.processIdentifier && application?.isTerminated == false
    }

    func monitorPrivacy(for target: TextInsertionTarget?, permit: SessionPrivacyPermit) async -> SessionPrivacyObservation {
        let observation = SessionPrivacyObservation()
        #if DEBUG
        let synthetic = capturedTargetOverride != nil
        #else
        let synthetic = false
        #endif
        if !synthetic {
            let expectedPID = target?.processIdentifier
            observation.activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
            ) { notification in
                let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if application?.processIdentifier != expectedPID { permit.revoke() }
            }
        }
        observation.quickCheck = Task { [weak self] in
            while !Task.isCancelled, permit.isValid {
                guard let self else { return }
                guard self.streamingTargetStillMatches(target) else { permit.revoke(); return }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
        if !synthetic, let target, target.processIdentifier != ProcessInfo.processInfo.processIdentifier, AXIsProcessTrusted() {
            let pid = target.processIdentifier
            let observer = await Self.raceWithTimeout(.milliseconds(700)) { () -> SessionFocusObserver? in
                var observer: AXObserver?
                let callback: AXObserverCallback = { _, _, _, context in
                    guard let context else { return }
                    Unmanaged<SessionPrivacyPermit>.fromOpaque(context).takeUnretainedValue().revoke()
                }
                guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return nil }
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 0.25)
                let context = Unmanaged.passUnretained(permit).toOpaque()
                let focus = AXObserverAddNotification(observer, app, kAXFocusedUIElementChangedNotification as CFString, context)
                let window = AXObserverAddNotification(observer, app, kAXFocusedWindowChangedNotification as CFString, context)
                guard focus == .success || window == .success else { return nil }
                return SessionFocusObserver(observer: observer, permit: permit)
            }
            if let observer = observer ?? nil, !Task.isCancelled, permit.isValid {
                observation.focusObserver = observer
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer.observer), .commonModes)
            }
        }
        guard !Task.isCancelled, permit.isValid else { observation.stop(); return observation }
        // Close the registration gap: a field may have changed before the AX
        // observer was attached. Initial audio/network permission waits for this
        // bounded baseline read, not for the first background polling tick.
        let baseline = await captureTarget()
        guard !Task.isCancelled, permit.isValid, Self.privacyContextMatches(target, baseline) else {
            permit.revoke()
            observation.stop()
            return observation
        }
        // Low-frequency bounded AX fallback also detects a field becoming secure
        // without changing its AX identity. No AX read is added to the audio path.
        observation.focusCheck = Task { [weak self] in
            while !Task.isCancelled, permit.isValid {
                guard let self else { return }
                let current = await self.captureTarget()
                guard !Task.isCancelled, permit.isValid else { return }
                if !Self.privacyContextMatches(target, current) {
                    permit.revoke()
                    return
                }
                // Controls unknown from the start still support ASR; losing a
                // previously known element invalidates the original target.
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
        return observation
    }

    nonisolated static func privacyContextMatches(_ original: TextInsertionTarget?, _ current: TextInsertionTarget?) -> Bool {
        guard original?.processIdentifier == current?.processIdentifier, current?.isSecureInput != true else { return false }
        if let original = original?.focusedElement {
            guard let current = current?.focusedElement else { return false }
            return CFEqual(original, current)
        }
        return true
    }
}
