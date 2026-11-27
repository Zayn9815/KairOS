import AVFoundation
import Foundation
import Observation

/// Serialized 4-observer `AVAudioSession` / `AVAudioEngine` lifecycle coordinator.
///
/// Discipline:
/// - Stops `AVAudioEngine` and deactivates `AVAudioSession` (`notifyOthersOnDeactivation`)
///   whenever foregrounded in Split-Deck or PiP is disabled.
/// - Activates `.playback` + `.moviePlayback` strictly when arming Floating PiP.
/// - Handles interruption (2 bounded retries spaced 600 ms on `.shouldResume`, else surfaces
///   `"Tap to Resume PiP"`), `AVAudioEngineConfigurationChange`, `routeChangeNotification`
///   (mutes speaker on `.oldDeviceUnavailable`, stays `.playback` on CarPlay), and
///   `mediaServicesWereResetNotification`.
@MainActor
@Observable
public final class AudioLifecycleCoordinator {
    public private(set) var isSessionActive = false
    public private(set) var requiresManualPiPResume = false
    public private(set) var isSpeakerMutedForRouteDrop = false
    public private(set) var lastAudioError: String?

    private var audioEngine = AVAudioEngine()
    private var silentSourceNode: AVAudioSourceNode?
    private var observers: [any NSObjectProtocol] = []
    private var pipArmed = false

    public init() {
        registerObservers()
    }

    public func activateForPiP() {
        pipArmed = true
        requiresManualPiPResume = false
        startAudioSessionAndSilentGraph()
    }

    public func deactivateForForegroundOrPiPOff() {
        pipArmed = false
        requiresManualPiPResume = false
        stopEngineAndDeactivateSession()
    }

    public func handleForegroundActive() {
        if pipArmed && !isSessionActive {
            startAudioSessionAndSilentGraph()
        } else if !pipArmed && isSessionActive {
            stopEngineAndDeactivateSession()
        }
    }

    private func startAudioSessionAndSilentGraph() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
            attachSilentSourceIfNeeded()
            if !audioEngine.isRunning {
                audioEngine.prepare()
                try audioEngine.start()
            }
            isSessionActive = true
            lastAudioError = nil
        } catch {
            isSessionActive = false
            lastAudioError = error.localizedDescription
        }
    }

    private func stopEngineAndDeactivateSession() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        isSessionActive = false
    }

    private func attachSilentSourceIfNeeded() {
        guard silentSourceNode == nil else { return }
        let format = audioEngine.outputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }

        let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let ablPointer = UnsafeMutableAudioBufferListPointer(audioBufferList)
            for buffer in ablPointer {
                if let mData = buffer.mData {
                    memset(mData, 0, Int(buffer.mDataByteSize))
                }
            }
            _ = frameCount
            return noErr
        }
        audioEngine.attach(node)
        audioEngine.connect(node, to: audioEngine.mainMixerNode, format: format)
        audioEngine.mainMixerNode.outputVolume = 0.0
        self.silentSourceNode = node
    }

    private func rebuildEngineGraph() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine = AVAudioEngine()
        silentSourceNode = nil
        if pipArmed {
            startAudioSessionAndSilentGraph()
        }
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
            nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.rebuildEngineGraph()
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
                    self?.rebuildEngineGraph()
                }
            }
        )
    }

    private func handleInterruption(rawType: UInt?, rawOptions: UInt?) async {
        guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            if audioEngine.isRunning { audioEngine.stop() }
            isSessionActive = false
        case .ended:
            guard pipArmed else { return }
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions ?? 0)
            if options.contains(.shouldResume) {
                for _ in 0..<2 {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    startAudioSessionAndSilentGraph()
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
            audioEngine.mainMixerNode.outputVolume = 0.0
        } else if reason == .newDeviceAvailable {
            isSpeakerMutedForRouteDrop = false
        }
    }
}
