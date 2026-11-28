import AVFoundation
import Foundation
import Observation

/// Sole `AVAudioSession` owner using priority refcounting (`pipArmed` vs. `isSynthAudioActive`)
/// and an in-memory silent PCM WAV keepalive `AVAudioPlayer` (zero `AVAudioEngine`).
///
/// Priority Rules:
/// - `activateForSynthesizedCue()` NEVER downgrades `.playback` while `pipArmed == true`;
///   it configures `.ambient + .mixWithOthers` only when `!pipArmed`.
/// - `activateForPiP()` upgrades directly to `.playback` without calling `setActive(false)`.
/// - Session deactivation runs only when `!pipArmed && !isSynthAudioActive` via a cancellable
///   2.5s idle `Task` so rapid back-to-back cues avoid audio session thrashing.
@MainActor
@Observable
public final class AudioLifecycleCoordinator {
    public private(set) var isSessionActive = false
    public private(set) var isSynthAudioActive = false
    public private(set) var requiresManualPiPResume = false
    public private(set) var isSpeakerMutedForRouteDrop = false
    public private(set) var lastAudioError: String?

    /// Invoked on `@MainActor` when iOS resets media services so `SynthesizedAudioEngine`
    /// can discard and lazily rebuild its `AVAudioPlayer` instances.
    public var onMediaServicesReset: (@MainActor () -> Void)?

    private var silentPlayer: AVAudioPlayer?
    private nonisolated(unsafe) var observers: [any NSObjectProtocol] = []
    private nonisolated(unsafe) var idleDeactivationTask: Task<Void, Never>?
    private var pipArmed = false
    private var observersRegistered = false

    public init() {}

    deinit {
        idleDeactivationTask?.cancel()
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    public func stop() {
        idleDeactivationTask?.cancel()
        idleDeactivationTask = nil
        pipArmed = false
        isSynthAudioActive = false
        requiresManualPiPResume = false
        isSpeakerMutedForRouteDrop = false
        silentPlayer?.stop()
        silentPlayer = nil
        if isSessionActive {
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            isSessionActive = false
        }
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        observers.removeAll()
        observersRegistered = false
    }

    public func ensureObserversRegistered() {
        guard !observersRegistered else { return }
        observersRegistered = true
        registerObservers()
    }

    public func activateForPiP() {
        ensureObserversRegistered()
        idleDeactivationTask?.cancel()
        idleDeactivationTask = nil
        pipArmed = true
        requiresManualPiPResume = false
        startSilentAudioSession()
    }

    public func deactivateForForegroundOrPiPOff() {
        pipArmed = false
        requiresManualPiPResume = false
        silentPlayer?.stop()
        if !isSynthAudioActive {
            deactivateSessionNow()
        } else {
            scheduleIdleDeactivation()
        }
    }

    /// Activates the audio session for a synthesized PCM WAV cue without ever downgrading
    /// an active PiP `.playback` session.
    @discardableResult
    public func activateForSynthesizedCue() -> Bool {
        ensureObserversRegistered()
        idleDeactivationTask?.cancel()
        idleDeactivationTask = nil
        isSynthAudioActive = true

        if pipArmed {
            if !isSessionActive {
                startSilentAudioSession()
            }
            return isSessionActive
        }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.ambient, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            isSessionActive = true
            lastAudioError = nil
            return true
        } catch {
            lastAudioError = error.localizedDescription
            CrashAndErrorLogger.shared.log(.warning, category: "Audio", "Synthesized cue session activation failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Marks synthesized cue playback idle and schedules a cancellable 2.5s deactivation grace period.
    public func deactivateSynthesizedCueAfterIdle(graceSeconds: TimeInterval = 2.5) {
        isSynthAudioActive = false
        guard !pipArmed else { return }
        scheduleIdleDeactivation(graceSeconds: graceSeconds)
    }

    /// Explicitly clears route-drop speaker mute when the user triggers an audio preview.
    public func clearRouteDropMuteForUserPreview() {
        isSpeakerMutedForRouteDrop = false
    }

    public func handleForegroundActive() {
        isSpeakerMutedForRouteDrop = false
        if pipArmed && !isSessionActive {
            startSilentAudioSession()
        } else if !pipArmed && !isSynthAudioActive && isSessionActive {
            deactivateSessionNow()
        }
    }

    private func scheduleIdleDeactivation(graceSeconds: TimeInterval = 2.5) {
        idleDeactivationTask?.cancel()
        let clampedNs = UInt64(max(0.1, graceSeconds) * 1_000_000_000)
        idleDeactivationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: clampedNs)
            guard !Task.isCancelled, let self else { return }
            if !self.pipArmed && !self.isSynthAudioActive && self.isSessionActive {
                self.deactivateSessionNow()
            }
        }
    }

    private func startSilentAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            // Upgrade directly to exclusive .playback (no .mixWithOthers so iOS PiP remains eligible)
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)

            if silentPlayer == nil {
                let wavData = Self.makeSilentWAVData(durationSeconds: 1, sampleRate: 8000)
                let player = try AVAudioPlayer(data: wavData)
                player.numberOfLoops = -1
                player.volume = 0.0
                player.prepareToPlay()
                self.silentPlayer = player
            }
            silentPlayer?.volume = 0.0
            silentPlayer?.play()
            isSessionActive = true
            lastAudioError = nil
            CrashAndErrorLogger.shared.log(.info, category: "Audio", "PiP silent audio session activated")
        } catch {
            isSessionActive = false
            lastAudioError = error.localizedDescription
            CrashAndErrorLogger.shared.log(.error, category: "Audio", "Failed to activate PiP audio: \(error.localizedDescription)")
        }
    }

    private func deactivateSessionNow() {
        idleDeactivationTask?.cancel()
        idleDeactivationTask = nil
        silentPlayer?.stop()
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        isSessionActive = false
    }

    private func registerObservers() {
        let nc = NotificationCenter.default

        observers.append(
            nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let rawOpts = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
                Task { @MainActor [weak self] in
                    await self?.handleInterruption(rawType: rawType, rawOptions: rawOpts)
                }
            }
        )

        observers.append(
            nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
                let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                Task { @MainActor [weak self] in
                    self?.handleRouteChange(rawReason: rawReason)
                }
            }
        )

        observers.append(
            nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.silentPlayer = nil
                    self.isSessionActive = false
                    self.onMediaServicesReset?()
                    if self.pipArmed {
                        self.startSilentAudioSession()
                    }
                }
            }
        )
    }

    private func handleInterruption(rawType: UInt?, rawOptions: UInt?) async {
        guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            silentPlayer?.pause()
            isSynthAudioActive = false
            isSessionActive = false
        case .ended:
            guard pipArmed else { return }
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions ?? 0)
            if options.contains(.shouldResume) {
                for _ in 0..<2 {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    startSilentAudioSession()
                    if isSessionActive {
                        requiresManualPiPResume = false
                        return
                    }
                }
            }
            requiresManualPiPResume = true
        @unknown default:
            break
        }
    }

    private func handleRouteChange(rawReason: UInt?) {
        guard let rawReason, let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }
        if reason == .oldDeviceUnavailable {
            isSpeakerMutedForRouteDrop = true
            silentPlayer?.volume = 0.0
        } else if reason == .newDeviceAvailable {
            isSpeakerMutedForRouteDrop = false
        }
    }

    /// Generates a valid 16-bit mono PCM silent WAV buffer in memory (zero bundle asset needed).
    private static func makeSilentWAVData(durationSeconds: Int, sampleRate: Int) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let numSamples = max(1, durationSeconds * sampleRate)
        let dataByteCount = UInt32(numSamples * Int(numChannels) * Int(bitsPerSample / 8))
        let chunkSize = UInt32(36) + dataByteCount
        let byteRate = UInt32(sampleRate) * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)

        var data = Data()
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
        data.append(Data(count: Int(dataByteCount)))
        return data
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
