import AppKit
import ApplicationServices
import Carbon

struct CorrectionTextSnapshot: @unchecked Sendable {
    let element: AXUIElement
    let text: String
    let selection: NSRange
    var hasMarkedText = false
}

/// AX value notifications wake the capture loop immediately. A bounded timeout
/// still checks focus and providers that omit some notifications.
@MainActor
final class CorrectionObservation {
    private let box: ObserverBox

    private init(box: ObserverBox) {
        self.box = box
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(box.observer), .commonModes)
    }

    static func start(element: AXUIElement, pid: pid_t) async -> CorrectionObservation? {
        let elementBox = TextInsertionService.AXElementBox(element: element)
        let result = await TextInsertionService.raceWithTimeout(.milliseconds(700)) { () -> ObserverBox? in
            let signal = ObservationSignal()
            var observer: AXObserver?
            let callback: AXObserverCallback = { _, _, _, context in
                guard let context else { return }
                Unmanaged<ObservationSignal>.fromOpaque(context).takeUnretainedValue().signal()
            }
            guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return nil }
            AXUIElementSetMessagingTimeout(elementBox.element, 0.25)
            guard AXObserverAddNotification(observer, elementBox.element, kAXValueChangedNotification as CFString,
                                            Unmanaged.passUnretained(signal).toOpaque()) == .success else { return nil }
            return ObserverBox(observer: observer, signal: signal)
        }
        guard !Task.isCancelled, let box = result ?? nil else { return nil }
        return CorrectionObservation(box: box)
    }

    func waitForChange() async { await box.signal.wait() }

    func stop() {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(box.observer), .commonModes)
        box.signal.stop()
    }

    private final class ObserverBox: @unchecked Sendable {
        let observer: AXObserver
        let signal: ObservationSignal
        init(observer: AXObserver, signal: ObservationSignal) {
            self.observer = observer
            self.signal = signal
        }
    }
}

/// The AX callback runs on its run loop; task cancellation may run anywhere.
/// Only one capture task waits at a time, and every exit resumes it exactly once.
private final class ObservationSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: (UUID, CheckedContinuation<Void, Never>)?
    private var pending = false
    private var stopped = false

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ticket = UUID()
                let shouldWait = lock.withLock {
                    if stopped || pending || Task.isCancelled {
                        pending = false
                        return false
                    }
                    waiter = (ticket, continuation)
                    return true
                }
                guard shouldWait else { continuation.resume(); return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in self?.signal(ticket: ticket) }
            }
        } onCancel: { self.signal() }
    }

    func signal(ticket: UUID? = nil) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            if let ticket, waiter?.0 != ticket { return nil }
            guard let current = waiter else { pending = true; return nil }
            waiter = nil
            return current.1
        }
        continuation?.resume()
    }

    func stop() {
        lock.withLock { stopped = true }
        signal()
    }
}

/// Conservative anchoring: edits outside the inserted span invalidate automatic capture.
/// Full surrounding text stays in memory only; it is never persisted or sent to the LLM.
struct CorrectionAnchor: Equatable, Sendable {
    let prefix: String
    let suffix: String
    let original: String

    init?(before: String, selection: NSRange, inserted: String, after: String) {
        guard let range = Range(selection, in: before), !inserted.isEmpty else { return nil }
        prefix = String(before[..<range.lowerBound])
        suffix = String(before[range.upperBound...])
        original = inserted
        guard after == prefix + inserted + suffix else { return nil }
    }

    func correctedText(in value: String) -> String? {
        guard value.hasPrefix(prefix), value.hasSuffix(suffix),
              value.count >= prefix.count + suffix.count else { return nil }
        let text = String(value.dropFirst(prefix.count).dropLast(suffix.count))
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf16.count <= 16_000 else { return nil }
        // A completely different message or a large rewrite is not a lexical correction.
        let a = Array(original), b = Array(text)
        let commonPrefix = zip(a, b).prefix(while: { $0 == $1 }).count
        let commonSuffix = zip(a.dropFirst(commonPrefix).reversed(), b.dropFirst(commonPrefix).reversed())
            .prefix(while: { $0 == $1 }).count
        let changed = max(a.count, b.count) - commonPrefix - commonSuffix
        guard changed <= 100, (a.count <= 30 || commonPrefix + commonSuffix >= min(a.count, b.count) / 2) else { return nil }
        return text
    }
}

extension TextInsertionService {
    /// No key logging, clipboard writes or UI mutations. All AX messaging is bounded off-main.
    nonisolated static func correctionSnapshot(for target: TextInsertionTarget, selectedOnly: Bool = false) async -> CorrectionTextSnapshot? {
        guard target.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              !isSensitive(target), AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return nil }
        if !selectedOnly {
            let bundle = target.bundleIdentifier?.lowercased() ?? ""
            // Terminal values can contain scrollback/output rather than an editable command.
            guard !["ghostty", "iterm", "terminal", "warp", "kitty", "alacritty"].contains(where: bundle.contains) else { return nil }
        }
        let focused = await currentFocusedElement(processIdentifier: target.processIdentifier)
        guard let element = focused.element else { return nil }
        let box = AXElementBox(element: element)
        let result = await raceWithTimeout(.milliseconds(700)) { () -> CorrectionTextSnapshot? in
            AXUIElementSetMessagingTimeout(box.element, 0.25)
            func attribute(_ name: String) -> CFTypeRef? {
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(box.element, name as CFString, &value) == .success else { return nil }
                return value
            }
            guard attribute(kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole else { return nil }
            // AXWebConstants: non-null means provisional IME text. Use the
            // attribute spelling for compatibility with older build SDKs.
            let hasMarkedText = attribute("AXTextInputMarkedTextMarkerRange") != nil
            if selectedOnly {
                guard !hasMarkedText, let text = attribute(kAXSelectedTextAttribute) as? String,
                      !text.isEmpty, text.utf16.count <= 16_000 else { return nil }
                return CorrectionTextSnapshot(element: box.element, text: text, selection: NSRange(location: 0, length: text.utf16.count))
            }
            guard let role = attribute(kAXRoleAttribute) as? String,
                  [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role) else { return nil }
            var writable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(box.element, kAXSelectedTextAttribute as CFString, &writable) == .success,
                  writable.boolValue,
                  let text = attribute(kAXValueAttribute) as? String, text.utf16.count <= 16_000,
                  let rawRange = attribute(kAXSelectedTextRangeAttribute),
                  CFGetTypeID(rawRange) == AXValueGetTypeID() else { return nil }
            let axRange = unsafeDowncast(rawRange, to: AXValue.self)
            guard AXValueGetType(axRange) == .cfRange else { return nil }
            var range = CFRange()
            guard AXValueGetValue(axRange, .cfRange, &range), range.location >= 0, range.length >= 0,
                  range.location <= text.utf16.count, range.length <= text.utf16.count - range.location else { return nil }
            return CorrectionTextSnapshot(element: box.element, text: text,
                                          selection: NSRange(location: range.location, length: range.length),
                                          hasMarkedText: hasMarkedText)
        }
        guard await MainActor.run(body: { NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier }) else { return nil }
        return result ?? nil
    }
}
