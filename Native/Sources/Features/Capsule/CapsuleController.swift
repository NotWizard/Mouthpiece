import AppKit
import QuartzCore
import SwiftUI

// The resolver finishes creating its image before handing it to the UI. Neither
// the producer nor consumers mutate it after crossing the queue boundary.
struct CapsuleApplicationIcon: @unchecked Sendable {
    let image: NSImage
}

@MainActor
class CapsuleIconLoader {
    typealias Resolver = @Sendable (pid_t) -> CapsuleApplicationIcon?
    static let shared = CapsuleIconLoader()
    private let slots: DispatchSemaphore

    init(maxConcurrent: Int = 2) {
        slots = DispatchSemaphore(value: max(1, maxConcurrent))
    }

    // No pending queue: an unresponsive IconServices request keeps its slot
    // until it actually returns, so timed-out requests cannot accumulate threads.
    func load(_ processIdentifier: pid_t, resolver: @escaping Resolver,
              completion: @escaping @MainActor @Sendable (CapsuleApplicationIcon?) -> Void) {
        guard slots.wait(timeout: .now()) == .success else { return }
        let slots = slots
        DispatchQueue.global(qos: .utility).async {
            let icon = autoreleasepool { resolver(processIdentifier) }
            slots.signal()
            Task { @MainActor in completion(icon) }
        }
    }

    nonisolated static func systemIcon(_ processIdentifier: pid_t) -> CapsuleApplicationIcon? {
        guard let image = NSRunningApplication(processIdentifier: processIdentifier)?.icon?.copy() as? NSImage else { return nil }
        return CapsuleApplicationIcon(image: image)
    }
}

@MainActor
final class CapsuleWaveformModel: ObservableObject {
    @Published private(set) var levels = CapsuleLevelHistory().samples
    private var levelHistory = CapsuleLevelHistory()

    func update(_ level: Float) {
        levelHistory.append(max(level, Self.idleBreathingLevel()))
        levels = levelHistory.samples
    }

    func reset() {
        levelHistory.reset()
        levels = levelHistory.samples
    }

    // A gentle, mic-independent pulse shown when only background noise is present,
    // so the capsule reads as "listening" without reacting to ambient sound.
    private static func idleBreathingLevel() -> Float {
        let period = 2.5
        let phase = CACurrentMediaTime().truncatingRemainder(dividingBy: period) / period
        let wave = 0.5 - 0.5 * cos(2 * Double.pi * phase)
        return Float(0.03 + 0.05 * wave)
    }
}

@MainActor
final class CapsuleViewModel: ObservableObject {
    @Published private(set) var snapshot: DictationSnapshot = .idle
    @Published private(set) var targetApplicationName = "Current App"
    @Published private(set) var targetApplicationIcon: NSImage?
    @Published private(set) var transientStatus: String?
    @Published var language = UILanguage.system

    let waveform = CapsuleWaveformModel()
    private var transientStatusTask: Task<Void, Never>?
    private let iconResolver: CapsuleIconLoader.Resolver
    private let iconLoader: CapsuleIconLoader
    private let iconTimeout: Duration
    private var iconGeneration = 0

    init(iconResolver: @escaping CapsuleIconLoader.Resolver = CapsuleIconLoader.systemIcon,
         iconLoader: CapsuleIconLoader = .shared, iconTimeout: Duration = .milliseconds(500)) {
        self.iconResolver = iconResolver
        self.iconLoader = iconLoader
        self.iconTimeout = iconTimeout
    }

    func apply(_ snapshot: DictationSnapshot) {
        if snapshot.sessionID != self.snapshot.sessionID {
            waveform.reset()
            clearTransientStatus()
        }
        self.snapshot = snapshot
        if snapshot.phase != .recording && snapshot.phase != .preparing {
            waveform.reset()
        }
    }

    func flashStatus(_ text: String, duration: Duration = .seconds(1.6)) {
        transientStatusTask?.cancel()
        transientStatus = text
        transientStatusTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.transientStatus = nil
        }
    }

    private func clearTransientStatus() {
        transientStatusTask?.cancel()
        transientStatusTask = nil
        transientStatus = nil
    }

    func updateAudioLevel(_ level: Float, sessionID: UUID) {
        guard snapshot.sessionID == sessionID, snapshot.phase == .recording else { return }
        waveform.update(level)
    }

    func setTarget(processIdentifier: pid_t?, applicationName: String?) {
        iconGeneration &+= 1
        targetApplicationName = applicationName ?? AppLocalization.string(
            "capsule.currentApplication",
            language: language
        )
        targetApplicationIcon = nil
        guard let processIdentifier else { return }
        let generation = iconGeneration
        let deadline = ContinuousClock.now.advanced(by: iconTimeout)
        iconLoader.load(processIdentifier, resolver: iconResolver) { [weak self] icon in
            guard let self, generation == self.iconGeneration, ContinuousClock.now < deadline else { return }
            self.targetApplicationIcon = icon?.image
        }
    }

}

struct CapsuleLevelHistory: Equatable {
    private(set) var samples: [Float]

    init(sampleCount: Int = 36) {
        samples = Array(repeating: 0, count: max(1, sampleCount))
    }

    mutating func append(_ level: Float) {
        samples.removeFirst()
        samples.append(min(max(level, 0), 1))
    }

    mutating func reset() {
        samples = Array(repeating: 0, count: samples.count)
    }
}

private enum CapsuleLayout {
    static let width: CGFloat = 280
    static let height: CGFloat = 86
    static let shadowInset: CGFloat = 18
    static let windowWidth = width + shadowInset * 2
    static let windowHeight = height + shadowInset * 2
}

enum CapsuleContentKind: Equatable {
    case identity
    case status
    case transcript
    case error

    static func resolve(_ snapshot: DictationSnapshot) -> Self {
        if snapshot.phase == .failed { return .error }
        // .processing returns before the transcript check on purpose: the
        // capsule shows "Refining…" even when a partial transcript exists.
        if snapshot.phase == .processing || snapshot.phase == .completed { return .status }
        if !snapshot.partialText.isEmpty { return .transcript }
        switch snapshot.phase {
        case .stopping, .finalizing, .inserting, .completed: return .status
        default: return .identity
        }
    }
}

@MainActor
final class CapsuleController {
    let model: CapsuleViewModel
    private let panel: NSPanel
    private nonisolated(unsafe) var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var targetProcessIdentifier: pid_t?
    private var lastAnnouncedKey: String?

    init(iconResolver: @escaping CapsuleIconLoader.Resolver = CapsuleIconLoader.systemIcon) {
        model = CapsuleViewModel(iconResolver: iconResolver)
        panel = NSPanel(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: CapsuleLayout.windowWidth,
                height: CapsuleLayout.windowHeight
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let hostingView = NSHostingView(rootView: CapsuleView(model: model))
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostingView

        let center = NotificationCenter.default
        observers.append((center, center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.repositionIfVisible() }
        }))
        // Wake notifications post to the workspace's own center;
        // NotificationCenter.default never delivered this one.
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        observers.append((workspaceCenter, workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.repositionIfVisible() }
        }))
    }

    deinit {
        for (center, token) in observers { center.removeObserver(token) }
    }

    func show(_ snapshot: DictationSnapshot) {
        model.apply(snapshot)
        announcePhaseChange(snapshot)
        reposition()
        panel.orderFrontRegardless()
    }

    func update(_ snapshot: DictationSnapshot) {
        model.apply(snapshot)
        announcePhaseChange(snapshot)
        if snapshot.phase.isActive || snapshot.phase == .failed {
            if !panel.isVisible { show(snapshot) }
        }
    }

    // D8 / P3-3: 相位 → VoiceOver 通告文案 key。除 `.idle` 外每个相位都必须返回一个已本地化的
    // key，让 VoiceOver 用户在每个可见阶段都收到语音反馈；`switch` 覆盖所有 `DictationPhase` 情况
    // 且不使用 `default`，因此新增相位会被 Swift 编译器强制要求补齐映射。
    static func announcementKey(for phase: DictationPhase) -> String? {
        switch phase {
        case .idle: nil
        case .preparing: "capsule.preparing"
        case .recording: "capsule.listening"
        case .stopping, .finalizing: "capsule.transcribing"
        case .processing: "capsule.polishing"
        case .inserting: "capsule.inserting"
        case .completed: "capsule.success"
        case .cancelled: "capsule.cancelled"
        case .failed: "capsule.failed"
        }
    }

    // P3-1: Reduce Motion 打开时返回 nil，SwiftUI 的 `.animation(nil, value:)` 会跳过隐式过渡；
    // 关闭时返回原本的 140ms ease-out。抽成纯静态函数是为让回归测试可以在不注入
    // SwiftUI 环境的前提下同时钉住两条分支。
    nonisolated static func contentTransitionAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.14)
    }

    private func announcePhaseChange(_ snapshot: DictationSnapshot) {
        let key = snapshot.phase == .completed
            ? snapshot.insertionOutcome?.statusKey ?? Self.announcementKey(for: snapshot.phase)
            : Self.announcementKey(for: snapshot.phase)
        guard key != lastAnnouncedKey else { return }
        lastAnnouncedKey = key
        guard let key else { return }
        let message = snapshot.phase == .failed
            ? snapshot.errorMessage ?? AppLocalization.string(key, language: model.language)
            : AppLocalization.string(key, language: model.language)
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
    }

    func updateAudioLevel(_ level: Float, sessionID: UUID) {
        model.updateAudioLevel(level, sessionID: sessionID)
    }

    func hide() {
        panel.orderOut(nil)
    }

    // F2: termination-path reset publishes idle and then hides, but a new
    // session can slip in between (actor reentrancy) — never hide a capsule
    // that is already showing a new recording. Onboarding keeps the
    // unconditional hide() above.
    func hideIfIdle() {
        guard model.snapshot.phase == .idle else { return }
        panel.orderOut(nil)
    }

    func setLanguage(_ language: UILanguage) {
        model.language = language
    }

    func flashStatus(localizedKey key: String) {
        model.flashStatus(AppLocalization.string(key, language: model.language))
    }

    func setTarget(processIdentifier: pid_t?, applicationName: String?) {
        targetProcessIdentifier = processIdentifier
        model.setTarget(processIdentifier: processIdentifier, applicationName: applicationName)
    }

    func repositionIfVisible() {
        if panel.isVisible { reposition() }
    }

    private func reposition() {
        let mouse = NSEvent.mouseLocation
        let screen = targetProcessIdentifier.flatMap(Self.screenContainingFrontWindow)
            ?? NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let origin = NSPoint(
            x: visible.midX - panel.frame.width / 2,
            y: visible.minY + 18 - CapsuleLayout.shadowInset
        )
        panel.setFrameOrigin(origin)
    }

    private static func screenContainingFrontWindow(processIdentifier: pid_t) -> NSScreen? {
        let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] ?? []
        guard let windowFrame = CapsuleTargetWindowLocator.frame(
            processIdentifier: processIdentifier,
            windows: windows
        ) else { return nil }

        return NSScreen.screens.max { lhs, rhs in
            intersectionArea(of: windowFrame, with: displayFrame(for: lhs))
                < intersectionArea(of: windowFrame, with: displayFrame(for: rhs))
        }.flatMap { screen in
            intersectionArea(of: windowFrame, with: displayFrame(for: screen)) > 0 ? screen : nil
        }
    }

    private static func displayFrame(for screen: NSScreen) -> CGRect {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return .null
        }
        return CGDisplayBounds(CGDirectDisplayID(number.uint32Value))
    }

    private static func intersectionArea(of lhs: CGRect, with rhs: CGRect) -> CGFloat {
        guard !rhs.isNull else { return 0 }
        let intersection = lhs.intersection(rhs)
        return intersection.isNull ? 0 : intersection.width * intersection.height
    }
}

enum CapsuleTargetWindowLocator {
    static func frame(processIdentifier: pid_t, windows: [[String: Any]]) -> CGRect? {
        for window in windows {
            guard (window[kCGWindowLayer as String] as? Int) == 0,
                  (window[kCGWindowIsOnscreen as String] as? Bool) != false,
                  (window[kCGWindowOwnerPID as String] as? pid_t) == processIdentifier,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.width > 1,
                  frame.height > 1 else { continue }
            return frame
        }
        return nil
    }
}

private struct CapsuleView: View {
    @ObservedObject var model: CapsuleViewModel
    @Environment(\.colorScheme) private var colorScheme
    // P3-1: Reduce Motion 关闭 contentKind 之间的 140ms 过渡；Increase Contrast 加粗
    // 描边并抬高 borderTint 的不透明度，避免弱视用户在浅色背景上完全丢失胶囊轮廓。
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            topContent
                .id(contentKind)
                .transition(.opacity)
                .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34, alignment: .topLeading)

            CapsuleWaveform(model: model.waveform)
                .frame(maxWidth: .infinity, minHeight: 21, maxHeight: 21)
                .opacity(contentKind == .error ? 0 : 1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(
            width: CapsuleLayout.width,
            height: CapsuleLayout.height
        )
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.thinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(surfaceTint)
                }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(borderTint, lineWidth: contrast == .increased ? 1.6 : 0.8)
        )
        .shadow(color: shadowTint, radius: 12, y: 5)
        .padding(CapsuleLayout.shadowInset)
        .frame(width: CapsuleLayout.windowWidth, height: CapsuleLayout.windowHeight)
        .animation(
            CapsuleController.contentTransitionAnimation(reduceMotion: reduceMotion),
            value: contentKind
        )
    }

    private var contentKind: CapsuleContentKind {
        // Transient notices borrow the status slot; a real error still wins.
        let resolved = CapsuleContentKind.resolve(model.snapshot)
        if resolved != .error, model.transientStatus != nil { return .status }
        return resolved
    }

    @ViewBuilder
    private var topContent: some View {
        switch contentKind {
        case .identity:
            identityRow
        case .status:
            Text(statusText ?? "")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        case .transcript:
            RollingTranscriptView(text: model.snapshot.partialText)
        case .error:
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(model.snapshot.errorMessage ?? AppLocalization.string(
                    "capsule.failed",
                    language: model.language
                ))
                .lineLimit(2)
            }
            .font(.system(size: 11.5, weight: .medium))
        }
    }

    private var identityRow: some View {
        HStack(spacing: 7) {
            applicationIcon(model.targetApplicationIcon, fallback: "app.fill")
                .frame(width: 18, height: 18)
            Text(model.targetApplicationName)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .layoutPriority(1)

            Spacer(minLength: 10)

            HStack(spacing: 4) {
                MouthpieceBrandIcon(size: 13, compact: true)
                Text("Mouthpiece")
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(.tertiary)
        }
    }

    private var surfaceTint: LinearGradient {
        let colors: [Color] = if colorScheme == .dark {
            [Color(nsColor: .windowBackgroundColor).opacity(0.58), Color.black.opacity(0.12)]
        } else {
            [Color.white.opacity(0.46), Color(red: 0.84, green: 0.92, blue: 0.91).opacity(0.16)]
        }
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var borderTint: LinearGradient {
        // P3-1: Increase Contrast 打开时把两端不透明度大致翻倍（并夹在 1 内），
        // 让加粗后的描边不会被极低对比度的 primary/accent 灰阶稀释。
        let boost = contrast == .increased
        let leading = colorScheme == .dark ? (boost ? 0.48 : 0.24) : (boost ? 0.36 : 0.15)
        let trailingActive = boost ? 0.56 : 0.28
        let trailingIdle = colorScheme == .dark ? (boost ? 0.24 : 0.08) : (boost ? 0.22 : 0.08)
        return LinearGradient(
            colors: [
                Color.primary.opacity(leading),
                model.snapshot.phase == .recording
                    ? Color.accentColor.opacity(trailingActive)
                    : Color.primary.opacity(trailingIdle),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var shadowTint: Color {
        colorScheme == .dark ? Color.black.opacity(0.34) : Color.black.opacity(0.18)
    }

    private var statusText: String? {
        if let transientStatus = model.transientStatus { return transientStatus }
        return switch model.snapshot.phase {
        case .preparing: AppLocalization.string("capsule.preparing", language: model.language)
        case .recording: nil
        case .stopping, .finalizing: AppLocalization.string("capsule.transcribing", language: model.language)
        case .processing: AppLocalization.string("capsule.polishing", language: model.language)
        case .inserting: AppLocalization.string("capsule.inserting", language: model.language)
        case .completed: AppLocalization.string(model.snapshot.insertionOutcome?.statusKey ?? "capsule.success", language: model.language)
        default: nil
        }
    }

    @ViewBuilder
    private func applicationIcon(_ image: NSImage?, fallback: String) -> some View {
        if let image {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: fallback)
                .resizable()
                .scaledToFit()
                .foregroundStyle(.secondary)
                .padding(2)
        }
    }
}

// Must be attached INSIDE the ScrollView content so the probe lands in the
// documentView subtree and `enclosingScrollView` can reach the backing
// NSScrollView; as a ScrollView-level background it becomes a sibling and can
// never find it.
private struct ScrollerHider: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let probe = ScrollerProbe()
        DispatchQueue.main.async { [weak probe] in
            probe?.apply()
        }
        return probe
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            (nsView as? ScrollerProbe)?.apply()
        }
    }

    private final class ScrollerProbe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        override func viewWillDraw() {
            super.viewWillDraw()
            apply()
        }

        func apply() {
            guard let scrollView = enclosingScrollView else { return }
            scrollView.hasVerticalScroller = false
            scrollView.autohidesScrollers = true
        }
    }
}

private struct RollingTranscriptView: View {
    let text: String
    private let bottomID = "capsule-transcript-bottom"
    // P3-1: 打开 Reduce Motion 时把 180ms 滚动动画降级为立即滚到底，行为等价于
    // `withAnimation(nil) { ... }`（SwiftUI 会跳过 transaction 的隐式过渡）。
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(text)
                        .font(.system(size: 12, weight: .medium))
                        .lineSpacing(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear
                        .frame(height: 1)
                        .id(bottomID)
                }
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .topLeading)
                .background(ScrollerHider())
            }
            .scrollIndicators(.hidden)
            .allowsHitTesting(false)
            .onAppear {
                proxy.scrollTo(bottomID, anchor: .bottom)
            }
            .onChange(of: text) {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    proxy.scrollTo(bottomID, anchor: .bottom)
                }
            }
        }
        .frame(height: 34)
        .clipped()
    }
}

private struct CapsuleWaveform: NSViewRepresentable {
    @ObservedObject var model: CapsuleWaveformModel

    func makeNSView(context: Context) -> CapsuleWaveformView {
        let view = CapsuleWaveformView()
        view.update(model.levels)
        return view
    }

    func updateNSView(_ nsView: CapsuleWaveformView, context: Context) {
        nsView.update(model.levels)
    }
}

private final class CapsuleWaveformView: NSView {
    private let spacing: CGFloat = 2.5
    private var targetLevels: [CGFloat] = []
    private var displayedLevels: [CGFloat] = []
    private var displayLink: CADisplayLink?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            displayLink?.invalidate()
            displayLink = nil
            return
        }
        guard displayLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(drawFrame(_:)))
        link.add(to: .main, forMode: .common)
        link.isPaused = displayedLevels == targetLevels
        displayLink = link
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    func update(_ levels: [Float]) {
        targetLevels = levels.map { CGFloat(min(max($0, 0), 1)) }
        if displayedLevels.count != targetLevels.count {
            displayedLevels = targetLevels
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            displayedLevels = targetLevels
            displayLink?.isPaused = true
            needsDisplay = true
        } else if displayedLevels != targetLevels {
            displayLink?.isPaused = false
        }
    }

    @objc private func drawFrame(_ link: CADisplayLink) {
        guard displayedLevels.count == targetLevels.count else { return }
        let delta = max(1.0 / 240.0, min(link.targetTimestamp - link.timestamp, 1.0 / 30.0))
        let interpolation = CGFloat(1 - exp(-delta * 24))
        var moving = false

        for index in displayedLevels.indices {
            let difference = targetLevels[index] - displayedLevels[index]
            if abs(difference) > 0.001 {
                displayedLevels[index] += difference * interpolation
                moving = true
            } else {
                displayedLevels[index] = targetLevels[index]
            }
        }

        needsDisplay = true
        link.isPaused = !moving
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !displayedLevels.isEmpty else { return }
        let barWidth = CapsuleWaveformLayout.barWidth(
            totalWidth: bounds.width,
            sampleCount: displayedLevels.count,
            spacing: spacing
        )

        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.labelColor.withAlphaComponent(0.72).setFill()
            let path = NSBezierPath()
            for (index, level) in displayedLevels.enumerated() {
                let height = CapsuleWaveformLayout.barHeight(for: Float(level))
                let rect = NSRect(
                    x: CGFloat(index) * (barWidth + spacing),
                    y: (bounds.height - height) / 2,
                    width: barWidth,
                    height: height
                )
                path.append(NSBezierPath(
                    roundedRect: rect,
                    xRadius: min(barWidth, height) / 2,
                    yRadius: min(barWidth, height) / 2
                ))
            }
            path.fill()
        }
    }
}

enum CapsuleWaveformLayout {
    static func barWidth(totalWidth: CGFloat, sampleCount: Int, spacing: CGFloat) -> CGFloat {
        guard sampleCount > 0 else { return 0 }
        let gaps = CGFloat(sampleCount - 1) * spacing
        return max(2, (totalWidth - gaps) / CGFloat(sampleCount))
    }

    static func barHeight(for level: Float) -> CGFloat {
        let clamped = CGFloat(min(max(level, 0), 1))
        return 5 + clamped * 16
    }
}
