@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import CryptoKit
import Foundation
import os

struct AudioInputDevice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let isDefault: Bool
}

enum AudioCaptureError: LocalizedError {
    case permissionDenied
    case unavailableInput
    case selectedInputUnavailable
    case noAudioFrames
    case converterCreationFailed
    case converterFailed(String)
    case engineException(String)
    case inputDeviceChanged

    var errorDescription: String? {
        switch self {
        case .permissionDenied: "Microphone permission is required."
        case .unavailableInput: "No microphone input is available."
        case .selectedInputUnavailable: "The selected microphone is unavailable. Choose another input device."
        case .noAudioFrames: "The microphone did not provide any audio. Check the selected input device."
        case .converterCreationFailed: "Unable to create the microphone audio converter."
        case .converterFailed(let message): "Audio conversion failed: \(message)"
        case .engineException(let message): "Starting the microphone failed: \(message)"
        case .inputDeviceChanged: "The microphone connection was interrupted. Check the input device and try again."
        }
    }
}

@MainActor
// Not final: DictationCoordinator tests stub the microphone by subclassing
// and overriding requestPermission/start/stop. No production subclass exists.
class AudioCaptureService {
    nonisolated static let outputSampleRate = 16_000

    nonisolated static func normalizedLevel(rms: Double, previous: Float) -> Float {
        let decibels = 20 * log10(max(rms, 0.000_001))
        let target = Float(min(max((decibels + 55) / 43, 0), 1))
        let alpha: Float = target > previous ? 0.55 : 0.18
        return previous + (target - previous) * alpha
    }

    private var engine = AVAudioEngine()
    private var converterBox: AudioConverterBox?
    private var configurationChangeObserver: (any NSObjectProtocol)?
    private var tapInstalled = false
    private var isStarting = false
    private(set) var isRunning = false
    private var captureID: UUID?
    private let firstFrameTimeout: Duration

    init(firstFrameTimeout: Duration = .milliseconds(1_500)) {
        self.firstFrameTimeout = firstFrameTimeout
    }

    #if DEBUG
    // Test seam for the engine-retirement regression: lets a test assert
    // that start() actually replaces the engine and that the retired one is
    // released asynchronously, without widening the production surface.
    var testEngineHandle: AVAudioEngine { engine }
    var testPermissionGranted: Bool?
    var testStartEngineSession: ((Int, AudioConverterBox) async throws -> Void)?
    #endif

    func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    func start(
        selectedDeviceUID: String?,
        onFrame: @escaping @Sendable (Data, Double) -> Void,
        onLevel: (@Sendable (Float) -> Void)? = nil,
        onSessionInterrupted: (@Sendable () -> Void)? = nil,
        onDiagnostics: (@Sendable (Int) -> Void)? = nil,
        onCaptureEvent: (@Sendable (String, [String: String]) -> Void)? = nil
    ) async throws {
        guard !isRunning, !isStarting else {
            throw AudioCaptureError.engineException("A microphone session is already active. Try again.")
        }
        #if DEBUG
        let authorized = testPermissionGranted ?? (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        #else
        let authorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        #endif
        guard authorized else {
            throw AudioCaptureError.permissionDenied
        }
        let id = UUID()
        captureID = id
        isStarting = true
        defer { if captureID == id { isStarting = false } }
        for attempt in 0...1 {
            try Task.checkCancellation()
            guard captureID == id else { throw CancellationError() }
            let report: @Sendable (String, [String: String]) -> Void = { event, metadata in
                onCaptureEvent?(event, metadata.merging(["attempt": String(attempt + 1)]) { _, new in new })
            }
            let converter = try AudioConverterBox(
                onFrame: onFrame, onLevel: onLevel, onDiagnostics: onDiagnostics, onCaptureEvent: report
            )
            converterBox = converter
            do {
                try await startCaptureAttempt(
                    selectedDeviceUID: selectedDeviceUID, converter: converter, attempt: attempt,
                    onSessionInterrupted: onSessionInterrupted, report: report
                )
                guard captureID == id else { throw CancellationError() }
                try await converter.waitForFirstFrame(timeout: firstFrameTimeout)
                guard captureID == id else { throw CancellationError() }
                isRunning = true
                report("Audio capture ready", converter.captureDiagnostics)
                return
            } catch {
                guard captureID == id else { throw CancellationError() }
                removeConfigurationObserver()
                resetEngine()
                await converter.finish(discardPending: true)
                guard captureID == id else { throw CancellationError() }
                converterBox = nil
                report("Audio capture attempt failed", converter.captureDiagnostics.merging(
                    ["error": error.localizedDescription]
                ) { _, new in new })
                let recoverable: Bool
                switch error {
                case AudioCaptureError.noAudioFrames, AudioCaptureError.converterCreationFailed,
                     AudioCaptureError.converterFailed: recoverable = true
                default: recoverable = false
                }
                guard attempt == 0, recoverable, !Task.isCancelled else {
                    isStarting = false
                    captureID = nil
                    throw error
                }
                report("Retrying microphone capture", [:])
            }
        }
    }

    private func startCaptureAttempt(
        selectedDeviceUID: String?, converter: AudioConverterBox, attempt: Int,
        onSessionInterrupted: (@Sendable () -> Void)?,
        report: @escaping @Sendable (String, [String: String]) -> Void
    ) async throws {
        let id = captureID
        // A fresh engine per session reads the current input device's real
        // format; a long-lived engine kept the previous device's cached format
        // after a microphone switch, and installTap then failed with "format
        // mismatch" on every retry until the app was relaunched.
        let engine = AVAudioEngine()
        let retiredEngine = self.engine
        self.engine = engine
        // Retire the previous engine on engineQueue, never on this (main)
        // actor: AVAudioEngine.dealloc dispatch_syncs onto the engine's
        // AVAudioIOUnit queue, and when the HAL is wedged (coreaudiod stuck,
        // e.g. after sleep/wake) that queue never drains — dealloc'ing here
        // froze the main thread and the whole app with it (2026-09-06 hang,
        // confirmed by sample: main thread in AVAudioEngine dealloc →
        // __DISPATCH_WAIT_FOR_QUEUE__; the IO unit queue parked in a mach_msg
        // to coreaudiod). On engineQueue a wedged dealloc only stalls engine
        // work, so the preparing watchdog can still fail the attempt and the
        // UI stays alive.
        Self.engineQueue.async {
            withExtendedLifetime(retiredEngine) {}
        }
        // All engine access happens on engineQueue so it serializes with the
        // removeTap/stop block from resetEngine; touching inputNode here on the
        // main actor raced a still-running teardown and could double-install
        // the tap. A wedged HAL (e.g. after sleep/wake) can also block
        // engine.start for minutes; off the main thread the UI stays
        // responsive and the preparing watchdog fails the attempt instead.
        let metadata = try await startAttempt(
            EngineBox(engine: engine),
            selectedDeviceUID: selectedDeviceUID,
            converter: converter,
            attempt: attempt
        )
        guard captureID == id else { throw CancellationError() }
        report("Audio engine started", metadata)
        // When the active input disappears or changes mid-session (Bluetooth
        // drop, unplugged microphone) the engine silently stops delivering
        // taps; surface it so the session owner can fail with feedback. The
        // observer is bound to this session's engine object because every
        // session creates a fresh engine (see above).
        if let onSessionInterrupted {
            configurationChangeObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { _ in onSessionInterrupted() }
        }
        tapInstalled = true
    }

    private struct EngineBox: @unchecked Sendable {
        let engine: AVAudioEngine
    }

    private static let engineQueue = DispatchQueue(label: "com.mouthpiece.audio-engine", qos: .userInitiated)

    private func startAttempt(
        _ box: EngineBox,
        selectedDeviceUID: String?,
        converter: AudioConverterBox,
        attempt: Int
    ) async throws -> [String: String] {
        #if DEBUG
        if let testStartEngineSession {
            try await testStartEngineSession(attempt, converter)
            return ["inputMode": selectedDeviceUID?.isEmpty == false ? "selected" : "systemDefault"]
        }
        #endif
        return try await Self.startEngineSession(
            box, selectedDeviceUID: selectedDeviceUID, converter: converter, rebindDefault: attempt > 0
        )
    }

    private static func startEngineSession(
        _ box: EngineBox,
        selectedDeviceUID: String?,
        converter: AudioConverterBox,
        rebindDefault: Bool
    ) async throws -> [String: String] {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: String], Error>) in
            engineQueue.async {
                do {
                    let input = box.engine.inputNode
                    if let selectedDeviceUID, !selectedDeviceUID.isEmpty {
                        do {
                            try selectInputDevice(uid: selectedDeviceUID, on: input)
                        } catch {
                            throw AudioCaptureError.selectedInputUnavailable
                        }
                    } else if rebindDefault {
                        try bindInputDevice(defaultInputDeviceID(), on: input)
                    }
                    let inputFormat = input.outputFormat(forBus: 0)
                    guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                        throw AudioCaptureError.unavailableInput
                    }
                    // P2-20: prewarm the reusable buffer pool BEFORE the tap
                    // is installed. CoreAudio drives the tap on its realtime
                    // queue; allocating 10 PCM buffers there under `lock`
                    // (previously happened on the first buffer of every
                    // session because `poolFormat` was nil) risks priority
                    // inversion against non-realtime threads. Running the
                    // allocation on `engineQueue` before `installTap`/
                    // `engine.start` means the render tap's fast path only
                    // pops from a pre-populated pool.
                    converter.prewarm(for: inputFormat)
                    // AVFAudio raises ObjC exceptions here (for example when
                    // the cached format no longer matches the hardware after
                    // an input-device switch); Swift do/catch cannot intercept
                    // them, so route both calls through ObjCExceptionGuard.
                    // The tap format stays nil so it follows the node's live
                    // format: a device switch between the format read and the
                    // install (built-in 48 kHz vs Bluetooth HFP 16 kHz) can no
                    // longer raise a format-mismatch exception; the converter
                    // adapts to the buffers that actually arrive.
                    input.removeTap(onBus: 0)
                    if let exception = ObjCExceptionGuard.run({
                        input.installTap(
                            onBus: 0,
                            bufferSize: 960,
                            format: nil,
                            block: makeTapHandler(for: converter)
                        )
                    }) {
                        throw AudioCaptureError.engineException(exception.localizedDescription)
                    }
                    box.engine.prepare()
                    var startFailure: Error?
                    let startException = ObjCExceptionGuard.run {
                        do {
                            try box.engine.start()
                        } catch {
                            startFailure = error
                        }
                    }
                    if let failure = startException.map({
                        AudioCaptureError.engineException($0.localizedDescription)
                    }) ?? startFailure {
                        input.removeTap(onBus: 0)
                        box.engine.stop()
                        throw failure
                    }
                    var actualID = AudioDeviceID(0)
                    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
                    if let unit = input.audioUnit {
                        _ = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                                 kAudioUnitScope_Global, 0, &actualID, &size)
                    }
                    let uid = stringProperty(actualID, selector: kAudioDevicePropertyDeviceUID) ?? "unknown"
                    let hash = SHA256.hash(data: Data(uid.utf8)).prefix(6)
                        .map { String(format: "%02x", $0) }.joined()
                    continuation.resume(returning: [
                        "inputMode": selectedDeviceUID?.isEmpty == false ? "selected" : "systemDefault",
                        "defaultInputID": String(defaultInputDeviceID()), "actualInputID": String(actualID),
                        "inputUIDHash": hash,
                        "inputName": stringProperty(actualID, selector: kAudioObjectPropertyName) ?? "unknown",
                        "sampleRate": String(inputFormat.sampleRate), "channels": String(inputFormat.channelCount),
                    ])
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // CoreAudio invokes taps on its realtime queue, outside MainActor isolation.
    nonisolated static func makeTapHandler(for box: AudioConverterBox) -> AVAudioNodeTapBlock {
        { buffer, _ in box.process(buffer) }
    }

    func stop() async {
        let wasStarting = isStarting
        captureID = nil
        isStarting = false
        removeConfigurationObserver()
        guard isRunning || wasStarting || tapInstalled || converterBox != nil else { return }
        let converter = converterBox
        converterBox = nil
        resetEngine()
        await converter?.finish()
    }

    private func removeConfigurationObserver() {
        // Removing the observer first keeps an owner-initiated tear-down from
        // being misreported as a device interruption, and prevents leaking one
        // observer per session.
        if let configurationChangeObserver {
            NotificationCenter.default.removeObserver(configurationChangeObserver)
            self.configurationChangeObserver = nil
        }
    }

    func availableInputDevices() -> [AudioInputDevice] {
        Self.inputDevices()
    }

    nonisolated private static func selectInputDevice(uid: String, on inputNode: AVAudioInputNode) throws {
        guard let device = inputDevicesWithIDs().first(where: { $0.uid == uid }) else {
            throw AudioCaptureError.unavailableInput
        }
        try bindInputDevice(device.id, on: inputNode)
    }

    nonisolated private static func bindInputDevice(_ id: AudioDeviceID, on inputNode: AVAudioInputNode) throws {
        guard id != kAudioObjectUnknown, let audioUnit = inputNode.audioUnit else {
            throw AudioCaptureError.unavailableInput
        }
        var deviceID = id
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else { throw AudioCaptureError.unavailableInput }
    }

    private func resetEngine() {
        let wasTapped = tapInstalled
        tapInstalled = false
        isRunning = false
        let box = EngineBox(engine: engine)
        #if DEBUG
        if testStartEngineSession != nil { return }
        #endif
        Self.engineQueue.async {
            if wasTapped { box.engine.inputNode.removeTap(onBus: 0) }
            box.engine.stop()
        }
    }

    private static func inputDevices() -> [AudioInputDevice] {
        let devices = inputDevicesWithIDs()
        let defaultID = defaultInputDeviceID()
        return devices.map {
            AudioInputDevice(id: $0.uid, name: $0.name, isDefault: $0.id == defaultID)
        }.sorted {
            if $0.isDefault != $1.isDefault { return $0.isDefault }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    nonisolated private static func inputDevicesWithIDs() -> [(id: AudioDeviceID, uid: String, name: String)] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        ) == noErr else { return [] }
        var ids = [AudioDeviceID](
            repeating: 0,
            count: Int(size) / MemoryLayout<AudioDeviceID>.size
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &ids
        ) == noErr else { return [] }
        return ids.compactMap { id in
            guard hasInputStreams(deviceID: id),
                  let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(id, selector: kAudioObjectPropertyName) else {
                return nil
            }
            return (id, uid, name)
        }
    }

    nonisolated private static func hasInputStreams(deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr && size > 0
    }

    nonisolated private static func stringProperty(_ id: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return value?.takeUnretainedValue() as String?
    }

    nonisolated private static func defaultInputDeviceID() -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        _ = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &id
        )
        return id
    }
}

// Internal (not private) as a test seam: AudioTests drives the converter
// directly to cover the mid-session format-change pool rebuild (A2) and the
// dropped-frame diagnostics contract (A3). Not used outside this file in
// production code.
final class AudioConverterBox: @unchecked Sendable {
    private static let frameBytes = AudioCaptureService.outputSampleRate * 2 / 50
    // Accessed only on the conversion queue, including synchronous input callbacks.
    private var converter: AVAudioConverter?
    private var nextInput: AVAudioPCMBuffer?
    private var borrowedInput: AVAudioPCMBuffer?
    private var outputBuffer: AVAudioPCMBuffer?
    private var remainingFrames: Double = 0
    private var finished = false
    private let outputFormat: AVAudioFormat
    private let onFrame: @Sendable (Data, Double) -> Void
    private let onLevel: (@Sendable (Float) -> Void)?
    private let onDiagnostics: (@Sendable (Int) -> Void)?
    private let onCaptureEvent: (@Sendable (String, [String: String]) -> Void)?
    private let queue = DispatchQueue(label: "com.mouthpiece.audio-conversion", qos: .userInitiated)
    // P2-20: os_unfair_lock (heap-allocated because Swift stored properties
    // have no stable address) replaces NSLock so the render tap thread does
    // not hop through Foundation's scheduler-aware locking on contention.
    // Every lock/unlock pair here happens on one thread's stack frame, so
    // the "same thread must unlock" contract holds.
    private let lock: UnsafeMutablePointer<os_unfair_lock> = {
        let pointer = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        pointer.initialize(to: os_unfair_lock())
        return pointer
    }()
    private var queuedBuffers: [AVAudioPCMBuffer] = []
    private var availableBuffers: [AVAudioPCMBuffer] = []
    private var poolFormat: AVAudioFormat?
    private var poolCapacity: AVAudioFrameCount = 0
    private var droppedFrames = 0
    private var inputBuffers = 0
    private var inputFrames = 0
    private var emittedBuffers = 0
    private var emittedBytes = 0
    private var firstConversionError: AudioCaptureError?
    // P2-20 test seam: number of times the render path re-allocated the pool
    // while holding `lock` (i.e. hit the reactive branch in `process()`).
    // Prewarming from `startEngineSession` keeps this at 0 on the normal
    // path; only a genuine mid-session format change (A2/A3) bumps it.
    private var _allocationsUnderLock = 0
    private var drainScheduled = false
    private var accepting = true
    private var discarding = false
    private var pendingPCM = Data()
    private var smoothedLevel: Float = 0

    init(
        onFrame: @escaping @Sendable (Data, Double) -> Void,
        onLevel: (@Sendable (Float) -> Void)? = nil,
        onDiagnostics: (@Sendable (Int) -> Void)? = nil,
        onCaptureEvent: (@Sendable (String, [String: String]) -> Void)? = nil
    ) throws {
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(AudioCaptureService.outputSampleRate),
            channels: 1,
            interleaved: true
        ) else {
            throw AudioCaptureError.converterCreationFailed
        }
        self.outputFormat = outputFormat
        self.onFrame = onFrame
        self.onLevel = onLevel
        self.onDiagnostics = onDiagnostics
        self.onCaptureEvent = onCaptureEvent
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    // P2-20: read the reactive-allocation counter under lock so tests
    // observing it after `finish()` do not race with a still-running drain.
    var allocationsUnderLock: Int { withLock { _allocationsUnderLock } }

    var captureDiagnostics: [String: String] {
        withLock {
            var values = [
                "inputBuffers": String(inputBuffers), "inputFrames": String(inputFrames),
                "pcmBuffers": String(emittedBuffers), "pcmBytes": String(emittedBytes),
                "droppedFrames": String(droppedFrames),
            ]
            #if DEBUG
            if let firstInputMicroseconds { values["firstInputUs"] = String(firstInputMicroseconds) }
            if let firstPCMMicroseconds { values["firstPCMUs"] = String(firstPCMMicroseconds) }
            #endif
            if let firstConversionError { values["conversionError"] = firstConversionError.localizedDescription }
            return values
        }
    }

    func waitForFirstFrame(timeout: Duration) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        // ponytail: startup-only 10 ms checks; use a continuation if these bounded wakeups become measurable.
        while true {
            try Task.checkCancellation()
            let expired = ContinuousClock.now >= deadline
            let (frames, accepting, error) = withLock {
                // Freeze the attempt before scheduling a retry. A conversion
                // finishing just after this check must not feed the next one.
                if expired, emittedBuffers == 0, self.accepting { discarding = true }
                return (emittedBuffers, self.accepting, firstConversionError)
            }
            guard accepting else { throw CancellationError() }
            if frames > 0 { return }
            if let error { throw error }
            guard !expired else { throw AudioCaptureError.noAudioFrames }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    #if DEBUG
    // P3-7 test seam: how many frames actually ran the smoothed-level
    // computation. It is bumped only inside the `onLevel != nil` branch of
    // `emit`, so a dictation session (which passes `onLevel == nil`) keeps it
    // at 0 while the onboarding mic test (a real consumer) bumps it per frame.
    // Read under `lock`, mirroring `allocationsUnderLock`.
    private var _levelComputations = 0
    private let attemptStart = DispatchTime.now().uptimeNanoseconds
    private var firstInputMicroseconds: UInt64?
    private var firstPCMMicroseconds: UInt64?
    var levelComputations: Int { withLock { _levelComputations } }
    #endif

    // P2-20: called from `startEngineSession` on `engineQueue` BEFORE the
    // render tap is installed. Populates the pool with 10 buffers matching
    // the input format so the first tap callback pops instead of allocating.
    // Capacity mirrors the sizing used in the reactive branch of `process()`
    // (max(4_096, sampleRate / 10)); the tap installs with `bufferSize: 960`
    // frames of 20 ms audio, so 4_096-frame capacity absorbs any oversize
    // delivery CoreAudio may still choose to send.
    func prewarm(for format: AVAudioFormat) {
        guard format.sampleRate > 0, format.channelCount > 0 else { return }
        let capacity = AVAudioFrameCount(max(4_096, Int(format.sampleRate / 10)))
        let buffers = (0..<10).compactMap { _ in
            AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
        }
        withLock {
            availableBuffers = buffers
            poolFormat = format
            poolCapacity = capacity
        }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return body()
    }

    func process(_ input: AVAudioPCMBuffer) {
        let format = input.format
        os_unfair_lock_lock(lock)
        guard accepting else {
            os_unfair_lock_unlock(lock)
            return
        }
        #if DEBUG
        if inputBuffers == 0 { firstInputMicroseconds = (DispatchTime.now().uptimeNanoseconds - attemptStart) / 1_000 }
        #endif
        inputBuffers += 1
        inputFrames += Int(input.frameLength)
        guard input.frameLength > 0, format.sampleRate > 0, format.channelCount > 0 else {
            droppedFrames += 1
            os_unfair_lock_unlock(lock)
            return
        }
        // The tap is installed with a nil format, so a device switch changes
        // the buffer format mid-session; rebuild the reusable pool to match.
        // An input larger than the pool's capacity rebuilds too (sized to the
        // actual demand), so oversized frames are retried instead of dropped.
        // P2-20: `startEngineSession` prewarms the pool so this branch is
        // unreachable on the normal path; the counter proves that.
        if poolFormat != format || poolCapacity < input.frameLength {
            _allocationsUnderLock += 1
            let capacity = AVAudioFrameCount(max(4_096, max(Int(format.sampleRate / 10), Int(input.frameLength))))
            availableBuffers = (0..<10).compactMap { _ in
                AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
            }
            poolFormat = format
            poolCapacity = capacity
        }
        guard let reusable = availableBuffers.popLast() else {
            droppedFrames += 1
            os_unfair_lock_unlock(lock)
            return
        }
        os_unfair_lock_unlock(lock)
        guard Self.copy(input, into: reusable) else {
            withLock {
                droppedFrames += 1
                returnToPoolLocked(reusable)
            }
            return
        }
        os_unfair_lock_lock(lock)
        guard accepting else {
            returnToPoolLocked(reusable)
            os_unfair_lock_unlock(lock)
            return
        }
        queuedBuffers.append(reusable)
        let shouldSchedule = !drainScheduled
        drainScheduled = true
        os_unfair_lock_unlock(lock)
        if shouldSchedule {
            queue.async { [weak self] in self?.drain() }
        }
    }

    func finish(discardPending: Bool = false) async {
        withLock {
            accepting = false
            if discardPending {
                discarding = true
                queuedBuffers.removeAll()
            }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                defer { continuation.resume() }
                guard !finished else { return }
                finished = true
                if discardPending {
                    releaseConverter()
                    pendingPCM.removeAll()
                } else {
                    drain()
                    endStream()
                    emitRemainder()
                }
                reportDiagnostics()
            }
        }
    }

    private func reportDiagnostics() {
        onCaptureEvent?("Audio capture diagnostics", captureDiagnostics)
        let dropped = withLock { discarding ? 0 : droppedFrames }
        guard dropped > 0 else { return }
        onDiagnostics?(dropped)
    }

    // Must be called while `lock` is held. A device switch can rebuild the
    // pool while a buffer is in flight; returning one with a stale format
    // (or a smaller capacity) would loop corrupted audio when it is reused,
    // so retire mismatched buffers instead.
    private func returnToPoolLocked(_ buffer: AVAudioPCMBuffer) {
        guard buffer.format == poolFormat, buffer.frameCapacity == poolCapacity else { return }
        availableBuffers.append(buffer)
    }

    private func drain() {
        while true {
            os_unfair_lock_lock(lock)
            guard !queuedBuffers.isEmpty else {
                drainScheduled = false
                os_unfair_lock_unlock(lock)
                return
            }
            let input = queuedBuffers.removeFirst()
            os_unfair_lock_unlock(lock)
            if let converter, converter.inputFormat != input.format { endStream() }
            if converter == nil { converter = AVAudioConverter(from: input.format, to: outputFormat) }
            nextInput = input
            guard converter != nil else {
                failConversion(.converterCreationFailed)
                continue
            }
            let frames = Double(input.frameLength) * outputFormat.sampleRate / input.format.sampleRate
            remainingFrames += frames
            let capacity = AVAudioFrameCount(ceil(frames)) + 32
            if (outputBuffer?.frameCapacity ?? 0) < capacity {
                outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity)
            }
            convert(ending: false)
        }
    }

    private func endStream() {
        guard converter != nil else { return }
        convert(ending: true)
        releaseConverter()
    }

    private func releaseConverter() {
        converter = nil
        remainingFrames = 0
        withLock {
            if let nextInput { returnToPoolLocked(nextInput) }
            if let borrowedInput { returnToPoolLocked(borrowedInput) }
        }
        nextInput = nil
        borrowedInput = nil
    }

    private func failConversion(_ error: AudioCaptureError) {
        releaseConverter()
        recordConversionFailure(error)
    }

    private func convert(ending: Bool) {
        guard let converter, let output = outputBuffer else {
            failConversion(.converterFailed("Unable to allocate the output audio buffer."))
            return
        }
        while true {
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { [self] _, inputStatus in
                guard let input = nextInput else {
                    inputStatus.pointee = ending ? .endOfStream : .noDataNow
                    return nil
                }
                // .noDataNow does not release the last supplied samples. They
                // stay read-only until replaced here or the converter retires.
                if let borrowedInput { withLock { returnToPoolLocked(borrowedInput) } }
                borrowedInput = input
                nextInput = nil
                inputStatus.pointee = .haveData
                return input
            }
            guard status != .error else {
                failConversion(.converterFailed(error?.localizedDescription ?? "Unknown converter error"))
                return
            }
            // Bound draining by the supplied sample duration, allowing a
            // fractional frame at the resampling boundary.
            remainingFrames -= Double(output.frameLength)
            guard remainingFrames >= -1 else {
                failConversion(.converterFailed("Unexpected excess audio output."))
                return
            }
            if output.frameLength > 0 {
                guard let pointer = output.audioBufferList.pointee.mBuffers.mData else {
                    failConversion(.converterFailed("Missing audio output."))
                    return
                }
                appendOutput(pointer, frames: output.frameLength)
            }
            if ending, status == .endOfStream, remainingFrames <= 1 { return }
            if !ending, nextInput == nil, status == .inputRanDry || status == .haveData { return }
            guard status == .haveData, output.frameLength > 0 else {
                failConversion(.converterFailed("Audio conversion stopped before consuming its input."))
                return
            }
        }
    }

    private func appendOutput(_ pointer: UnsafeRawPointer, frames: AVAudioFrameCount) {
        pendingPCM.append(Data(bytes: pointer, count: Int(frames) * MemoryLayout<Int16>.size))
        while pendingPCM.count >= Self.frameBytes {
            emit(Data(pendingPCM.prefix(Self.frameBytes)))
            pendingPCM.removeFirst(Self.frameBytes)
        }
    }

    private func emitRemainder() {
        guard !pendingPCM.isEmpty else { return }
        emit(pendingPCM)
        pendingPCM.removeAll(keepingCapacity: true)
    }

    private func emit(_ data: Data) {
        let shouldEmit = withLock {
            guard !discarding else { return false }
            #if DEBUG
            if emittedBuffers == 0 { firstPCMMicroseconds = (DispatchTime.now().uptimeNanoseconds - attemptStart) / 1_000 }
            #endif
            emittedBuffers += 1
            emittedBytes += data.count
            return true
        }
        guard shouldEmit else { return }
        var sum = 0.0
        var count = 0
        data.withUnsafeBytes { bytes in
            for offset in stride(from: 0, to: bytes.count - 1, by: 2) {
                let sample = Int16(bitPattern: UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8)
                let normalized = Double(sample) / 32_768
                sum += normalized * normalized
                count += 1
            }
        }
        let rms = count == 0 ? 0 : sqrt(sum / Double(count))
        onFrame(data, rms)
        // P3-7: the smoothed-level metering is a side path only the onboarding
        // mic test consumes; the dictation session passes `onLevel == nil`.
        // Skip the per-frame log10 + smoothing there entirely — that is the
        // win. Gating is safe because `onLevel` is an immutable `let` fixed for
        // the whole session, so it never flips between frames.
        if let onLevel {
            smoothedLevel = AudioCaptureService.normalizedLevel(rms: rms, previous: smoothedLevel)
            #if DEBUG
            withLock { _levelComputations += 1 }
            #endif
            onLevel(smoothedLevel)
        }
    }

    func recordConversionFailure(_ error: AudioCaptureError) {
        let first = withLock {
            guard firstConversionError == nil else { return false }
            firstConversionError = error
            if emittedBuffers == 0 { discarding = true }
            return true
        }
        if first { onCaptureEvent?("Audio conversion failed", ["error": error.localizedDescription]) }
    }

    private static func copy(_ input: AVAudioPCMBuffer, into copy: AVAudioPCMBuffer) -> Bool {
        guard input.frameLength <= copy.frameCapacity else { return false }
        copy.frameLength = input.frameLength
        let source = UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList)
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard source.count == destination.count else { return false }
        for index in source.indices {
            guard let sourceData = source[index].mData,
                  let destinationData = destination[index].mData else { return false }
            let byteCount = min(Int(source[index].mDataByteSize), Int(destination[index].mDataByteSize))
            memcpy(destinationData, sourceData, byteCount)
            destination[index].mDataByteSize = UInt32(byteCount)
        }
        return true
    }
}

enum WAVEncoder {
    static func pcm16Mono(_ pcm: Data, sampleRate: Int = 16_000) -> Data {
        var output = Data(capacity: 44 + pcm.count)
        output.appendASCII("RIFF")
        output.appendUInt32LE(UInt32(36 + pcm.count))
        output.appendASCII("WAVEfmt ")
        output.appendUInt32LE(16)
        output.appendUInt16LE(1)
        output.appendUInt16LE(1)
        output.appendUInt32LE(UInt32(sampleRate))
        output.appendUInt32LE(UInt32(sampleRate * 2))
        output.appendUInt16LE(2)
        output.appendUInt16LE(16)
        output.appendASCII("data")
        output.appendUInt32LE(UInt32(pcm.count))
        output.append(pcm)
        return output
    }
}

private extension Data {
    mutating func appendASCII(_ value: String) {
        append(contentsOf: value.utf8)
    }

    mutating func appendUInt16LE(_ value: UInt16) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }

    mutating func appendUInt32LE(_ value: UInt32) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }
}
