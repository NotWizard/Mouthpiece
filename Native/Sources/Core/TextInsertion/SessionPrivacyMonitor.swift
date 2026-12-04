import Foundation

enum SessionPrivacyError: LocalizedError {
    case contextChanged

    var errorDescription: String? { String(localized: "error.privacyContextChanged") }
}

/// Cancellation and settings changes invalidate requests already in flight.
final class SessionPrivacyPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    private var historyAllowed = true
    private var cloudFallbackAllowed = true
    private let onRevoked: @Sendable () -> Void

    init(onRevoked: @escaping @Sendable () -> Void) { self.onRevoked = onRevoked }
    var isValid: Bool { lock.withLock { valid } }
    var canPersist: Bool { lock.withLock { valid && historyAllowed } }
    func disableHistory() { lock.withLock { historyAllowed = false } }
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
