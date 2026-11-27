import AVFoundation
import Foundation
import Observation

/// Crash-proof `AVAudioSession` & silent keepalive `AVAudioPlayer` coordinator strictly
/// gated to Floating PiP mode.
///
/// Uses an in-memory 1-second silent PCM WAV `AVAudioPlayer` instead of `AVAudioEngine`
/// so iOS / LiveContainer audio route changes never throw uncatchable Obj-C `NSException`s.
@MainActor
@Observable
public final class AudioLifecycleCoordinator {
    public private(set) var isSessionActive = false
    public private(set) var requiresManualPiPResume = false
    public private(set) var isSpeakerMutedForRouteDrop = false
    public private(set) var lastAudioError: String?

    private var silentPlayer: AVAudioPlayer?
    private var observers: [any NSObjectProtocol] = []
    private var pipArmed = false
    private var observersRegistered = false

    public init() {}

    public func ensureObserversRegistered() {
        guard !observersRegistered else { return }
        observersRegistered = true
        registerObservers()
    }

    public func activateForPiP() {
        ensureObserversRegistered()
        pipArmed = true
        requiresManualPiPResume = false
        startSilentAudioSession()
    }

    public func deactivateForForegroundOrPiPOff() {
        pipArmed = false
        requiresManualPiPResume = false
        stopSilentAudioSession()
    }

    public func handleForegroundActive() {
        if pipArmed && !isSessionActive {
            startSilentAudioSession()
        } else if !pipArmed && isSessionActive {
            stopSilentAudioSession()
        }
    }

    private func startSilentAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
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

    private func stopSilentAudioSession() {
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
                    self?.silentPlayer = nil
                    if self?.pipArmed == true {
                        self?.startSilentAudioSession()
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
