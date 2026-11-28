import AVFoundation
import Foundation
import Observation

/// 5 pure-math synthesized acoustic cues generated in-memory as 16-bit LE mono 44.1 kHz RIFF/WAV
/// buffers (zero bundled audio assets, zero CoreAudio graph allocations at cold boot).
public enum AudioCue: String, CaseIterable, Identifiable, Sendable {
    case scannerLoop = "scanner_loop"
    case buyLock = "buy_lock"
    case sellLock = "sell_lock"
    case noSignal = "no_signal"
    case safeMarginReached = "safe_margin_reached"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .scannerLoop: return "Scanner Loop"
        case .buyLock: return "BUY (CALL) Lock"
        case .sellLock: return "SELL (PUT) Lock"
        case .noSignal: return "NO SIGNAL"
        case .safeMarginReached: return "Safe-Margin"
        }
    }

    public var durationSeconds: Double {
        switch self {
        case .scannerLoop: return 0.650
        case .buyLock: return 0.360
        case .sellLock: return 0.310
        case .noSignal: return 0.095
        case .safeMarginReached: return 0.420
        }
    }

    public var maxGain: Double {
        switch self {
        case .scannerLoop: return 0.14
        case .buyLock: return 0.32
        case .sellLock: return 0.33
        case .noSignal: return 0.18
        case .safeMarginReached: return 0.24
        }
    }
}

/// LiveContainer-safe zero-asset PCM WAV cue player backed strictly by lazy `AVAudioPlayer(data:)`.
///
/// Safety Guarantees:
/// - `init()` performs pure math WAV buffer pre-encoding ONLY (zero CoreAudio / `AVAudioPlayer` creation at launch).
/// - `AVAudioPlayer` instances are created lazily on first `play(_:)` and rebuilt after `mediaServicesWereReset`.
/// - Coordinates `AVAudioSession` exclusively through `AudioLifecycleCoordinator`.
/// - Enforces a 15-second scanner loop watchdog and safe-margin rising-edge cooldown (`4.0s`, max 2/signal).
@MainActor
@Observable
public final class SynthesizedAudioEngine: NSObject {
    public nonisolated static let sampleRate: Int = 44_100
    public nonisolated static let scannerWatchdogSeconds: TimeInterval = 15.0
    public nonisolated static let safeMarginCooldownSeconds: TimeInterval = 4.0
    public nonisolated static let maxSafeMarginAlertsPerSignal: Int = 2

    public var audioEnabled: Bool = true
    public private(set) var isScannerLoopPlaying: Bool = false

    private let audioCoordinator: AudioLifecycleCoordinator
    private let wavCache: [AudioCue: Data]
    private var players: [AudioCue: AVAudioPlayer] = [:]
    private nonisolated(unsafe) var scannerWatchdogTask: Task<Void, Never>?

    private var lastSafeMarginSignalID: String?
    private var safeMarginTriggerCountForSignal: Int = 0
    private var lastSafeMarginAlertMonotonic: TimeInterval = -100.0

    public init(audioCoordinator: AudioLifecycleCoordinator) {
        self.audioCoordinator = audioCoordinator
        var preencoded: [AudioCue: Data] = [:]
        preencoded.reserveCapacity(AudioCue.allCases.count)
        for cue in AudioCue.allCases {
            preencoded[cue] = Self.synthesizeWAV(for: cue)
        }
        self.wavCache = preencoded
        super.init()

        self.audioCoordinator.onMediaServicesReset = { [weak self] in
            self?.handleMediaServicesReset()
        }
    }

    deinit {
        scannerWatchdogTask?.cancel()
    }

    public func cachedWAVData(for cue: AudioCue) -> Data? {
        wavCache[cue]
    }

    public func stop() {
        stopScannerLoop()
        for player in players.values {
            player.stop()
        }
        audioCoordinator.deactivateSynthesizedCueAfterIdle(graceSeconds: 0.1)
    }

    public func handleMediaServicesReset() {
        scannerWatchdogTask?.cancel()
        scannerWatchdogTask = nil
        isScannerLoopPlaying = false
        for player in players.values {
            player.stop()
        }
        players.removeAll()
    }

    /// Starts the looping 650ms electronic scanner pulse with a strict 15-second watchdog.
    public func startScannerLoop() {
        guard audioEnabled, !audioCoordinator.isSpeakerMutedForRouteDrop else { return }
        guard audioCoordinator.activateForSynthesizedCue() else { return }
        guard let player = lazyPlayer(for: .scannerLoop) else { return }

        if player.isPlaying {
            player.stop()
        }
        player.numberOfLoops = -1
        player.currentTime = 0
        player.volume = 1.0
        player.play()
        isScannerLoopPlaying = true

        scannerWatchdogTask?.cancel()
        let timeoutNs = UInt64(Self.scannerWatchdogSeconds * 1_000_000_000)
        scannerWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard !Task.isCancelled, let self else { return }
            self.stopScannerLoop()
        }
    }

    public func stopScannerLoop() {
        scannerWatchdogTask?.cancel()
        scannerWatchdogTask = nil
        if let player = players[.scannerLoop], player.isPlaying {
            player.stop()
            player.currentTime = 0
        }
        isScannerLoopPlaying = false
        if !anyPlayerActive() {
            audioCoordinator.deactivateSynthesizedCueAfterIdle()
        }
    }

    /// Plays a one-shot synthesized cue (or triggers scanner preview) with rapid-retrigger reset.
    public func play(_ cue: AudioCue, forcePreview: Bool = false) {
        guard (audioEnabled || forcePreview), !audioCoordinator.isSpeakerMutedForRouteDrop else { return }

        if cue != .scannerLoop && isScannerLoopPlaying {
            stopScannerLoop()
        }

        guard audioCoordinator.activateForSynthesizedCue() else { return }
        guard let player = lazyPlayer(for: cue) else { return }

        if player.isPlaying {
            player.stop()
        }
        player.numberOfLoops = 0
        player.currentTime = 0
        player.volume = 1.0
        player.play()
    }

    /// Rising-edge gated safe-margin alert: enforces 4.0s cooldown and max 2 plays per locked signal.
    @discardableResult
    public func playSafeMarginIfEligible(
        signalID: String,
        nowMonotonicSec: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        if lastSafeMarginSignalID != signalID {
            lastSafeMarginSignalID = signalID
            safeMarginTriggerCountForSignal = 0
            lastSafeMarginAlertMonotonic = -100.0
        }
        guard safeMarginTriggerCountForSignal < Self.maxSafeMarginAlertsPerSignal else { return false }
        guard (nowMonotonicSec - lastSafeMarginAlertMonotonic) >= Self.safeMarginCooldownSeconds else { return false }

        safeMarginTriggerCountForSignal += 1
        lastSafeMarginAlertMonotonic = nowMonotonicSec
        play(.safeMarginReached)
        return true
    }

    public func resetSafeMarginQuota(for signalID: String? = nil) {
        if signalID == nil || signalID == lastSafeMarginSignalID {
            lastSafeMarginSignalID = nil
            safeMarginTriggerCountForSignal = 0
            lastSafeMarginAlertMonotonic = -100.0
        }
    }

    // MARK: - Lazy AVAudioPlayer Pool

    private func lazyPlayer(for cue: AudioCue) -> AVAudioPlayer? {
        if let existing = players[cue] {
            return existing
        }
        guard let data = wavCache[cue] else { return nil }
        do {
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            player.prepareToPlay()
            players[cue] = player
            return player
        } catch {
            CrashAndErrorLogger.shared.log(.warning, category: "Audio", "Failed creating AVAudioPlayer for \(cue.rawValue): \(error.localizedDescription)")
            return nil
        }
    }

    private func anyPlayerActive() -> Bool {
        players.values.contains { $0.isPlaying }
    }

    // MARK: - Pure-Math 16-bit LE Mono 44.1 kHz RIFF/WAV Synthesis

    public nonisolated static func synthesizeWAV(for cue: AudioCue) -> Data {
        let sr = Double(sampleRate)
        let totalSamples = max(1, Int((cue.durationSeconds * sr).rounded()))
        var samples = [Double](repeating: 0.0, count: totalSamples)
        let twoPi = 2.0 * Double.pi

        switch cue {
        case .scannerLoop:
            // 650ms subtle radar pulse: 1320 Hz + 2640 Hz with soft bell envelope & zero-crossing tail
            let activeDuration = 0.240
            let activeSamples = min(totalSamples, Int((activeDuration * sr).rounded()))
            for i in 0..<activeSamples {
                let t = Double(i) / sr
                let env = sin(Double.pi * Double(i) / Double(max(1, activeSamples - 1)))
                let shapedEnv = pow(env, 1.35)
                let wave = 0.72 * sin(twoPi * 1320.0 * t) + 0.28 * sin(twoPi * 2640.0 * t)
                samples[i] = cue.maxGain * shapedEnv * wave
            }
            applyCosineFade(&samples, fadeMs: 8.0, sampleRate: sr)

        case .buyLock:
            // 360ms ascending major chord arpeggio: C5 (0ms) + E5 (+45ms) + G5/C6 (+90ms)
            let notes: [(freq: Double, startSec: Double, weight: Double, decay: Double)] = [
                (523.25, 0.000, 0.36, 7.5),   // C5
                (659.25, 0.045, 0.34, 7.0),   // E5
                (783.99, 0.090, 0.26, 6.5),   // G5
                (1046.50, 0.090, 0.22, 8.0),  // C6
            ]
            for i in 0..<totalSamples {
                let t = Double(i) / sr
                var sum = 0.0
                for n in notes where t >= n.startSec {
                    let dt = t - n.startSec
                    let attack = min(1.0, dt / 0.008)
                    let env = attack * exp(-n.decay * dt)
                    sum += n.weight * env * sin(twoPi * n.freq * dt)
                }
                samples[i] = cue.maxGain * sum
            }
            applyCosineFade(&samples, fadeMs: 8.0, sampleRate: sr)

        case .sellLock:
            // 310ms descending fifth two-step chime: A4/A3 (0ms) -> E4/E3 (+115ms)
            let splitSec = 0.115
            for i in 0..<totalSamples {
                let t = Double(i) / sr
                var sum = 0.0
                if t < 0.180 {
                    let attack = min(1.0, t / 0.006)
                    let env = attack * exp(-10.0 * t)
                    sum += env * (0.62 * sin(twoPi * 440.0 * t) + 0.38 * sin(twoPi * 220.0 * t))
                }
                if t >= splitSec {
                    let dt = t - splitSec
                    let attack = min(1.0, dt / 0.006)
                    let env = attack * exp(-8.5 * dt)
                    sum += env * (0.62 * sin(twoPi * 329.63 * dt) + 0.38 * sin(twoPi * 164.81 * dt))
                }
                samples[i] = cue.maxGain * sum
            }
            applyCosineFade(&samples, fadeMs: 8.0, sampleRate: sr)

        case .noSignal:
            // 95ms muted downward chirp 310 -> 230 Hz with 4ms cosine fade
            var phase = 0.0
            let f0 = 310.0
            let f1 = 230.0
            for i in 0..<totalSamples {
                let progress = Double(i) / Double(max(1, totalSamples - 1))
                let freq = f0 + (f1 - f0) * progress
                phase += twoPi * freq / sr
                let env = exp(-4.0 * progress)
                samples[i] = cue.maxGain * env * sin(phase)
            }
            applyCosineFade(&samples, fadeMs: 4.0, sampleRate: sr)

        case .safeMarginReached:
            // 420ms crystal shimmer: B5 (987.77 Hz) + F#6 (1479.98 Hz)
            for i in 0..<totalSamples {
                let t = Double(i) / sr
                let attack = min(1.0, t / 0.010)
                let env = attack * exp(-5.8 * t)
                let b5 = 0.62 * sin(twoPi * 987.77 * t)
                let fs6 = 0.38 * sin(twoPi * 1479.98 * t)
                samples[i] = cue.maxGain * env * (b5 + fs6)
            }
            applyCosineFade(&samples, fadeMs: 10.0, sampleRate: sr)
        }

        return encodePCM16MonoWAV(samples: samples, sampleRate: sampleRate, maxGainClamp: min(0.35, cue.maxGain))
    }

    private nonisolated static func applyCosineFade(_ samples: inout [Double], fadeMs: Double, sampleRate: Double) {
        let fadeSamples = min(samples.count / 2, max(1, Int((fadeMs / 1000.0 * sampleRate).rounded())))
        guard fadeSamples > 0 else { return }
        for i in 0..<fadeSamples {
            let w = 0.5 * (1.0 - cos(Double.pi * Double(i) / Double(fadeSamples)))
            samples[i] *= w
            samples[samples.count - 1 - i] *= w
        }
    }

    private nonisolated static func encodePCM16MonoWAV(samples: [Double], sampleRate: Int, maxGainClamp: Double) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let bytesPerSample = Int(bitsPerSample / 8)
        let dataByteCount = UInt32(samples.count * Int(numChannels) * bytesPerSample)
        let chunkSize = UInt32(36) + dataByteCount
        let byteRate = UInt32(sampleRate) * UInt32(numChannels) * UInt32(bytesPerSample)
        let blockAlign = numChannels * UInt16(bytesPerSample)

        var data = Data()
        data.reserveCapacity(44 + Int(dataByteCount))
        data.append(contentsOf: "RIFF".utf8)
        data.append(littleEndian: chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        data.append(littleEndian: UInt32(16))
        data.append(littleEndian: UInt16(1)) // PCM
        data.append(littleEndian: numChannels)
        data.append(littleEndian: UInt32(sampleRate))
        data.append(littleEndian: byteRate)
        data.append(littleEndian: blockAlign)
        data.append(littleEndian: bitsPerSample)
        data.append(contentsOf: "data".utf8)
        data.append(littleEndian: dataByteCount)

        let clamp = max(0.01, min(0.35, maxGainClamp))
        for raw in samples {
            let clamped = max(-clamp, min(clamp, raw))
            let scaled = Int16(max(-32767.0, min(32767.0, (clamped * 32767.0).rounded())))
            data.append(littleEndian: scaled)
        }
        return data
    }
}

extension SynthesizedAudioEngine: AVAudioPlayerDelegate {
    public nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if !self.anyPlayerActive() {
                self.isScannerLoopPlaying = false
                self.audioCoordinator.deactivateSynthesizedCueAfterIdle()
            }
        }
    }

    public nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        let message = error?.localizedDescription ?? "unknown decode error"
        Task { @MainActor [weak self] in
            CrashAndErrorLogger.shared.log(.warning, category: "Audio", "Synthesized cue decode error: \(message)")
            self?.isScannerLoopPlaying = false
            self?.audioCoordinator.deactivateSynthesizedCueAfterIdle()
        }
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
