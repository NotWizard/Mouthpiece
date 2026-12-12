import Foundation

struct SpeechActivityGate: Sendable {
    struct Result: Equatable, Sendable {
        let rms: Double
        let visualLevel: Float
        let speechDetected: Bool
        let speechDetectedEver: Bool
    }

    private static let minimumNoiseFloor = 0.0015
    private static let minimumSpeechRMS = 0.014
    private static let openSNR = 10.0
    private static let closeSNR = 6.0
    private static let minimumSpeechMilliseconds = 220
    private static let hangoverMilliseconds = 320
    private static let preRollMilliseconds = 300
    private static let visualFloorDBFS = -44.0

    private let sampleRate: Int
    private var stage = Stage.idle
    private var activeMilliseconds = 0
    private var silenceMilliseconds = 0
    private var noiseFloor = Self.minimumNoiseFloor
    private var totalBytes = 0
    private var candidateStartByte: Int?
    private var firstSpeechByte: Int?
    // Write-once session onset: the first confirmed speech byte of the whole
    // session. Unlike firstSpeechByte, it survives gate reopens so trimmed()
    // never drops earlier sentences after an inter-sentence pause.
    private var sessionFirstSpeechByte: Int?
    private var lastSpeechByte: Int?
    private var visualLevel: Float = 0
    private var visualPeakDBFS = visualFloorDBFS
    private(set) var speechDetectedEver = false
    private(set) var peakRMS = 0.0

    init(sampleRate: Int = AudioCaptureService.outputSampleRate) {
        self.sampleRate = sampleRate
    }

    mutating func consume(_ pcm16: Data, rms precomputedRMS: Double? = nil) -> Result {
        let frameStart = totalBytes
        totalBytes += pcm16.count
        let frameMilliseconds = max(1, pcm16.count * 1_000 / max(1, sampleRate * 2))
        let rms = precomputedRMS ?? Self.rms(pcm16)
        peakRMS = max(peakRMS, rms)
        let snr = 20 * log10(max(Self.minimumNoiseFloor, rms) / max(Self.minimumNoiseFloor, noiseFloor))
        let aboveOpen = rms >= Self.minimumSpeechRMS && snr >= Self.openSNR
        let aboveClose = rms >= Self.minimumSpeechRMS * 0.62 && snr >= Self.closeSNR
        var speechDetected = false

        switch stage {
        case .speaking, .hangover:
            if aboveClose {
                stage = .speaking
                activeMilliseconds = max(Self.minimumSpeechMilliseconds, activeMilliseconds + frameMilliseconds)
                silenceMilliseconds = 0
                speechDetected = true
                lastSpeechByte = totalBytes
            } else {
                silenceMilliseconds += frameMilliseconds
                if silenceMilliseconds <= Self.hangoverMilliseconds {
                    stage = .hangover
                    speechDetected = true
                } else {
                    stage = .idle
                    activeMilliseconds = 0
                    silenceMilliseconds = 0
                    candidateStartByte = nil
                }
            }
        case .idle, .preSpeech:
            if aboveOpen {
                if stage == .idle { candidateStartByte = frameStart }
                stage = .preSpeech
                activeMilliseconds += frameMilliseconds
                silenceMilliseconds = 0
                if activeMilliseconds >= Self.minimumSpeechMilliseconds {
                    stage = .speaking
                    speechDetected = true
                    speechDetectedEver = true
                    let preRollBytes = sampleRate * 2 * Self.preRollMilliseconds / 1_000
                    firstSpeechByte = max(0, (candidateStartByte ?? frameStart) - preRollBytes)
                    // Pin the session onset on the first confirmation only; the
                    // gate reopens from .idle after ~320ms of silence, and
                    // overwriting this would discard every earlier utterance.
                    if sessionFirstSpeechByte == nil { sessionFirstSpeechByte = firstSpeechByte }
                    lastSpeechByte = totalBytes
                }
            } else {
                stage = .idle
                activeMilliseconds = 0
                silenceMilliseconds = 0
                candidateStartByte = nil
            }
        }

        let activeForNoise = stage == .speaking || stage == .hangover || aboveOpen
        if !activeForNoise || rms <= noiseFloor {
            let alpha = activeForNoise ? 0.015 : 0.08
            noiseFloor += (max(Self.minimumNoiseFloor, rms) - noiseFloor) * alpha
        }
        updateWaveform(rms: rms, active: aboveOpen, milliseconds: frameMilliseconds)
        speechDetectedEver = speechDetectedEver || speechDetected
        return Result(
            rms: rms,
            visualLevel: visualLevel,
            speechDetected: speechDetected,
            speechDetectedEver: speechDetectedEver
        )
    }

    // The 320 ms speech hangover protects word endings, but should not keep
    // the meter up. Only the display tracks the recent peak, never the PCM gate.
    private mutating func updateWaveform(rms: Double, active: Bool, milliseconds: Int) {
        let seconds = Double(milliseconds) / 1_000
        var target: Float = 0
        if active {
            let db = min(0, 20 * log10(rms))
            // Keep absolute headroom up to 0 dBFS. Emphasize softer syllables
            // following a peak without amplifying the first sound to full scale.
            visualPeakDBFS = max(db, visualPeakDBFS - 9 * seconds)
            let absolute = (db - Self.visualFloorDBFS) / -Self.visualFloorDBFS
            let contrast = min(1, (visualPeakDBFS - db) / 18)
            target = Float(absolute * (1 - 0.5 * contrast))
        }
        let timeConstant = target > visualLevel ? 0.035 : (active ? 0.055 : 0.040)
        visualLevel += (target - visualLevel) * Float(1 - exp(-seconds / timeConstant))
        if !active && visualLevel < 0.015 {
            visualLevel = 0
            visualPeakDBFS = Self.visualFloorDBFS
        }
    }

    func trimmed(_ pcm16: Data) -> Data {
        guard speechDetectedEver, let sessionFirstSpeechByte, let lastSpeechByte else { return pcm16 }
        let tailBytes = sampleRate * 2 * Self.hangoverMilliseconds / 1_000
        let lower = min(max(0, sessionFirstSpeechByte), pcm16.count)
        let upper = min(pcm16.count, max(lower, lastSpeechByte + tailBytes))
        return Data(pcm16[lower..<upper])
    }

    private enum Stage: Sendable {
        case idle
        case preSpeech
        case speaking
        case hangover
    }

    private static func rms(_ pcm16: Data) -> Double {
        guard pcm16.count >= 2 else { return 0 }
        var sum = 0.0
        var count = 0
        pcm16.withUnsafeBytes { bytes in
            for offset in stride(from: 0, to: bytes.count - 1, by: 2) {
                let value = Int16(bitPattern: UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8)
                let normalized = Double(value) / 32_768
                sum += normalized * normalized
                count += 1
            }
        }
        return count == 0 ? 0 : sqrt(sum / Double(count))
    }
}
